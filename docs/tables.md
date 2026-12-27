# bloodhound tables

A sealed run is a directory of Arrow IPC **file** tables (`tables/*.arrow`) and a `manifest.json`. The
writer is Blood's `arrow` package: zstd-compressed bodies, record batches of at most 65,536 rows, and
dictionary-encoded string columns (int32 keys into a per-table value list, repeated in every batch of that
table). Any Arrow reader reads them: pyarrow, polars, DuckDB, the Arrow C++ tools.

Schema version: `bloodhound.tables.v1` (in `manifest.json`).

## Where a run lives

```
runs/<run_id>/                 run_id = <label>-<UTC yyyymmddThhmmss>-<4 hex>; --out DIR replaces runs/
  manifest.json                table row counts and per-batch min/max ts (time-range skips)
  summary.json                 headline metrics, hot functions, findings (bloodhound.summary.v1)
                                 (summary.json also has `topdown`: mode level1, fallback or absent with the reason; docs/topdown.md)
  tables/*.arrow               the sealed facts and dimensions (this file)
  sketches/                    KLL latency sketches per span name (`sketches` below)
  capture/                     raw logs (and binaries.txt: each mapped binary's build-id and content hash); deleted after a successful seal unless run --keep-raw
```

runs/last holds the id of the newest run (the query commands accept `last` for it). The capture is removed by
`bh_sys.remove_file` / `remove_dir` (unlink and rmdir), after the tables are written and checked. The eBPF tier currently
leaves `capture/bpf-*.bin` behind (about 10 MB per run), so delete that directory after a run you do not keep.

## Tables

Fact tables are sorted by `(tid, ts)` (samples, spans) or `(counter_id, ts)` (counters). Dimension tables
(`functions`, `frames`, `stacks`, `stack_totals`) have no time column. `links` (causality between spans) and `locks` (futex contention) are
written only when the run captured a futex span; they are documented under the `spans` table. Ids are per run: join across runs on `functions.key`
(the cross-build function identity, below), never on the numeric ids.

### events

Instants, one row each, sorted by (tid, ts). Built at seal from the perf tier's records and the page-fault samples.

| column | type | meaning |
|---|---|---|
| `ts_ns` | uint64 | CLOCK_MONOTONIC ns (raw, as in samples) |
| `tid` | uint32 | thread |
| `kind` | dictionary<utf8> | `switch_out`, `fork`, `exit`, `exec` or `page_fault` |
| `stack_id` | uint64 | the trie node of the faulting stack (`page_fault` with `--fault-stacks`); 0 otherwise |
| `a0` | uint64 | `switch_out`: 1 when the thread was preempted (still runnable), 0 when it blocked; `fork` and `exit`: the pid; else 0 |
| `a1`, `a2`, `a3` | uint64 | zero (reserved for the eBPF events) |
| `proc_id` | uint64 | the process image (`processes`) of the thread's pid at `ts_ns`; 0 when the pid had none yet |

- `switch_out` is perf's context-switch record for a thread leaving a CPU (the preempt flag is the kernel's MISC bit). Off-CPU
  time is in samples (`off_cpu`); this table says when and why a thread left.
- `fork` and `exit` are thread or process starts and ends (perf FORK and EXIT records; a clone that makes a thread is a fork).
- `exec` is a COMM record with the exec flag: the thread's program was replaced.
- `page_fault` rows are the fault samples, present only when the run kept them (`run --fault-stacks`).
- Signals are not in this table: bloodhound forwards the signals it receives to the target but keeps no record of them.
- The eBPF tier's syscalls are spans, not events; its sched_switch is in samples (`off_cpu_bpf`).

Checked by `scripts/test.d/trace.sh` (sorted by (tid, ts), kinds, the thread count against forks).

### samples

On-CPU samples (perf cpu-clock), one row per sample. Off-CPU and fault samples are rows too, with their own `event`.

Off-CPU rows split by why the thread left the CPU. `off_cpu_preempted` is runnable time (the kernel switched the thread out
while it could run: perf's `MISC_SWITCH_OUT_PREEMPT`); `off_cpu` is blocked time (the thread waited: a sleep, a lock, I/O).
The eBPF tier's `off_cpu_bpf` rows are split the same way, and each carries its wait (the columns `wait_state`, `blocking_nr`,
`blocking_syscall` and `blocking_args` below): the kernel's state at the switch-out (`preempted`, `interruptible`,
`uninterruptible` or `other`, from the task's `prev_state` and the preempt flag) and the syscall the thread was in (its number,
its name, and a short argument summary: futex's op and uaddr, the fd of read, write, pread64, pwrite64, fsync and fdatasync, the
pid of wait4, the epfd of epoll_wait). The perf tier cannot tell the state or the syscall: its off-CPU rows say `unknown`. A
summary or `top` row splits the same way: `preempted_ms` and `blocked_ms`, with `value` their sum for `--off all`.

The stack of an off-CPU row is, in the perf tier, the thread's last on-CPU stack before the switch-out: a `SWITCH` record
carries no registers, and the context-switches sample that would carry the blocking stack is not delivered to an
unprivileged session (`perf_event_paranoid=2` drops its kernel-mode samples, and `exclude_kernel=0` is refused with EACCES).
So the row names the code the thread last ran, not the blocking call (a sleep's row names the decode call before it, and a
`bash -c 'sleep 0.3'` row names the libc code malloc ran last). The eBPF tier's stack is taken at the switch-out. Off-CPU
spans with no stack at all are counted in the headline and not in the rows (`off_cpu_without_stack` in the decode stats).

| column | type | meaning |
|---|---|---|
| `ts_ns` | uint64 | CLOCK_MONOTONIC ns (the perf clock); not yet relative to run start |
| `tid` | uint32 | thread id |
| `stack_id` | uint64 | node of the stack trie (`stacks`); 0 is the empty stack |
| `weight` | uint64 | ns for on-CPU samples (the sample period), ns off CPU, 1 per fault |
| `event` | dictionary<utf8> | `on_cpu`, `off_cpu` (`off_cpu_bpf` with the eBPF tier), `off_cpu_preempted` (perf tier: the thread was switched out while still runnable), `page_fault` (with `--fault-stacks`) |
| `proc_id` | uint64 | the process image (`processes`) the thread was in at `ts_ns`: the last exec of its pid before the sample (a fork without an exec keeps its parent's image); 0 when none |
| `wait_state` | dictionary<utf8> | off-CPU rows: the kernel state at the switch-out, `preempted`, `interruptible`, `uninterruptible` or `other` (eBPF tier), or `unknown` (perf tier); `""` for on-CPU and page-fault rows |
| `blocking_nr` | int64 | off-CPU rows (eBPF tier): the syscall number the thread was in when it switched out; -1 when it was in none, and for the perf tier |
| `blocking_syscall` | dictionary<utf8> | off-CPU rows: the syscall's name (`futex`, `read`, ...); `""` when the switch-out was not in a syscall, `unknown` for the perf tier; `""` for on-CPU and page-fault rows |
| `blocking_args` | utf8 | off-CPU rows (eBPF tier, events on): the argument summary, where the syscall's meaning is known (`op=FUTEX_WAIT_BITSET|PRIVATE uaddr=0x62ec0020cdb8`, `fd=3`, `pid=1234`, `epfd=4`); `""` otherwise, and with events off (the probe records the arguments only into the events ring's in-flight record) |

The wait columns are the samples' off-CPU facts: a row is one off-CPU key of the eBPF tier (its thread, stack, state, syscall and
arguments), so one row can carry several syscalls only by being several rows. A run sealed before these columns existed has
none of them (`top` then shows state `""`).

### counters

The counter time series: hardware counters read at each `--counter-ms` tick (not yet a flag: 100 ms), and the
target's RSS from `/proc/PID/statm` (read by bloodhound, not the target), named `rss_kb`.

