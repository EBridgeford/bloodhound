# bh_perf

The unprivileged perf_event tier: a perf_event_attr builder, one perf session on a pid held before exec,
the record decoder that turns ring bytes into `bh_model.Aggregates`, and the collector loop. Everything
goes through `bh_sys.Sys`; no Blood package dependencies. Tests: `blood test -k perf` runs the attr and
decoder tests plus live tests on real children; `scripts/test.d/perf.sh` builds the release bench and checks
its numbers.

## API

- `Attr` (attr.blood): every field of `struct perf_event_attr` up to PERF_ATTR_SIZE_VER8 (136 bytes).
  `Attr.encode(a) -> std.bytes.Bytes` gives the bytes; `Attr.flag_bits(a)` the flags word (offset 40).
  Offsets checked against linux-headers 7.3 in attr_tests.blood (sample_type 24, flags 40, clockid 92,
  sample_max_stack 108).
- `Options` { hz = 999, ring_pages = 64 (power of two), max_stack = 127, off_cpu = true, fault_stacks = false,
  counters = true }. `Options.default()`.
- `Session.open(pid, options) -> Session needs { bh_sys.Sys } fails { PerfError }`. Linear: end it with
  `Session.close(move s)`. `PerfError` is `Kernel { err }`, `BadOption { what }` or `NoCpus { ncpus }`.
- `s.fds() -> Vec<i32>` (the ring fds, for `bh_sys.Sys.poll`; at most 64 are polled),
  `s.wait(poll_ms)`, `s.drain(mut agg) -> DrainStats`, `s.read_counters() -> Vec<bh_model.Counter>`,
  `s.collectors() -> Vec<bh_model.Collector>`.
- `decode(bytes, layout, mut agg, mut state) -> DecodeStats`: pure, over the bytes one drain copied out.
  `DecodeState.new()` holds what lives between drains.
- `collect_until(move s, move agg, stop, poll_ms) -> Collected`: polls and drains until `stop` is set, then
  drains once more. `Collected` is linear: it holds the session, the aggregates and the totals.
- `observe_held(move child, options) -> Outcome`: the whole observation of a child from `bh_sys.spawn_held`.
- `observe(...)`, `sleep_ms(ms)`, `counter_specs()`, `errno_name(e)`: helpers.

## Concurrency

`observe_held` runs `observe` on a pool worker. The worker owns everything it touches (it opens the session,
collects until `stop`, reads the counters, closes), so no linear value crosses the fork; the only shared
state is two `std.sync.Atomic`s: `state` (0 pending, 1 session open, 2 open failed) and `stop`. The
calling thread waits for `state` to leave 0, releases the child (so it execs under observation) or
kills it if the open failed, blocks in `bh_sys.wait_child`, sets `stop` and joins. The ring is only
ever touched by the worker. Blood does not allow a fork to capture a linear session, which is why the
session is opened inside the worker.

## Events

Every event is `disabled` + `enable_on_exec` + `inherit`, with `use_clockid` on CLOCK_MONOTONIC (1),
`exclude_kernel`, `exclude_hv` and `exclude_callchain_kernel` (perf_event_paranoid = 2 here).

- On-cpu sampling: one cpu-clock event per CPU at `hz` (freq), each with a ring of 1 + `ring_pages` pages.
  sample_type is IDENTIFIER|IP|TID|TIME|CPU|PERIOD|CALLCHAIN. IDENTIFIER is added to the layout in the
  design: it puts the event id first in each sample, so samples from the page-fault event (which shares the
  ring) can be told apart. Records: mmap2 (+ mmap), comm, task (fork/exit), context_switch (SWITCH records).
  Refused CPUs (ENODEV/EINVAL) are skipped and counted in `perf.on_cpu`.
- Off-CPU: SWITCH records (`off_cpu`, default on) give exact out/in times per thread. Each off-CPU span
  is the in minus the out time, attributed to **the thread's last on-cpu stack** (see below).
- Page faults: `fault_stacks` (default off) adds a PERF_COUNT_SW_PAGE_FAULTS_MIN event (period 1, callchain)
  per CPU, redirected into the ring. Weight 1 per fault.
- Counters: one counting event per name, pid target, cpu -1, inherit, TOTAL_TIME_ENABLED|RUNNING, except the PMU pair (cycles, instructions), which is one group: cycles leads, and the leader's read (READ_GROUP) returns both with one enabled and one running time, so the pair's mux ratio is equal.
  `read_counters` scales by enabled/running. Names: `task_clock_ns`, `context_switches`, `cpu_migrations`,
  `page_faults`, `minor_faults`, `major_faults`, `alignment_faults`, `cycles`, `instructions`,
  `cache_references`, `cache_misses`, `branch_instructions`, `branch_misses`,
  `stalled_cycles_frontend`, `stalled_cycles_backend`, `l1d_read_misses`, `llc_read_misses`.

## What the host does (evidence)

Host: 16 CPUs, perf_event_paranoid = 2, kernel 7.4 (as reported by uname), a VM PMU. From the live runs
(`session.collectors()` and `read_counters`):

| Thing | Result | Why / what it means |
|---|---|---|
| cpu-clock sampling, inherit, 16 CPUs | works | ~1 ms periods; stacks are user-only |
| mmap2/comm/fork/exit, SWITCH records | works | SWITCH out/in pairs match (6/6 in the sleep test) |
| context-switches sampling event (period 1, callchain, redirected) | **fires no samples** | the software context-switch event counts 0 even as a plain per-task counter across five 50 ms sleeps; so no switch-out stack sample exists here. This is why off-CPU stacks are approximated (below). |
| `context_switches` counter | opens, reads 0 | same cause |
| `stalled_cycles_backend` | refused, ENOENT (2) | not exposed by this PMU |
| `llc_read_misses` (HW_CACHE LL read miss) | refused, ENOENT (2) | not exposed by this PMU |
| `cycles`, `instructions`, `cache_*`, `branch_*`, `l1d_read_misses` | open and count (multiplexed; scaled) | |
| page-fault sampling (`fault_stacks`) | works | samples_fault > 0 in the live test |
| ESRCH for a missing pid | yes, as a `Kernel` PerfError | not a trap |

**Off-CPU stacks are an approximation.** The design asks for the user stack at each switch-out. That needs
the switch-context sampling event, which fires nothing on this host (table above). What is exact is the
duration of each off-CPU span (SWITCH records). The stack is the thread's last cpu-clock stack before it
blocked: for a thread that blocks in a syscall this is the user call site of that syscall. A span with no
earlier on-cpu sample of its thread has an empty stack and is counted in `off_cpu_without_stack`.

## Records decoded

SAMPLE (on-cpu, page-fault), MMAP2 (exec mappings only, with the filename; deduplicated across rings),
MMAP (file mappings only), COMM, FORK and EXIT (`add_thread_span`), SWITCH and SWITCH_CPU_WIDE (off-CPU
pairing), LOST and LOST_SAMPLES, THROTTLE and UNTHROTTLE (counted). Unknown types are skipped by size.
A record whose size is below 8 or runs past the buffer ends the walk and is counted as truncated. A SAMPLE
whose callchain count runs past its size is truncated too. Context markers (`>= 0xffff_ffff_ffff_f000`) are
dropped; the IP leads the stack and the callchain's duplicate leaf is not added twice.

Each trailer (non-SAMPLE records, sample_id_all with TID|TIME|CPU|IDENTIFIER) is 32 bytes.

## Limits

- `bh_sys.poll` takes at most 64 fds, so `wait` polls the first 64 rings. Every ring is still drained on
  each pass, so on machines with more than 64 CPUs the wakeup is only as fast as the poll timeout.
- Records are copied out in drains of up to 1 MiB; a single record larger than that stays in the ring.
- Weights above 2^48 (about three days in ns) are treated as corrupt and clamped or skipped.
- Off-CPU spans whose thread never had an on-cpu sample have empty stacks.
- A switch-out whose in record never arrives stays pending (`pending_offcpu` in DrainStats).
- Duplicate switch-out records (the same switch seen from two rings) are ignored; MMAP and COMM records are
  seen once per CPU ring and deduplicated for mappings only (comm and thread spans are idempotent).