| column | type | meaning |
|---|---|---|
| `ts_ns` | uint64 | read time |
| `counter_id` | uint64 | id of the counter name in this run |
| `name` | dictionary<utf8> | counter name (`rss_kb`, perf counters by their names) |
| `value` | uint64 | value; perf counters scaled by enabled/running time (`raw` in the run's metrics is the kernel's count) |
| `time_enabled_ns` | uint64 | the counter's cumulative enabled time at this read (0 for `rss_kb`) |
| `time_running_ns` | uint64 | its cumulative time on a PMU slot at this read (0 for `rss_kb`); `time_running_ns / time_enabled_ns` is the mux ratio of the window (a difference of two reads gives the window's own ratio) |

The hardware pair `cycles` and `instructions` is one counter group, so both have the same times and the same ratio. The software counters are not grouped and do not use a PMU slot.

### spans

Run phases (`kind` = `phase`, tid 0: `setup`, `attach`, `target`; `attach` is the wait for the collector's sessions, from the collector's start to the release), one span per thread lifetime (`kind` = `thread`, first to
last event, named by the thread's comm), and the eBPF tier's spans: `syscall` (one per call, named by the syscall;
`a0`..`a3` and `ret` are its arguments and return value) and `function` (uprobe-timed calls, named by the probed
function). `stack_id` is the call's trie node (0 without a stack). `parent_span_id` and `depth` nest the spans per thread.

| column | type | meaning |
|---|---|---|
| `span_id` | uint64 | dense from 1 |
| `tid` | uint32 | thread (0 for phases) |
| `start_ns` | uint64 | start |
| `dur_ns` | uint64 | duration |
| `kind` | dictionary<utf8> | `phase` or `thread` |
| `name` | dictionary<utf8> | phase name or comm |
| `parent_span_id` | uint64 | 0 (no nesting yet) |
| `depth` | uint64 | 0 |
| `stack_id` | uint64 | 0 |
| `a0` | uint64 | the first argument of a syscall or probed call; zero for phases and thread spans |
| `a1` | uint64 | the second argument (as `a0`) |
| `a2` | uint64 | the third argument (as `a0`) |
| `a3` | uint64 | the fourth argument (as `a0`) |
| `ret` | int64 | the return value of a syscall or probed call; zero for phases and thread spans |
| `proc_id` | uint64 | the process image (`processes`) of the span's thread (its pid) at `start_ns`; 0 for phases (tid 0) and when the pid had no image yet |

### links

Causality between spans: each row links a contended futex wait (`dst_span_id`, a `spans` row) to the call that released
it (`src_span_id`, another `spans` row). Written only when the run captured a futex call (eBPF tier); an absent table means
no futex span, not zero contention. `kind` is `futex-wake` (a `FUTEX_WAIT`/`WAIT_BITSET` released by a `WAKE`, `WAKE_OP` or
`WAKE_BITSET` that returned the count it woke) or `handoff` (a `LOCK_PI` released by `UNLOCK_PI`). Nothing else is linked yet:
no scheduler wakeup, pipe or exit links.

A contended wait is one that slept: it returned 0 (woken), `ETIMEDOUT` or `EINTR`. The release is the earliest wake on
the same address that started inside the wait (start in [wait start, wait end]), ran on another thread, and still had
capacity: a wake that returned N has N units, an `UNLOCK_PI` one. Waits are matched in order of their end. A woken
wait with no such wake (a join's thread-exit wake, which no syscall makes) is unlinked, and a link's `candidates` count
says how many wakes started inside the wait, capacity or not.

| column | type | meaning |
|---|---|---|
| `link_id` | uint64 | dense from 1 |
| `kind` | dictionary<utf8> | `futex-wake` or `handoff` |
| `src_span_id` | uint64 | the releasing call (`spans.span_id`) |
| `dst_span_id` | uint64 | the contended wait (`spans.span_id`) |
| `src_tid` | uint32 | the releasing thread |
| `dst_tid` | uint32 | the waiting thread |
| `start_ns` | uint64 | the wait's start (the same as its `spans` row) |
| `candidates` | uint64 | wakes on the address that started inside the wait |
| `latency_ns` | uint64 | the wait's end minus the release's start (the release's entry; the waiter can return before the waker's syscall exits) |

The releasing call's stack is its `spans.stack_id` (with `--syscall-stacks`), so `links` joined to `spans` on
`src_span_id` names the waker's stack.

### locks

Futex contention per address and per waiter stack, from the `spans` rows of `syscall` futex (nr 202). Written with
`links` (same condition). Rows have `scope`: `addr` (one per futex word; `key` is its address, the `uaddr` argument) or
`stack` (one per waiter's trie node; `key` is the `stack_id`, 0 without `--syscall-stacks`). The stack rows partition the
address rows' waits. Fields that do not apply to a scope are 0.

`waits` counts every wait call (`WAIT`, `WAIT_BITSET`, `LOCK_PI`, `WAIT_REQUEUE_PI`, `LOCK_PI2`). `eagain` (the value had
changed, so nothing slept), `contended` (slept: woken, `timedout` or `interrupted`), `wait_ns` (the sum of the contended
waits' durations), and `p50_ns` and `p99_ns` (nearest rank over the contended waits). `wakes` counts the release calls
(`WAKE`, `WAKE_OP`, `WAKE_BITSET`, `UNLOCK_PI`), `woken` the sum of their returns, `linked` and `unlinked` the
contended waits with and without a release (so `linked + unlinked = contended`). `top_waker_tid` is the thread that
released the most of the address's waits and `top_waker_links` its count (0 on stack rows).

| column | type | meaning |
|---|---|---|
| `scope` | dictionary<utf8> | `addr` or `stack` |
| `key` | uint64 | the futex address, or the stack's trie node |
| `waits` | uint64 | wait calls |
| `contended` | uint64 | waits that slept |
| `eagain` | uint64 | waits that found the value changed |
| `timedout` | uint64 | waits that timed out |
| `interrupted` | uint64 | waits interrupted by a signal (`EINTR`) |
| `wait_ns` | uint64 | the contended waits' total duration |
| `p50_ns`, `p99_ns` | uint64 | nearest-rank percentiles of the contended waits' durations |
| `wakes` | uint64 | release calls on the address |
| `woken` | uint64 | the release calls' returns, summed |
| `linked`, `unlinked` | uint64 | contended waits with and without a release (see `links`) |
| `top_waker_tid` | uint32 | the thread that released the most waits (addr rows) |
| `top_waker_links` | uint64 | its link count |

Timestamps are not in this table: `top --kind locks` is whole-run and refuses `--from-ms`, `--to-ms`, `--pid` and `--exe`.

### blockio

One row per completed block request of an eBPF run (the `ebpf.block_io` collector: raw tracepoints `block_rq_issue` and
`block_rq_complete`, see pkg/bpf/README.md). Requests from every task on every device are rows; `issuer` says which were the
target's. A run with no block request has an empty table (or none, if the tier was off). In completion order.

| Column | Type | Meaning |
|---|---|---|
| `start_ns` | uint64 | the issue time, CLOCK_MONOTONIC ns (as in samples) |
| `dur_ns` | uint64 | from the issue to the completion that finished the request (partial completions are one request) |
| `tid` | uint32 | the thread that issued the request (the current task at block_rq_issue) |
| `pid` | uint32 | its process (tgid) |
| `dev` | dictionary<utf8> | `major:minor` of the request's partition (`struct request.part`); `0:0` when the request had none |
| `op` | dictionary<utf8> | `read`, `write`, `flush`, `discard`, `write_zeroes` or `other` (the low byte of `cmd_flags`) |
| `cmd_flags` | uint32 | the raw op and flag word |
| `sector` | uint64 | the first sector (512-byte units) |
| `bytes` | uint64 | the bytes asked (`__data_len` at issue) |
| `error` | int64 | the blk_status_t of the request (0 is ok; a nonzero status from any of its completions is kept) |
| `cpu` | uint32 | the CPU of the completion that finished the request |
| `issuer` | dictionary<utf8> | `target` when the issuing tgid was a target at issue, else `other` (writeback by a kernel thread, say; `tid` and `pid` then name that task, not the target) |

Limits: a request issued before the run has no issue entry, so its completion makes no row. The insert and queue time are not
captured (only issue to completion). The durations feed the `io.latency` sketch (`bloodhound hist RUN io.latency`). The
manifest's `bpf.block_io` block counts the requests and the reserve drops (a drop loses the row, not the latency sketch's
source: they are the same records, so a drop is missing from both).


| column | type | meaning |
|---|---|---|
| `tid` | uint32 | thread |
| `pid` | uint32 | process |
| `comm` | dictionary<utf8> | thread name |
| `first_ns` | uint64 | first event (fork or first sample) |
| `last_ns` | uint64 | last event (exit, or last seen) |
| `switches_voluntary` | uint64 | switch-outs where the thread was not runnable (it blocked or yielded): switches minus the preempted ones |
| `switches_involuntary` | uint64 | switch-outs where the thread was preempted while runnable (perf tier; the kernel's `MISC_SWITCH_OUT_PREEMPT`) |

### processes

One row per process image, sorted by `proc_id`, which is the order the images started in (1-based; 0 means none). An
exec starts a new image in the same pid, with `exec_seq` counting the execs of the pid (0 for the image a fork gave, which
keeps its parent's exe and argv until it execs). A thread that is only a thread (a clone that shares its pid) has no image of
its own: its samples and events carry the image of its pid.

| column | type | meaning |
|---|---|---|
| `proc_id` | uint64 | the image's id, 1-based, in start order |
| `pid` | uint32 | the process id (the thread group) |
| `ppid` | uint32 | the parent's pid; 0 for the traced root (its parent is bloodhound, which is not traced) |
| `parent_proc_id` | uint64 | the image that was current in the parent when this process was forked (for an exec, its predecessor's parent); 0 for none |
| `exec_seq` | uint64 | 0 for a fork image (no exec yet), else the number of execs of the pid up to this image |
| `exe` | dictionary<utf8> | the image's executable, absolute path; "" when unknown |
| `exe_source` | dictionary<utf8> | `perf_mmap` (the first executable file mapping after the exec), `fork` (inherited from the parent image at the fork), or `none` |
| `comm` | dictionary<utf8> | the pid's thread name from its last COMM record (per pid, so an earlier image can show a later name) |
| `start_ns` | uint64 | the fork record's time (fork image) or the exec's COMM time (exec image); the perf clock, as in samples |
| `end_ns` | uint64 | the next exec's time in the pid, else the pid's last thread EXIT; 0 when the run has no EXIT for it |
| `exit_code` | int64 | the wait4 status of the traced root (its last image); -1 when unknown |
| `exit_source` | dictionary<utf8> | `wait4` (the root's exit status) or `none` |
| `argv` | utf8 | the arguments as one JSON array of strings (`["clang","-c","x.c"]`); "[]" when unknown |
| `argv_source` | dictionary<utf8> | `bpf` (the argv the eBPF exec probe copied at the execve: exact, short processes included), `bpf_truncated` (the probe's copy is cut: more than 32 arguments, or a string of 255 bytes or more, kept to its first 255 bytes), `bpf_partial` (a user-memory read failed, so some strings may be missing), `procfs` (a cmdline snapshot inside the image's window), or `none` |

An image takes a probe record when that record's pid made the execve after the pid's previous image started and at or before the image's start (the last such record wins). The eBPF tier's exec records exist only for targets and their children, and only when the events ring is on; a failed execve has a record but no image (the manifest's `processes.bpf.unmatched` counts those).

**Sources and what they miss.** All passive: the perf records (FORK, EXIT, COMM with the exec flag, MMAP2 of r-x files)
and bloodhound's own reads of `/proc` (the target does no work). A scanner process, forked by the collector, walks the
target's tree every millisecond (through each process's `task/<pid>/children` file, since std has no directory listing)
and reads `/proc/PID/cmdline`; it writes a snapshot when a process's cmdline changes (an exec, or its first sight).
- `argv` from the eBPF exec probe is taken at the execve itself, so a process that lives for microseconds has one. W3 (a cold
  `blood build`, the same scratch path for each run; 1,276 images, 635 exec images; `strace -f -e trace=execve` counts 635
  successful and 34 failed execs): the probe gives an argv to all 635 exec images (634 `bpf`, 1 `bpf_truncated` at 32 entries), and
  its 669 records are the 635 plus the 34 unmatched failures. The 1 ms scan gives an argv to 630 of the 635 (`procfs`); the other 5
  have none. Of the 634 exact argv values, 629 equal strace's argv exactly; the other 5 differ in the compiler's random temp
  names (a response file and link output names with random hex). Fork images without an exec take the scan's snapshot, as before.
- `exe` is exact when the first r-x file mapping after an exec is the program; the kernel maps the program before its
  interpreter, so it is in practice. A pid whose exec mapping was dropped reads `none`.
- `argv` is exact text for an image whose cmdline was seen while the image lived. It is missed (`none`) when the process
  lived less than a scan (about 1 ms), when it changed image between two scans so that the first image's snapshot never
  came, when it is a fork that execs before any scan (a fork image takes its parent's argv and is `none` if never seen),
  or when the cmdline is not valid UTF-8 (`read_text` fails, counted as `reads_gone`). A later exec that keeps the same
  argv, seen by no scan of its own, is `none` as well.
- `exit_code` is known only for the traced root. Children's exit statuses are not in the perf tier.
- The `processes` block of `manifest.json` counts the misses: `images`, `exe` by source, `argv` (`procfs`, `none`), and the
  scanner's `scans`, `pids_seen`, `reads_gone` and `snapshots`.
- The eBPF tier's exec probe (`sys_enter_execve` copying the filename and argv) is not in this stage: its argv would be exact
  and would cover the misses above. Until then the perf tier is the source.

The per-process queries are in `top --kind processes` (below). Samples and events carry `proc_id`; spans do not yet
(their syscall spans are eBPF-only), so syscall counts and times are not attributed to a process.

### threads

One row per thread with an aggregate, sorted by `tid`. Built at seal from the thread aggregates (the perf tier's fork, exit and switch records). The counts are the thread's own.

| column | type | meaning |
|---|---|---|
| `tid` | uint32 | thread |
| `pid` | uint32 | its process |
| `comm` | dictionary<utf8> | its comm (the program name the kernel reports) |
| `first_ns` | uint64 | its first event (CLOCK_MONOTONIC ns, as in `samples`) |
| `last_ns` | uint64 | its last event |
| `switches_voluntary` | uint64 | switch-outs while it was blocked (the switches less the preempted ones) |
| `switches_involuntary` | uint64 | switch-outs while it was still runnable (preempted) |

### syscall_totals

One row per syscall number the eBPF tier counted, from its in-kernel per-CPU counters: the counts are exact whatever
the ring dropped (`drops` in the manifest). Without the eBPF tier the table has no rows. The durations are the
syscall's own, from entry to exit.

| column | type | meaning |
|---|---|---|
| `nr` | uint64 | the syscall number |
| `name` | dictionary<utf8> | its name |
| `calls` | uint64 | calls, all CPUs |
| `errors` | uint64 | calls that returned an errno (a negative return above -4096) |
| `total_ns` | uint64 | the summed duration of the calls |
| `min_ns`, `max_ns` | uint64 | the shortest and the longest call |
| `bytes` | uint64 | the summed return values of the byte-count calls (read, write and the others `bh_model` lists as byte counts); zero for the rest |
| `hist` | dictionary<utf8> | the log2 duration histogram: 64 comma-separated counts |

### functions

| column | type | meaning |
|---|---|---|
| `function_id` | uint64 | dense, per run |
| `name` | dictionary<utf8> | demangled name (`rfx::hot_spin`) |
| `key` | dictionary<utf8> | cross-build identity, `<module base name>!<stable name>` (`rfx!rfx::hot_spin`); what `diff` joins on |
| `self_on_cpu` | uint64 | on-CPU samples with this function as the leaf (sum over all rows is the on-CPU sample count) |
| `total_on_cpu` | uint64 | on-CPU samples with this function anywhere on the stack, counted once per sample |
| `self_off_cpu_ns` | uint64 | off-CPU time (blocked and preempted; sample weights, ns) with this function as the leaf |
| `total_off_cpu_ns` | uint64 | off-CPU time (blocked and preempted) with this function anywhere on the stack |
| `self_preempted_ns` | uint64 | the part of `self_off_cpu_ns` that was preempted (runnable), with this function as the leaf; blocked is the rest |
| `total_preempted_ns` | uint64 | the part of `total_off_cpu_ns` that was preempted, with this function anywhere on the stack |
| `def_file` | dictionary<utf8> | the function's declaration file (DWARF `DW_AT_decl_file`, followed through its abstract origin or specification); "" when DWARF has none |
| `def_line` | uint64 | the declaration line (`DW_AT_decl_line`); 0 when DWARF has none |

`bloodhound top` reads these four columns: shares are `self_on_cpu / sum(self_on_cpu)` and so on. A perf-tier
off-CPU sample has no stack of its own (it carries the last on-CPU stack, which is empty for a program that never
ran on CPU), so off-CPU attribution is empty there; the eBPF tier adds true off-CPU stacks.

`key` is the function's identity across builds. It is `<module>!<name>`: the module's base name (`rfx`, not the
path or build-id of the file) and the stable name, the demangled name with LLVM's clone suffixes (`.llvm.N`, `.cold`,
`.part.N`) removed (`bh_demangle.stable_name`). Left out, on purpose: the Rust legacy hash (`::h<16 hex>`) and the v0
crate disambiguator (both move with the build's dependency graph); Blood's `$<32 hex>` hash (it is stable across edits
to other functions and to the function's own body, measured on bfx, but it only moves with the declaration, and a
signature change would then split the function, so the path is the key). The same function has the same key under
legacy and v0 mangling. Two functions of one run with the same key (a function and its `.cold` part, say) are reported
by `bloodhound diff` as a collision and are not paired. A run sealed before this column existed has no key: `diff`
says so instead of pairing.

`bloodhound diff RUN_A RUN_B` pairs the functions on `key` under `functions`: `functions.functions[]` has `status`
(`paired`, `added` or `removed`; a function on one side only is never paired), the shares of both runs, the self-share ranges
and `ranges_overlap` (see "Facts" below), and `functions.collisions`.

### frames

One row per symbolized location. An address inside inlined code gives one frame per inline level
(`inline_depth` 0 is the innermost).

| column | type | meaning |
|---|---|---|
| `frame_id` | uint64 | the id the trie's `frame_id` refers to |
| `function_id` | uint64 | into `functions` |
| `module` | dictionary<utf8> | module path (the binary or a shared object) |
| `file` | dictionary<utf8> | source file ("" when unknown) |
| `line` | uint64 | source line |
| `inline_depth` | uint64 | 0 = innermost |
| `addr` | uint64 | runtime address |
| `offset` | uint64 | offset in the module file |
| `line_approx` | uint64 | 1 when `line` is approximate (0 or 1): the line table's row at the pc had line 0, so the line is the nearest non-zero row of the function, or the call site of the inlined callee. 0 otherwise, and for runs sealed before this column existed (see "Query output"). |

### stacks: the prefix trie

A stack is one integer. `stacks` holds the trie: one row per node, node 0 is the empty stack (root, depth 0), and
every other node is one frame called from its parent.

| column | type | meaning |
|---|---|---|
| `stack_id` | uint64 | the node id (dense from 0); samples' `stack_id` is this |
| `parent_id` | uint64 | the caller's node; 0 for the outermost frame |
| `frame_id` | uint64 | the frame this node adds (`frames.frame_id`); 0 for the root |
| `depth` | uint64 | number of frames from the root; `depth(child) = depth(parent) + 1` |
| `hash` | uint64 | same-build stack identity, cross-run: each frame contributes its module base name, its stable function name (`functions.key` without the module) and its module-relative offset (a file offset, so ASLR does not move it). Equal stacks in two runs of one binary hash equal, with or without ASLR. Never a run-local id or an address. The root is 0. |
| `path_hash` | uint64 | cross-build stack identity: the same hash over the function keys only (`functions.key`), so it survives code moving inside a module. Several nodes can share one `path_hash` (one function path reached through call sites at different offsets): aggregate them, and count them as the multiplicity. |

The hashes are a Merkle-style hash down the trie: `hash(node) = mix(hash(parent), frame identity)`, with `hash(root) = 0`, so one forward pass computes them. The frame identity is FNV-1a 64 of the parts; `mix` is a splitmix64 finalizer. `bh_model.hash_str` and `bh_model.mix` are the arithmetic.

**Which one to use.** `hash` joins stacks of the same build: two runs whose `target_build_id` (manifest meta) is equal. `path_hash` joins stacks across builds: a rebuild with an unrelated change moves offsets, so `hash` changes, but the function path does not. `diff` picks the method by the build-id and names it in `stacks.method` (`bloodhound diff` `stacks` section).

Invariants (checked by `scripts/test.d/trace.sh`): ids are dense from 0; every parent id is smaller than the node's
id, so one forward pass sees parents first; depth follows the parent; `hash` and `path_hash` follow the parent's. A stack's frames are its path to the root:
"samples under function F" is "the frame of F is on that path", computed in one forward pass over `stacks`.

Runs sealed before `hash` and `path_hash` existed have the first four columns only; `bloodhound diff` says so ("seal it again") rather than pairing stacks it cannot.

### stack_totals: the per-stack aggregates

One row per trie node (`stacks.stack_id`) and event kind that has samples, written at seal with no time column. Rows are
sorted by `stack_id`, then by kind in `SampleKind` order (on_cpu, off_cpu, page_fault, syscall, off_cpu_preempted). The
counts come from the run's per-(stack, kind) aggregates, so they cover every sample the run kept, as the `samples` table does.

| column | type | meaning |
|---|---|---|
| `stack_id` | uint64 | the trie node (`stacks.stack_id`); 0 is the empty stack |
| `kind` | dictionary<utf8> | the event kind, named as `samples.event` names it |
| `self_samples` | uint64 | samples of this kind whose stack is this node (the leaf) |
| `self_weight` | uint64 | their weight: ns for `on_cpu`, `off_cpu` and `off_cpu_preempted` (the sample period, or the off-CPU time); 1 per fault for `page_fault`; ns in the syscall for `syscall` |
| `total_samples` | uint64 | `self_samples` plus the samples of this kind below this node in the trie: every sample whose call path runs through the node (callee-inclusive) |
| `total_weight` | uint64 | the same sum over `self_weight` |

A row exists for each (node, kind) pair where any of the four values is non-zero. Invariants: `total_* >= self_*` in each
row; per kind, the sum of `self_samples` equals the `samples` table's rows of that kind, and so does the sum of
`self_weight` over its weight; the totals of the depth-1 nodes (the children of the root) equal the self counts of all
nodes below the root, since every non-empty stack has one depth-1 ancestor. `scripts/test.d/stack_totals_check.py` checks
these (run by `scripts/test.d/sealperf.sh`).

Per-function self and total stay in `functions` (`self_on_cpu`, `total_on_cpu` and their off-CPU columns, where a sample
counts once per function on its stack). `stack_totals` is per call path: the node's own samples and the samples under it, so
one stack's cost is one row, not a walk over the trie. The query commands do not read it yet.

### Derived by readers

- Self samples of F: samples whose leaf frame (the frame of their `stack_id` node) belongs to F.
- Total samples of F: samples whose path contains a frame of F (once per sample, like the summary).

## manifest.json

```json
{
  "schema_version": "bloodhound.manifest.v1",
  "schema": "bloodhound.tables.v1",
  "tables": {
    "samples": {"rows": 1034, "batches": [{"rows": 1034, "min_ts_ns": 10089295206860, "max_ts_ns": 10090323255472}]},
    "functions": {"rows": 21, "batches": [{"rows": 21, "min_ts_ns": 0, "max_ts_ns": 0}]}
  },
  "lost": 0,
  "throttled": 0,
  "empty_stacks": 0,
  "origin_ns": 10089295206000,
  "spool": {"files": 10, "bytes": 159496, "write_errors": 0},
  "probes": [],
  "meta": {"schema": "bloodhound.meta.v2", "tier": "perf", "ebpf": false, "...": "see Run metadata"},
  "sketches": {"files": 2, "failed": 0},
  "failed_tables": 0
}
```

- `tables.<name>.rows`: rows in the file; equals the sum of the batch rows.
- `tables.<name>.batches[i]`: rows of record batch i and the min and max of its time column (`ts_ns`, or
  `start_ns` for spans, `first_ns` for threads). Dimension tables have zero bounds. A time-range query skips
  batches whose range does not overlap it: the Arrow file footer has no statistics.
- `schema_version`: the manifest's schema (`bloodhound.manifest.v1`, top level; the tables' schema is `schema`).
- `lost`: perf records the kernel dropped (ring full); `throttled`: perf throttle events (PERF_RECORD_THROTTLE: the kernel
  stopped a sampling event for a while, because the rate was too high; samples in those spans are missing, so counts
  are lower bounds, as with `lost`); `empty_stacks`: samples whose callchain was empty.
- `origin_ns`: the run's time origin, the start of the `target` phase (else the first phase, else 0). The query commands'
  `--from-ms` and `--to-ms` count milliseconds from it.
- `sketches`: sketch files written, and groups that failed to write (see `sketches` below).
- `spool`: capture files, bytes, and failed writes during capture (a failed write means the run is incomplete).
- `failed_tables`: tables that did not write (their entry is absent); the run is not complete if this is not 0.
- `probes` (eBPF uprobes: calls, total and max ns) and `meta` (what the run's numbers depend on, below).

The `processes` block of manifest.json counts the process images by source (`exe`, `argv`) and the argv scanner's
counts (`scans`, `pids_seen`, `reads_gone`, `snapshots`). Its meaning is under `processes` above.

## sketches

KLL latency sketches (the `sketch` package, Blood) of the span durations, one per `(kind, name)`: kind `phase`
(run phases), `syscall` (eBPF syscall spans) and `function` (uprobe-timed calls). On the perf tier only the two phases have sketches (`phase.setup`, `phase.target`). Written at seal, with no
sums (the sketch package keeps none), so each file carries its exact total in a header:

```
sketches/<kind>.<escaped name>.kll
  bytes 0..8    "BHKLL001"
  bytes 8..16   total duration ns, u64 little endian (exact)
  bytes 16..    the sketch package's Kll.to_bytes() (k and seed inside; count, min, max and quantiles from it)
```

The escaped name writes every byte outside `[A-Za-z0-9_-]` as `%XX`: `rfx::hot_spin` is `function.rfx%3A%3Ahot_spin.kll`.
Durations are ns, k = 200. Read them with `bloodhound hist RUN NAME [--kind K] [--from-ms MS] [--to-ms MS]`, which
prints count, min, p50, p90, p99, p999, max and total (ns) from the sketch (a window rebuilds the sketch from the
spans of that window; the total stays exact). `sketch` is Blood's own format, so pyarrow and polars do not read it.
The total is checked against the spans table by `scripts/test.d/trace.sh`; the quantiles are checked against exact
quantiles of the spans by `scripts/test.d/drill.sh` (host) and `scripts/test.d/e2e/check.py` (eBPF, 5000 writes).

The block requests of an eBPF run add the sketch `io.latency` (kind `io`, name `latency`): the durations of the
`blockio` rows (see there). `bloodhound hist RUN io.latency` reads it.

## Run metadata (manifest.json `meta`)

`meta` says what the run's numbers depend on, so `bloodhound diff` can tell comparable runs from the rest, and what a
comparison of two runs is allowed to credit (schema `bloodhound.meta.v2`, the `RunMeta` struct of
`pkg/capture/meta.blood`; a v1 meta, sealed before the fingerprint block, decodes with the new fields empty):

- observation: `tier` (`ebpf` when the eBPF tier was active, `perf` when only the perf tier ran, `off` when neither
  did, `plain` for a bench `--plain` set), `ebpf` and `ebpf_reason` (why it is not active), `collectors`, `events`
  (eBPF events on: false with `--aggregate-only`), `syscall_stacks`, `probes`, `unwind` (`fp` or `cfi`), `stack_bytes`,
  `hz`, `counter_ms`, `offcpu`, `fault_stacks`;
- bloodhound: `bloodhound_version` and `bloodhound_build`, the GNU build-id of the bloodhound binary (Blood has no
  build-time constant for a commit, so the build-id is the identity of the program that observed the run);
- target: `target_exe` (absolute), `target_build_id` (its GNU build-id; a file with none, such as rustc's default
  binaries, gets `xxh64:` and the xxh64 of the file), `target_size` (bytes), `argv`;
- `binaries`: the target first (`role` `target`), then each `run --binary PATH` (role `binary`, for a wrapper's child).
  Each has `path`, `size`, `readable`, `build_id` (the GNU build-id, hex; `""` when none), `file_hash` (the whole file), `text_hash` (`.text`), `sections` (every
  SHF_ALLOC section: `name`, `size`, `hash`) and `build_fingerprint`: one xxh64 over the loadable sections' names,
  sizes and hashes, in order, with `.note.gnu.build-id` left out. Debug sections are not loadable, so they are not in
  it: a rebuild of identical code from another directory has the same fingerprint, unless the compiler wrote a path into
  a loadable section (a panic location, a `__FILE__` string). `same_code(a, b)` (bh_capture) is true when every
  binary's fingerprint is equal, in the same roles. All hashes are xxh64 with seed 0 (`std.hash.xxh64`), printed as
  `xxh64:` and 16 hex digits (`pkg/elf/hashes.blood`);
- `inputs`: each `run --input PATH` (repeatable): `path` (absolute), `kind` (`file` or `dir`), `size` (bytes), `files`
  and `hash`. A directory is hashed over its sorted file list: each file's path relative to it, size and hash;
- `tracepoints`: the kernel tracepoints the eBPF tier attaches to (`raw_syscalls/sys_enter`, `raw_syscalls/sys_exit`,
  `task/task_newtask`, `sched/sched_switch`), each with the hash of its tracefs `format` file. `unreadable` when
  tracefs cannot be read (the host, as a user; the VM, as root, reads it). Empty when the eBPF tier was not active;
- `env`: the host and this run's pinning. `cpu_model`, `online_cpus`, `governor` (the cpufreq governors of CPUs
  0..N-1, summarized: `performance x8`, or `mixed: …`; `unreadable`), `turbo` (`on`, `off` or `unknown`: intel_pstate's
  `no_turbo`, else cpufreq's `boost`), `smt` (`on`, `off` or `unknown`), `isolated` and `nohz_full` (the kernel lists,
  `""` when none), `affinity` (the target's `Cpus_allowed_list`, read from `/proc/<pid>/status` while the child is held,
  before it runs), `kernel` (the release) and `kernel_version`, `perf_event_paranoid`, `setarch_no_randomize` (the
  personality has ADDR_NO_RANDOMIZE, so the run was under `setarch -R`), `load_start` and `load_end` (the first three
  fields of `/proc/loadavg`), and `env_hash`: an xxh64 over the fields that must match for two runs to be compared
  (`cpu_model`, `online_cpus`, `governor`, `turbo`, `smt`, `isolated`, `nohz_full`, `affinity`, `kernel`). The load
  averages are reported and not hashed;
- host (top level, as before): `host_cpu`, `host_cpus`, `kernel`, `perf_event_paranoid`, `governor` (CPU 0's, `""` when not
  readable).

`diff` refuses a pair whose hard fields differ (`tier`, `ebpf`, `events`, `syscall_stacks`, `probes`, `unwind`,
`stack_bytes`, `hz`, `counter_ms`, `offcpu`, `fault_stacks`): they change the metrics. It warns for the rest. The
warnings name a differing `binaries` (build fingerprint), `inputs`, `tracepoints`, `target_exe`, `target_build_id`,
`argv` and bloodhound's build, and, when `env_hash` differs, one line listing each `env.*` field that differs
(`bh_analyze.env_warnings`). When one side has no environment (sealed before the block), the warning says it was not
compared. A run without `meta` (sealed before this block existed) is diffed with a warning that the settings were not
checked.

## Run sets (set.json)

`bloodhound bench` writes a set directory `DIR/<set_id>/` (`set_id` is `<label>-<UTC>-<4 hex>`, as a run id):

```
DIR/<set_id>/
  set.json                 the set (schema bloodhound.set.v1)
  runs/<run_id>/           the measured runs, each a run directory (manifest, summary, tables)
  warmup/<run_id>/         the warmup runs (not in set.json)
```

`set.json`:

- `kind`: `observed` (runs under observation) or `plain` (`--plain`: no observation, rusage only);
  `command`, `requested` (measured runs), `warmup`;
- `meta`: the first run's `meta` (plain sets: the target and host, with `tier` `plain`);
- `runs`: `[{run_id, dir, exit_code}]` in run order (`dir` is `""` for plain runs);
- `metrics`: `[{name, values}]`, one series per metric every run has, one value per run in run order. The names are
  the summary's metrics (`wall_ns`, `user_ns`, `sys_ns`, `counter.instructions`, `fn.<name>.self_pct`, ...); plain
  sets have `wall_ns`, `user_ns`, `sys_ns`, `maxrss_kb`, `minflt`, `majflt`, `nvcsw` and `nivcsw`;
- `functions`: `[{key, name, self_pct, total_pct}]`, one series per function key any run has (the shares of each
  run's on-CPU samples, 0 where a run did not see the function).

`bench --abba` writes two sets (`<label>-<stamp>-a` and `-b`) and `<label>-<stamp>-abba.diff.json`, the diff of the
two. A run directory is a set of one: `diff` reads either.

## Sessions (`bench --abba`: session.json, summary.json)

A session is one `bench --abba` invocation (`pkg/cli/sets.blood`; the statistics are in `pkg/analyze/protocol.blood` and
`facts.blood`). It writes `DIR/<session_id>/`:

- `a/`, `b/`: the two sides' sets (`set.json`, `runs/<run_id>/`), interleaved in ABBA rounds: round i runs A then B, or B then A.
- `aa/a/`, `aa/b/`: the A/A block, only with `--aa-rounds N` (N rounds per side, the same command on both sides).
- `session.json`: the settings and what was measured. It is written first with `complete: false` and again at the end with
  `complete: true`, so an unfinished session says so. Fields: `schema` (`bloodhound.session.v3`), `session_id`, `complete`,
  `interleaved` (true), `rounds`, `aa_rounds`, `command_a`, `command_b` (the argv with each side's own binary written as
  `<binary>`), `inputs`, `session_seq`, `lock_path`, `lock_wait_ms`, `loadavg`, `allow_fail`, `skip_identical`, the set
  directories `a_session`, `b_session`, `aa_a_session`, `aa_b_session`, `same_code`, `same_argv`, `same_inputs`,
  `identical`, and `prior_sessions_of_pair` (how many sessions on this host measured the same two binaries before).
- `diff.json`: the facts of `a/` against `b/` (the shape in "Facts" below).
- `summary.json`: `session_id`, `session` (its directory), `complete`, `rounds`, `aa_rounds`, `interleaved`, `same_code`,
  `same_argv`, `same_inputs`, `identical`, `prior_sessions_of_pair`, `session_seq`, `lock_wait_ms`, `loadavg`,
  `comparability` (see below), `metrics` (a map from metric name to its facts, judged on the paired rounds), and
  `noise_floor` (a map from metric name to its A/A floor; empty without `--aa-rounds`).

stdout carries `summary.json`'s content on one line. The round order is the ABBA schedule (`std.perf.stats.build_abba_schedule`):
the first pair measures the two sides once (and `same_code` is decided there), the A/A block follows it when asked for, and
the remaining rounds complete the session.

Each noise floor, `noise_floor.<metric>`:

- `pct`: the larger distance of the A/A interval's bounds from 1, in percent: how far a pair of the same code strays on this host.
- `time_ratio`, `ratio_ci` (`[lo, hi]`), `ci_excludes_one` (the interval lies wholly on one side of 1), `rounds` (the smaller side's
  count), `ratio_basis` and `ci_note`, as in "Facts".

Identity: `same_code` is `bh_capture.same_code` (the same binary fingerprints, in the same roles). `same_argv` compares the
arguments after the program, with each side's own binary (argv[0] and its `--binary` path, the first two `--binary` paths)
written as `<binary>`, so a copy of the same code run with the same arguments is the same argv. `same_inputs` compares the
pinned input hashes. `identical` is all three. Identical code is measured like any other pair: its rounds are kept and its
facts are reported. `--skip-identical` is the opt-in that stops after the probe pair.

Comparability (`comparability`): every field whose value differs between the two sides, with both values (`differing`), and
`missing` when a side has no metadata. The fields are the observation settings (tier, unwind, hz, counter period, off-CPU,
fault stacks, events, syscall stacks, probes, stack bytes), the host and environment (`env.*`, kernel, governor), the
binaries and the inputs. A difference is a fact, not a refusal.

## Facts (`bloodhound diff`, `bloodhound compare`)

`diff` and each session's `summary.json` carry the same per-metric facts (`pkg/analyze/facts.blood`, `MetricFacts`). `metrics`
is a map from metric name to one object:

- `base`, `current`: each side's spread over its runs: `n`, `median`, `iqr` (the interquartile range), `mad` (the median absolute
  deviation), `min`, `max`.
- `n_base`, `n_current`: the runs on each side. `delta`: current minus base, of the medians. `delta_pct`: that over the size of
  the base median, in percent.
- `median_ratio`: the current median over the base median (0 when the base is 0).
- `time_ratio`, `ratio_ci` (`[lo, hi]`): the bootstrap 95 % interval of the time ratio, current over base (below 1 is faster),
  from `std.perf.stats.analyze_ns` with no effect threshold of its own. `time_ratio` is std's ratio; `ratio_ci` its interval.
- `ratio_basis`: `paired-rounds` (a session's A/B rounds, round i against round i), `unpaired` (two sets: their drift is in the
  interval), `exact` (a count with the same value on every run: `ratio_ci` is the ratio twice), or `none` (too few values, or none
  on one side: `ratio_ci` is empty).
- `ci_note`: `""` when the interval was computed; otherwise the reason it was not decided, as std names it.
- `mux_min`: the smallest multiplexing ratio (`time_running / time_enabled`) of the metric's counter over the runs of both sides;
  1 for a metric that is not a counter, or when no run recorded one.

Deterministic counts (`syscall.*.calls`, `.errors`, `.bytes`) and counters are `exact` when every run on each side agrees on the
value. `diff` is a `DiffOut` object: `base_session`, `current_session`, `base_runs`, `current_runs`, `same_code`, `interleaved`
(true only when the two are the `a/` and `b/` of one session), `comparability`, `warnings` (environment, missing metadata,
dropped records), `metrics`, `functions` and `stacks`. `compare` puts sessions side by side (see `pkg/cli/README.md`).

Functions (`functions.functions[]`): `key`, `name`, `status` (`paired`, `added` or `removed`: a function on one side only is never
paired), `runs_base` and `runs_current` (the runs each side's shares were taken over), the self and total shares of each side
(`base_self_pct`, `cur_self_pct`, `delta_self_pct`, `base_total_pct`, `cur_total_pct`, `delta_total_pct`: medians over the runs),
each side's self-share range (`base_self_min`, `base_self_max`, `cur_self_min`, `cur_self_max`), `ranges_overlap` (whether the
two ranges share a value), and `base_self_off_ns`, `cur_self_off_ns`.

## Query output

The query commands print one JSON document on stdout (compact, one line), and their errors on stderr with exit status 1
(a refusal of the command line is 2). `RUN` is a run directory, or `last` (the id in runs/last). Times in `--from-ms`
and `--to-ms` count from the run's origin (the start of the `target` phase, manifest `origin_ns`). Field names below are
the JSON names; `u64::MAX` (18446744073709551615) stands for "none" where a row names no function.


### Evidence ids

Every hot row names the evidence behind its number, and `explain RUN ID` takes the id:

- a stack-backed row (a `top` row, a summary `hot_functions` row) has `evidence_id` = `<kind>:<stack_id>`: `on_cpu:N` for on-CPU rows, `off_cpu:N` for off-CPU rows, `syscall:N` for a syscall row (the trie node of its heaviest span stack). The node is the row's `stack_id`, so the id is stable for that run;
- a summary finding (`findings`) has `evidence_id` = `finding:<code>:<subject>` (the code and the subject as the finding names them);
- a bare integer is a stack id (the first form of `explain`).

`explain RUN on_cpu:N` (or `off_cpu:N`, `syscall:N`) prints `StackEvidence`: `id`, `run`, `kind`, `stack_id`, `hash` and `path_hash`
(the stacks table's hashes: `hash` joins one build, `path_hash` joins builds; 0 when the run predates them), `window` and `unit`
(samples, or ns of blocked time for off_cpu), `self_count` (the node's own count in the window and filter), `time` (`first_ms` and
`last_ms` of its own samples, from the run's start), `threads` (per `tid`: its own count and `pct_of_self`, the base being
`self_count`), `procs` (per `proc_id`, the processes table's row: its own count and `pct_of_self`), `explain` (the `explain` object: frames, the run's and the filter's counts with their bases), `ci` (the basis of any
interval: a single run has none; a bench session's directory is named when the run sits in one), `reproduce` (the exact commands that
reproduce each number: the explain, the function's `top --stacks`, `lines` and `disasm`), `links` (`leaf_function`, its `lines` and
`disasm` commands, the `locks` command when the run has a locks table, and `links_table` when it has one) and `notes`.
`explain RUN finding:CODE:SUBJECT` prints `FindingEvidence`: the finding's row (`code`, `severity`, `subject`, `title`, `value`,
`threshold`, `function_id`, `nr`, `stack_id`, `next`), `reproduce` (its `next` command) and `stack` (the `StackEvidence` of its
hottest stack, or null when `stack_id` is 0). Refusals (a missing stack, finding or id) are on stderr with exit 1; an id that is
not evidence is a usage error (exit 2).

`top` rows also carry `run_pct` and `filter_pct`: the row's share of the run's total and of the filter's total, for the same
metric as `value` (self or total, of the kind's total). Without --pid or --exe they are equal. `TopOut.pct_base` names the base of
`value` (`filter` under --pid or --exe, else `run`); `run_pct` is always of the run. `top --kind locks` stack rows (scope stack)
carry `frame` (the leaf function's name) and `user_location` (file:line of the leaf's user frame; "" when none).

### top

`top RUN [--kind function|on_cpu|off_cpu|syscall|fault] [--by self|total|count|time|syscall|syscall_stack] [-n N] [--from-ms MS] [--to-ms MS]`
prints `TopOut`: `run` (the directory), `kind`, `by`, and `rows`, largest first. Each row:

| field | type | meaning |
|---|---|---|
| `rank` | u64 | 1 for the largest row, then 2, ... |
| `name` | str | the function's demangled name (`rfx::hot_spin`), or the syscall's name |
| `value` | f64 | the measure, in the unit of `metric` |
| `metric` | str | `self_pct` or `total_pct` (function, on_cpu: percent of the on-CPU samples), `self_off_cpu_ms` or `total_off_cpu_ms` (off_cpu), `calls` or `total_ms` (syscall, by count or time), `faults` (fault: the count of page-fault samples) |
| `user_location` | str | `file:line` of the innermost user frame of the row's heaviest stack ("" when unknown) |
| `function_id` | u64 | the function's id in the run (`functions`); u64::MAX for a syscall row |
| `stack_id` | u64 | the row's heaviest stack (the trie node `explain` takes); 0 when it has none |
| `preempted_ms`, `blocked_ms` | f64 | off_cpu rows: the row's time split (preempted is runnable; blocked is the rest), in ms on the row's `--by` basis |
| `state` | str | off_cpu rows with `--by self`: the state of the row's largest blocked wait (`interruptible`, `uninterruptible`, `other`, or `unknown` in the perf tier); `""` when none, and for other kinds or `--by total` |
| `syscall` | str | off_cpu rows with `--by self`: the blocking syscall of the row's largest blocked wait (`""` when none); `unknown` in the perf tier |
| `waits` | [WaitMs] | off_cpu rows with `--by self`: every wait of the row's self samples, largest first. `WaitMs`: `state`, `syscall` (`""` none), `args` (the argument summary, `""` when none), `ns` and `ms`. The rows partition the row's self off-CPU time by key (preempted rows included, with `state` `preempted`) |

`--kind fault` needs the run's page-fault stacks (`run --fault-stacks`): without them it is refused with that hint. Its
rows are the functions whose leaf samples are page faults; `value` is the count.

`top RUN --kind off_cpu --by syscall` and `--by syscall_stack` print `SyscallWaitOut` instead: `run`, `kind` (`off_cpu`), `by`,
`filter` (the `--pid`/`--exe` filter as given, "" for none), `pct_base` (the base of `pct_blocked`), `blocked_ms_total` (the window's
blocked off-CPU time, every syscall and stack: every state but preempted), and `rows`, largest blocked first. Each row: `rank`,
`syscall` ("none" for a switch-out that was not in a syscall; "unknown" in the perf tier), `function` (the leaf function of the
stack, for `syscall_stack` only; "" for `syscall`), `stack_id` (the stack's trie node, for `syscall_stack`; 0 for `syscall`),
`blocked_ms`, `preempted_ms`, `samples` (the rows summed), and `pct_blocked` (of `blocked_ms_total`). The blocking syscall is the
kernel's (the eBPF tier): this is where "what was this thread waiting on" is answered per syscall and per stack. It needs
`--kind off_cpu`; the other kinds refuse `--by syscall`.

`top RUN --stacks FUNCTION [--kind function|off_cpu|fault] [-n N]` prints `StacksOut`: `run`, `function` (the name as
given), `kind`, `total` (the function's count of the kind, over its leaf samples), and `stacks`, its heaviest stacks
first. Each stack:

| field | type | meaning |
|---|---|---|
| `rank` | u64 | 1 for the heaviest |
| `stack_id` | u64 | the trie node (`explain` takes it) |
| `hash` | u64 | the stack's `hash` (`stacks`): same-build identity; joins stacks of runs with one `target_build_id` |
| `path_hash` | u64 | the stack's `path_hash`: the cross-build identity (function keys only) |
| `count` | u64 | the stack's count of the kind |
| `share_pct` | f64 | `count` as a percent of `total` |
| `path` | [str] | the function names from the root to the stack's leaf, outermost first |

Several stacks can share one `path_hash` (the same functions reached at different call sites): they are listed apart. An
unknown function is refused, naming the function.

`top --set SET` (no RUN) prints `SetTopOut`: `set`, `kind`, `runs`, and `rows` (`SetTopRow`: `key`, `name`, `runs`,
`self_median_pct`, `self_min_pct`, `self_max_pct`, `spread_pct`, `total_median_pct`), each function's median and spread
over the set's runs (a run that did not see a function counts it as 0).

### top --kind processes

`top RUN --kind processes [-n N] [--from-ms MS] [--to-ms MS] [--pid N] [--exe SUBSTR]` prints `ProcTopOut`: `run`, `kind`
(`processes`), `by` (`on_cpu`), `filter` (the filter as given, "" for none), `run_on_cpu_ms` (the run's on-CPU total in the window), `total_on_cpu_ms` (the filter's), and `rows`, one per process
image, largest on-CPU first. Each row: `rank`, `proc_id`, `pid`, `ppid`, `parent_proc_id`, `exec_seq`, `exe`, `exe_source`,
`comm`, `argv` (the JSON array), `argv_source`, `start_ms` and `end_ms` (from the run's origin; `end_ms` 0 when unknown),
`on_cpu_ms` (and `on_cpu_ns`), `off_blocked_ms` and `off_preempted_ms` (the samples' off-CPU time, split as in `top`),
`faults` (the page-fault samples of the image, with `--fault-stacks`), and `threads` (the threads of its pid: every image of a
pid shows the pid's count, from the `threads` table). `pct_run_on_cpu` is the row's share (0 to 100) of the run's on-CPU time
in the window, and `pct_filter_on_cpu` its share of the filter's (the rows listed); the header's `run_on_cpu_ms` is the
run's total and `total_on_cpu_ms` the filter's. Without a filter the two shares are equal. The sum of `on_cpu_ns` over all rows
is the filter's on-CPU total.
Syscall counts and times per process are not attributed yet (the spans carry no `proc_id`): `top --kind syscall` with
`--pid` or `--exe` is refused with that reason.

`--pid N` keeps the samples of the image(s) whose pid is N; `--exe SUBSTR` keeps those whose exe contains SUBSTR. Both
apply to `top` (function, on_cpu, off_cpu, processes) and `hot-path`, whose percentages are then of the selected samples.
`hist` has no per-process sketches, so it refuses them. `explain` takes them too (its counts are the filter's, with `pct_base`), and `report` adds a `filter` object (see below).
A fork image that has not exec'd yet (`exec_seq` 0) carries its parent's exe, so `--exe` counts it; its on-CPU is in the image it execs into.

### top --kind locks

`top RUN --kind locks [-n N]` prints `LocksTopOut`: `run`, `kind` (`locks`), `by` (`wait_ms`), `note` (empty, or why
the run has no locks table), `total_wait_ms` (the contended waits of all addresses), and two lists of at most `N`
rows, largest contended wait time first: `addrs` (scope `addr`) and `stacks` (scope `stack`). Each row: `rank`, `scope`,
`key`, the `locks` counts (`waits`, `contended`, `eagain`, `timedout`, `interrupted`, `wakes`, `woken`, `linked`,
`unlinked`, `top_waker_tid`, `top_waker_links`), `wait_ms`, and `p50_us` and `p99_us`. The rows are whole-run, so
`--from-ms`, `--to-ms`, `--pid` and `--exe` are refused. The links themselves are in `links`: join on the span ids.

### top --kind io

`bloodhound top RUN --kind io [-n N]`: the block requests by (device, op), ranked by total latency. Each row: `requests`,
`bytes`, `target_requests` and `other_requests` (by issuer), `errors` (status not 0), `total_ms` (the sum of the durations),
`p50_us`, `p99_us` and `max_us` (nearest-rank over the group's durations). Whole-run only (no window, no --pid or --exe). With
no blockio table the note says why.

### explain

`explain RUN STACK_ID [--kind on_cpu|off_cpu] [--pid N] [--exe SUBSTR] [--from-ms MS] [--to-ms MS]` prints `ExplainOut`: `run`,
`stack_id`, `kind`, `unit` (the kind's unit: samples or ns), `pct_base` ("filter" when --pid or --exe is given, else "run"),
`filter` (as given, "" for none), `run_total` and `filter_total` (the kind's totals in the window, without and with the filter),
`self_count` and `total_count` (the node's own and subtree counts, of the pct_base), `self_pct` and `total_pct` (of pct_base),
`self_pct_run` and `total_pct_run` (always of `run_total`), `user_file` and `user_line` (the innermost user frame), and `frames`,
the stack's frames root first. Each frame
(`FrameOut`): `depth`, `stack_id`, `function`, `module`, `file`, `line`, `inline_depth` (0 = innermost), `inlined_into`
(the caller's function when this frame is inlined, "" otherwise), `user_file` and `user_line`.

### hot-path

`hot-path RUN [--kind on_cpu|off_cpu] [--min-pct P] [-n N] [--from-ms MS] [--to-ms MS]` prints `HotPathOut`: `run`, `kind`,
`unit`, `total_count` (the kind's total), `min_pct` (P), `path` (the steps followed from the root while each keeps at least P
percent of its parent), `stop_stack_id` (where the path stops), and `fanout` (the N heaviest groups of children of that
node). Each step (`PathOut`): `stack_id` (the group's heaviest node), `depth`, `function`, `location` (the frame's place as the
trie records it, file:line when known), `user_location`, `total_count`, `nodes` (how many trie nodes the function covers
there: one function at several call sites is several nodes), `pct_of_total` and `pct_of_parent`.

### hist

`hist RUN NAME [--kind syscall|function|phase] [--from-ms MS] [--to-ms MS]` (NAME may be `kind.name`, e.g. `phase.target`)
prints `HistOut`: `run`, `kind`, `name`, `source` (`sketch`: the run's KLL sketch; `window`: rebuilt from the spans in the
window), `count`, `min_ns`, `p50_ns`, `p90_ns`, `p99_ns`, `p999_ns`, `max_ns` (floats, ns), and `total_ns` (exact).
`hist RUN` with no NAME prints `HistList`: `run` and `sketches`, one `SketchEntry` per sketch file (`kind`, `name`, `file`).
The phases a run has are `setup`, `attach` (the wait for the collector's sessions, between the target's setup and its
release) and `target`.

### report

`report RUN [--pid N] [--exe SUBSTR]` prints the run's `summary.json`; with a filter it prints `{"filter": {spec, processes, on_cpu_ms,
run_on_cpu_ms, pct_base ("run"), pct_run_on_cpu}, "summary": ...}`, the filter's processes and their on-CPU share of the run. The
summary's `processes` block (below) is the run's, not the filter's. The unfiltered output is the summary itself (`bloodhound.summary.v1`, the same text `seal` and `run` print); `metrics.json`
and `findings.json` are written next to it. Top-level fields: `schema`; `run` (`id`, `label`, `argv`, `cwd`, `exe`, `wall_ns`,
`target_wall_ns`, `exit_code`, `signalled`, `sample_hz`, `collectors`, `bloodhound_version`, `kernel`); `headline` (one
object: `wall_ms`, `target_wall_ms`, `user_ms`, `sys_ms`, `cpu_util`, `maxrss_kb`, `syscalls`, `syscall_errors`,
`syscall_ms`, `ctx_switches_voluntary`, `ctx_switches_involuntary`, `page_faults_minor`, `page_faults_major`,
`samples_on_cpu`, `off_cpu_ms`, `ipc`, `counters_multiplexed`, `counter_mux_min`, `drops`, `throttled`);
`top_syscalls` and `by_physical` and `off_cpu` (arrays of the rows the summary ranks); `hot_functions` (rows with
`function_id`, `stack_id`, `function`, `self_pct`, `total_pct`, `user_location`, `inlined_into`); `findings` (the
ranked findings: `code`, `severity`, `subject`, `title`, `value`, `threshold`, `function_id`, `nr`, `stack_id`, `next`),
`all_findings` and `findings_total`; `diff` (null unless the run had a baseline: see `diff` below); `dir` (the run
directory); `next` (the suggested next commands, as text); and `metrics` (the flat metrics that `diff` and `bench` read).
The summary has no phase list: the phases are in `hist` and in the `spans` table.

The `processes` block (`ProcRow`, at most 3; `process_images` counts the run's images) is the per-process view that fits the
4.5 KB budget: the process images with the most on-CPU time, in rank order, each with `rank`, `proc_id`, `pid`, `exe`, `argv` (its
first arguments, joined by spaces, within 60 bytes; "(+N not shown)" counts the ones left out), `on_cpu_ms`, `blocked_ms`,
`preempted_ms`, `faults`, `threads`, and `pct_run_on_cpu` (percent of the run's on-CPU time in the window; the base is the run).
Images with no on-CPU time are left out. It is read back from the tables of the same seal, so `seal` and `run` agree. The
budget trims `processes` last among the listed rows (after findings, `by_physical` and `off_cpu`), always keeping one.

### seal


`seal CAPTURE` (a `capture/` directory, or a run directory whose capture was kept) writes a new run and prints its summary
(as `report` does). `--binaries DIR` finds a mapped binary that has moved, by the build-id or the content hash recorded
in `capture/binaries.txt`; a module found under another file name keeps the name it is found under (`functions.key`).

### diff

`diff BASE CURRENT [--metric NAME] [--force]` prints `DiffOut`: `base` and `current` (the run directories), `base_runs` and
`current_runs` (the runs each side aggregates: 1 for a run directory), `comparable` (`ok`, `forced`, `refused` (the fields
that differ), `warnings`), `verdict` (`PrimaryOut`: `metric`, `found`, `why`, `method`, `primary_verdict`, `verdict`,
`reason`, `base`, `current`, `ratio`, `ci_lo`, `ci_hi`, `n_base`, `n_current`, `post_hoc`), `deltas` (one verdict per
metric), `functions` (the functions paired on `key`: `functions`, `collisions`, `note`, `unsymbolized_base`,
`unsymbolized_current`; see "Verdicts" below), `stacks` (the top stacks of both runs, paired on `hash` or on `path_hash`:
`method`, `paired`, `added`, `removed`, `base_samples`, `cur_samples`, `multi_base`, `multi_cur`, `note`, `stacks`), and
`interleaved` (the interleaved-run fields). A run sealed before the keyed `functions` table existed is refused for the
pairing with "seal it again".

### bench, verdict

`bench` prints `BenchOut`: `set` (the set's directory), `set_id`, `kind`, `runs`, `warmup` and `command` (the measured command
line). The sessions it writes are described in "Sessions" below. `verdict` prints the combined verdict of two sessions
(see "Verdicts" below).

### doctor, last

`doctor` prints the environment checks as JSON (`Doctor`: `kernel`, `perf_event_paranoid`, `perf_sampling_on_child`, `perf_detail`, `ebpf_active`, `ebpf_detail`). `runs/last` holds the newest run's id and a trailing newline; the query
commands read it for `last`.

### events

No query command reads the `events` table yet. Its `page_fault` rows are read by `top --kind fault` (with the `samples`
table, which holds the same faults with their weights); the others (`switch_out`, `fork`, `exit`, `exec`) are for the
reader of the table.

## Reading the tables

### pyarrow

Verified against a run of `rfx hot` (`scripts/test.d/trace.sh` runs this script):

```python
# /// script
# dependencies = ["pyarrow"]
# ///
# Self and total shares of one function on the on-CPU samples, through the stack trie (pyarrow only).
import sys
import pyarrow.ipc as ipc

run, func = sys.argv[1], sys.argv[2]
tables = f"{run}/tables"
stacks = ipc.open_file(f"{tables}/stacks.arrow").read_all()
frames = ipc.open_file(f"{tables}/frames.arrow").read_all()
functions = ipc.open_file(f"{tables}/functions.arrow").read_all()
samples = ipc.open_file(f"{tables}/samples.arrow").read_all()

# The function's id, then the frames that belong to it.
names = functions.column("name").to_pylist()
fid = functions.column("function_id").to_pylist()[names.index(func)]
hit = {f for f, g in zip(frames.column("frame_id").to_pylist(), frames.column("function_id").to_pylist()) if g == fid}

# Parents come before children in the trie, so one pass marks every node with the function somewhere above it.
frame_of = stacks.column("frame_id").to_pylist()
parent_of = stacks.column("parent_id").to_pylist()
under = [False] * stacks.num_rows
for i in range(1, stacks.num_rows):
    under[i] = frame_of[i] in hit or under[parent_of[i]]

on_cpu = [s for s, e in zip(samples.column("stack_id").to_pylist(), samples.column("event").to_pylist()) if e == "on_cpu"]
self_n = sum(1 for s in on_cpu if frame_of[s] in hit)
total_n = sum(1 for s in on_cpu if under[s])
print(f"{func}: self {100 * self_n / len(on_cpu):.1f} %, total {100 * total_n / len(on_cpu):.1f} %")
```

Run it as `uv run snip.py runs/<run_id> rfx::hot_spin`; it prints:

```text
rfx::hot_spin: self 70.1 %, total 70.1 %
```

### polars

Verified against the same run:

```python
# /// script
# dependencies = ["polars"]
# ///
# The same self share in polars: join the samples to their leaf frame's function, then count by name.
import sys
import polars as pl

run = sys.argv[1]
t = f"{run}/tables"
samples = pl.read_ipc(f"{t}/samples.arrow")
stacks = pl.read_ipc(f"{t}/stacks.arrow")
frames = pl.read_ipc(f"{t}/frames.arrow")
functions = pl.read_ipc(f"{t}/functions.arrow")

leaf = (samples.filter(pl.col("event") == "on_cpu")
        .join(stacks.select("stack_id", "frame_id"), on="stack_id", how="left")
        .join(frames.select("frame_id", "function_id"), on="frame_id", how="left")
        .join(functions.select("function_id", "name"), on="function_id", how="left"))
total = leaf.height
print(leaf.group_by("name").len().sort("len", descending=True).with_columns((pl.col("len") * 100 / total).round(1).alias("self_pct")).head(3))
```

```text
shape: (3, 3)
┌────────────────┬─────┬──────────┐
│ name           ┆ len ┆ self_pct │
╞════════════════╪═════╪══════════╡
│ rfx::hot_spin  ┆ 721 ┆ 70.1     │
│ rfx::warm_spin ┆ 207 ┆ 20.1     │
│ rfx::cold_spin ┆ 101 ┆ 9.8      │
└────────────────┴─────┴──────────┘
```

`bloodhound top` gives the same self and total numbers from the same tables.

## Query output

The JSON of the query commands. Each command's own options are in `pkg/cli/README.md`. A run sealed before a field
existed has no column for it: the field reads as its empty value (`""`, `0` or `false`), never as an error.

### top

`{run, kind, by, rows: [...]}`, the rows sorted by `value` (largest first) and numbered from `rank` 1.

| field | type | meaning |
|---|---|---|
| `rank` | uint64 | 1-based position in the sorted rows |
| `name` | str | the function's demangled name (`function`, `off_cpu`); the span name for `syscall` rows |
| `value` | f64 | in the unit of `metric` |
| `metric` | str | `self_pct` or `total_pct` (percent of on-CPU samples); `self_off_cpu_ms` or `total_off_cpu_ms` (blocked time); `calls` or `total_ms` for `syscall` rows |
| `user_location` | str | `file:line` of the nearest frame in the program's own sources, from the row's heaviest stack (`stack_id`), at that frame or outward toward the root; `""` when there is none |
| `user_location_kind` | str | what `user_location` is. `definition`: the row's own function is in the program's sources, so the line is in its own code. `call_site`: the function is outside the program's sources (Blood std, the runtime, a library), so the line is where the program called it. `""` when there is no `user_location` |
| `def_location` | str | the function's own declaration as `file:line` (`functions.def_file`, `def_line`); `""` when DWARF has none, and for `syscall` rows |
| `function_id` | uint64 | into `functions`; `18446744073709551615` (u64::MAX) for a `syscall` row, which names no function |
| `stack_id` | uint64 | the trie node of the row's heaviest stack; `explain` takes it; 0 when the row has none |

A runtime helper row (`std.rt.buf_free_bytes`, say) is the case that needs both: its `user_location` is the call site
in the program (`call_site`), and its `def_location` is where the helper is declared.

### explain

`{run, stack_id, kind, unit, self_count, total_count, self_pct, total_pct, user_file, user_line, user_location_kind, frames: [...]}`.
The counts are the node's own and its subtree's, in `unit` (`samples` for on_cpu, `ns` of blocked time for off_cpu);
`self_pct` and `total_pct` are their shares of the kind's total.

| field | type | meaning |
|---|---|---|
| `run` | str | the run directory |
| `stack_id` | uint64 | the trie node explained |
| `kind` | str | `on_cpu` or `off_cpu` |
| `unit` | str | `samples` or `ns` |
| `self_count`, `total_count` | uint64 | the node's own and subtree counts, in `unit` |
| `self_pct`, `total_pct` | f64 | their shares of the kind's total, in percent |
| `user_file`, `user_line` | str, uint64 | the nearest frame in the program's own sources, at the node or outward; `""` and 0 when none |
| `user_location_kind` | str | `definition` or `call_site` for `user_file:user_line`, as in `top`; `""` when none |
| `frames` | array | the node's path from the root, root first; `frames[-1]` is the node itself |

Each entry of `frames`:

| field | type | meaning |
|---|---|---|
| `depth` | uint64 | the trie depth of this frame (number of frames from the root) |
| `stack_id` | uint64 | the trie node of the path up to this frame |
| `function` | str | the function's demangled name |
| `module` | str | the module (binary or shared object) |
| `file`, `line` | str, uint64 | the source location of this frame: for an innermost inline level, the line-table row at the pc; for an outer one, the call site of the frame inlined into it. `0` when unknown |
| `line_approx` | bool | true when `line` is approximate. The row at the pc had line 0 (a compiler artefact), so `line` is the nearest non-zero row of the same function or, when there is none, the call site of the inlined callee (or the declaration of a function that is not inlined). `file` goes with it |
| `inline_depth` | uint64 | 0 for the innermost inline level; grows outward |
| `inlined_into` | str | the function this inline level sits in (`""` when not inlined) |
| `user_file`, `user_line` | str, uint64 | the nearest frame in the program's own sources, at this frame or outward (`""`, 0 when none) |
| `user_location_kind` | str | `definition` (the frame is in the program's sources) or `call_site` (the location is an outer frame's); `""` when none |
| `def_location` | str | this frame's function declaration as `file:line`; `""` when DWARF has none |

### lines (`bloodhound lines RUN FUNCTION`)

One function's self samples by source line and by instruction address, from the stack trie (read only, nothing is
stored). `--kind on_cpu|off_cpu`, `-n N` (lines kept, default 20, 0 for all) and the window and process options
of `top`. The unit is the kind's (samples, or ns of blocked time for off_cpu). `bh_analyze.function_lines` counts; the
walk over the trie is in `pkg/cli/lines_cmd.blood`. Field by field:

- A **leaf** is a sample's innermost frame. Its **physical** frame is the out-of-line function the address sits in: the
  outermost frame of the leaf's inline chain (walking outward while the parent is the next inline level).
- `self_count`: samples whose leaf is the function (its `top` self row, the same count). `lines[].self_count` sums to it.
- `inlined_count`: samples whose leaf is in code inlined into the function (physical frame is the function, leaf is another
  function). `physical_count`: the samples in the function's own body (its leaves and the inlined ones). `kind_total`: all
  samples of the kind, the base of `self_of_kind_pct` and `physical_of_kind_pct`.
- `lines[]`, one per file:line, sorted by the larger of `self_count + call_site_count` and `inlined_own_count`, then file and
  line. Three counts per line, each with its own percentage base:
  - `self_count` (base `self_count`): the function's own leaves at this line.
  - `call_site_count` (base `inlined_count`): the inlined leaves whose call into the function is this line. The call line is
    in the function's file, so it is that file's line.
  - `inlined_own_count` (base `inlined_count`): the same inlined leaves at their own file:line (the callee's source). Both
    `call_site` and `inlined_own` sum to `inlined_count`.
  - `source`: the line's text when the file is readable, "" otherwise. `lines_total` counts the lines before the `-n` cut.
- `pcs[]`: the instruction addresses of the function's leaves (a leaf whose own function is the function, or whose physical
  frame is), by address. `addr` is the run's runtime address (ASLR: compare within one run only), `count`, `pct` (base
  `pc_count`, the sum of the `pcs` counts, `pc_count` at the top), `file`/`line` (the innermost line at the address),
  `leaf_function` (the innermost level: the function, or an inlined callee) and `phys_function` (the out-of-line body the
  address sits in). An inlined function's addresses are in its caller's body (`phys_function`). This is the per-address
  aggregate for disassembly (the `disasm` query reuses it). The frames table has no module offset, so an address maps to
  the file through the run's mapping, not yet through this query.
- `bases` names each percentage's base as text.

Example: `bloodhound lines last bfx.spin -n 2` on bfx's `hot` gives line 74 (the LCG step) and line 73 (the loop); `bfx.hot_spin`
has no self line but its `call_site` line 81 and `inlined_own` line 74, since `spin` is inlined into it. perf and llvm-symbolizer
agree on the shares within the run-to-run spread (`scripts/test.d/lines.sh`).

### disasm (`bloodhound disasm RUN FUNCTION`)

One function's machine code, as JSON (`--text`: one line per instruction). `function` is named as top prints it; the code
is the ELF symbol that holds the function's frames (its `symbol`, with `addr` and `end`, the vaddr range; `size` its size).
Each instruction in `insns` has `addr` (the vaddr), `offset` (from `addr`), `bytes` (hex), `mnemonic`, `operands`, `decoded`
(false: no text here, see `bad` and `len_mismatch`), `flow`, `target_kind` and `target` (absolute, for a direct branch or a rip-relative
operand), `target_symbol`, `target_in_symbol`, `file` and `line` (DWARF, the innermost), `samples` (the leaves at that address) and `pct`
(base: `samples`, the symbol's own samples, named in `pct_base`). `samples` is the on-CPU count of the leaves whose address is in
the symbol's code (inlined code included, as `lines` counts a body); `samples_pct` is of the run's `kind_total` (`samples_pct_base`).
`skid` says how a count relates to its instruction: a sample is taken at the instruction after the one that stalled.
Counts: `instructions`, `decoded`, `unknown` (no text), `bad` (bytes binfmt cannot decode) and `len_mismatch`.
Its module is the file the frames name (`module`): a shared object's code is read from that file. A function with no sized
symbol in its module (a stripped build) is refused with exit 1. Frames need the frames table's `offset` column, so a run
sealed before it must be sealed again. The length is binfmt's; the text is `pkg/disasm` (its README lists what it decodes).

### binary

`bloodhound binary FILE` prints one object, facts only. `path`, `readable`, `size`, `file_hash`, `build_id`,
`build_fingerprint` and `text_hash` are the identity a run's manifest records (the same code, `binary_id`). `elf` holds
the file's own facts, each reading with its basis where one is needed:

- `is_elf`, `error`: a file that is not ELF64 little-endian has `is_elf` false and says why.
- `class`, `endian`, `etype` (`rel`, `exec`, `dyn`, `core`, `other`), `machine` (`x86-64`, `bpf`, `other:N`), `entry`.
- `interpreter` (the PT_INTERP path, `""` when none), `needed`, `rpath`, `runpath` (DT_NEEDED, DT_RPATH, DT_RUNPATH).
- `has_dynamic`; `relro` (`none`, `partial` or `full`, with `relro_basis`); `bind_now` (DT_BIND_NOW, DF_BIND_NOW or DF_1_NOW).
- `gnu_stack`: the PT_GNU_STACK flags as R/W/X letters, or `absent`; `nx_stack`: `yes`, `no` or `absent`.
- `pie` (ET_DYN with PT_INTERP) and `pie_basis`.
- `stack_chk_fail`: an undefined `__stack_chk_fail` import; `stack_protector_basis` says what its absence does not show.
- `fortify_imports`: the undefined `__*_chk` names (glibc FORTIFY; C and C++); `fortify_basis`.
- `cet_property` (a .note.gnu.property section exists), `cet_ibt`, `cet_shstk` (the bits of GNU_PROPERTY_X86_FEATURE_1_AND).
- `symbol_table`, `symbol_source` (`symtab`, `dynsym` or `none`), `stripped` (no .symtab).
- `debuginfo` (.debug_info present), `debug_sections` (the count of .debug_* sections), `debuglink` (.gnu_debuglink's name).
- `fp_sample`: `sampled` FUNC symbols of .text (at most 256, evenly spaced), `fp_prologue` of them starting with
  push rbp; mov rbp,rsp (after an optional endbr64), and `basis`.
- `eh_frame`: `present`, `bytes`, `hdr` (.eh_frame_hdr), `fdes` (FDEs decoded), `funcs` (FUNC symbols of .text, size 4 or
  more), `funcs_with_fde` (those whose start is an FDE's pc_begin), `skipped` (entries of a pointer encoding not read), `basis`.
- `comment` (the distinct .comment strings), `rustc_version` (the first .comment entry naming rustc, `""` when none).
- `blood_symbols` (symbols named `blood$...`), `blood_blame_section` (.blood_blame present).
- `dep_inventory`: `present`, `section` (.dep-v0), `compressed_bytes`, `json_bytes`, `error`, `packages_total`, and
  `packages` (`name`, `version`, `source`, `kind`, `root`) from the embedded cargo-auditable JSON.

### size and size-diff

`bloodhound size FILE [--by section|symbol|crate|file] [-n N]` prints `{by, pct_base, totals, rows}`. `totals` has
`file_bytes`, `alloc_bytes` (the SHF_ALLOC section sizes; .tbss is left out, it takes no address), `text_bytes`,
`attributed`, `unattributed`, `overlap`, `symbol_source` and `rows_total`. Each row has `key`, `bytes`, `count`, `pct` and
`alloc`; `pct` is of the base that `pct_base` names. `-n N` keeps the first N rows (default 20, 0 for all) and
always the unattributed row.

- `--by section`: the rows are the sections' file bytes (NOBITS takes none) and one row, `(unattributed: headers and
  padding)`, for what no section covers. The rows add up to `file_bytes`. Base: file bytes.
- `--by symbol|crate|file`: the rows add up to `attributed`, and `attributed + unattributed - overlap == alloc_bytes`.
  Symbols are FUNC, OBJECT and IFUNC with a size, in SHF_ALLOC sections, read from .symtab (or .dynsym when the file is
  stripped); a symbol at the same section and address as another counts once, at the larger size. `(unattributed)` is
  `alloc_bytes` minus `attributed`; `overlap` is the amount by which `attributed` exceeds the image. Base: alloc bytes.
- `crate`: the first path segment of the demangled name, split on `::` for Rust and C++ and on `.` for Blood (its
  package or namespace); `(no path)` when the name has none.
- `file`: the STT_FILE name the symbol follows in the symbol table, which is the linker's input object (for Rust, a
  codegen unit; for Blood, the object it was linked from). It is not a source file.

`bloodhound size-diff A B [--by ...] [-n N]` prints `{by, pct_base, a, b, rows_total, rows}`, with `a` and `b` the two
`totals`. Each row has `key`, `a`, `b` (bytes), `delta` (b minus a, signed), `delta_pct` (the delta as a percentage of
`pct_base_bytes`, which is A's bytes for the key, 0 when A has none), and the rows are sorted by the absolute delta. The
deltas add up to `b` minus `a` for the same `by`.
### Columns behind these fields

`frames.line_approx` (uint64, 0 or 1) carries `line_approx`. `functions.def_file` and `functions.def_line` carry
`def_location`: the function's `DW_AT_decl_file` and `DW_AT_decl_line`, followed through its abstract origin or
specification. The kind of a user location is not stored: it follows from the frame's own file (see above).