## Measured (release build, `out/perf-bench`, 16-CPU host)

- Decode: about 6.1 million records/s (SAMPLE records with 20-frame stacks, through `decode` into
  `Aggregates`, one thread).
- Overhead at 999 Hz: a CPU-bound `sh` loop (400k iterations) run 5 times with and without a session
  (open to exit, collector on a worker): median 705 ms vs 716 ms (1.6%); an earlier run gave 726 vs 744 ms (2.5%).
  The remaining cost is the kernel's sampling interrupts, plus whatever CPU time the collector thread takes
  (it runs on its own worker, so on a busy machine it competes with the target).

## Sample rate

The on-CPU event is `cycles:u` (hardware, user mode, pinned so the counter groups' rotation never takes its slot) when
the PMU takes it, else `cpu-clock:u`. `--cpu-clock` asks for the software event. Both are frequency mode at the requested
hz; the kernel adjusts the period once a tick. The collector detail names the event, the rate and any refusal; the summary's
`run.sampling` gives the event, the samples, the rates per CPU-second and per wall-second (each with its base), throttles
and lost records.

Why cpu-clock fell short (measured on this host, 16 CPUs, HZ 1000, perf_event_max_sample_rate 100000, perf_cpu_time_max_percent 25):

- **Excluded kernel time.** cpu-clock is a timer. With exclude_kernel (set by bloodhound, and by perf for a non-root user
  at paranoid 2), a timer tick taken in kernel mode is dropped, so the rate is hz times the user-mode share of the CPU
  time. A Python loop that calls clock_gettime (61% sys) got 1955 samples in 1 s at 4999 Hz; `perf record -e cpu-clock`
  got the same 1955, and `cycles:u` got 5197. The W2 deficit (104 samples in 65 ms at 4999 Hz, 45 ms of CPU, so about
  half) is this effect for a syscall-heavy compiler.
- **Not the cause:** the frequency mode (both events use it and converge within a run of 8 ms or more), the fork and
  exec inheritance (4 forked children that never exec get the same per-CPU-second rate as the parent; 20 short execs
  in sequence and in parallel are at 4944 to 5011 Hz), the ring size (64 pages per CPU; no LOST records), throttling
  (THROTTLE count 0 in every run; at HZ 1000 the limit is 100 samples per tick, and 4999 Hz needs about 5), the
  perf_cpu_time_max_percent limit (no kernel message was readable: `dmesg | grep perf` printed nothing), and the enable
  timing (the events are enabled on exec of the held pid; no short run lost its start, but no direct test isolated it).
- **Multiplexing:** a sampling event that is not pinned rotates with the counter groups on the 6 PMU slots, so it
  loses samples to them. Pinned, the sampling event keeps its slot and the counters carry the mux ratio (0.33 minimum here).

With cycles:u a sample is one 1/hz of CPU time (user and sys), but only samples taken in user mode carry a stack. The
weight of a sample is the nominal interval 1e9/hz ns (the period is in cycles, not ns); `sampling.txt` in the capture
keeps it for a re-seal. A run's samples per CPU-second are about 1.00 to 1.05 of hz (scripts/test.d/rate.sh).

## Top-down group (pkg/perf/pmu_tables.blood)

`Options.topdown` (run --topdown) opens one group of five raw events for the top-down level 1 table of the CPU (AMD Zen 4):
the leader is pinned, so the group keeps its PMCs and its mux ratio is 1. `Options.cpu_family`, `cpu_model` and `cpu_amd`
say which CPU (run fills them from /proc/cpuinfo through `host_cpu`). `topdown_table` returns the table or the reason
there is none; `open_topdown` returns the group and its `perf.topdown` collector. When topdown is on, the cycles and
instructions pair is not opened, and sampling is cpu-clock:u (the group takes the PMCs). Six events count nothing on this
host (one PMC goes to the NMI watchdog). The tables, their provenance and the formulas: docs/topdown.md.
