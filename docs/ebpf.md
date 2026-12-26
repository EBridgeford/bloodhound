# The eBPF tier

bloodhound's eBPF tier observes a target with kernel-side probes and reads the results back from maps and
a ringbuf. It is the privileged tier: unprivileged, it reports itself inactive and the run goes on without
it. The loader and session are in pkg/bpf (the probes are assembled there with pkg/bpfasm, with no ELF
objects, no LLVM and no C); the test driver is pkg/bpf_tool. The layouts are in pkg/bpf/README.md.

## What it measures

- **Syscalls** (`sys_enter`/`sys_exit`, raw tracepoints). Totals per CPU in the kernel, summed in userspace:
  calls, errors, total, min and max latency, bytes for the byte-counting calls, and a log2 histogram.
- **Spans** (events mode, the default): one ringbuf record per syscall, with tid, tgid, number, CPU, start,
  duration, return value, the first four arguments and an optional user stack id. The totals are kept as
  well, so counts stay exact when the ring drops; the drops are counted per CPU.
- **Off-CPU** (`sched_switch`): the time each target thread spends off the CPU, by its user stack.
- **Uprobes** on named functions (entry and return): calls, total and max time, and a histogram.
- Children are followed (see pkg/bpf/README.md).

## Privileges

Attaching raw tracepoints and uprobes and loading programs needs CAP_BPF and CAP_PERFMON (or root).
Without them, `bh_bpf_tool` prints:

    {"exit_code":0,"collectors":[{"name":"ebpf","active":false,"detail":"bpf: EPERM (needs CAP_BPF and CAP_PERFMON)"}],...}

and runs the command anyway. `probe_privileges()` is the cheap check the CLI uses to report this.

On NixOS the built bloodhound binary can get the two capabilities through a wrapper, so that users do not
run it as root:

```nix
security.wrappers.bloodhound = {
  source = "${bloodhound}/bin/bloodhound";   # the built binary, e.g. from this flake's package
  owner = "root";
  group = "root";
  capabilities = "cap_bpf,cap_perfmon+ep";
};
```

The wrapper gives the capabilities to the bloodhound process only. A target that bloodhound spawns
executes without them (they are not ambient), so the target itself runs unprivileged. Check with
`getcap /run/wrappers/bin/bloodhound`.

## Using it from bloodhound

`bloodhound run` turns the tier on by default when the kernel allows it. The collector opens the eBPF session on the
held child before the target runs, so the target's first syscall is counted, and it reads the ring while the target
runs. Flags:

- `--no-ebpf`: the tier is off; the collectors list says `disabled by --no-ebpf`.
- `--aggregate-only`: totals only, no spans (the lowest overhead).
- `--syscall-stacks`: a user stack per syscall span (about 1.1 µs per call, so off by default).
- `--probe FUNCTION` (repeatable; `BINARY:FUNCTION` for another module): a uprobe/uretprobe pair. The totals
  (calls, total and max time) go to the manifest's `probes`, and each probed call is a span (kind `function`).

What the run writes from the tier, per run:

| table or field | from | notes |
|---|---|---|
| `spans` rows with `kind = syscall` | the spool (`bpf-<n>.bin`, raw ring records) | nested per thread (`parent_span_id`, `depth`), with args, `ret` and `stack_id` when `--syscall-stacks` |
| `syscall_totals` | the in-kernel per-CPU counters | exact whatever the ring dropped; `hist` is 64 log2 buckets as comma-separated counts |
| `samples` with `event = off_cpu_bpf` | the `sched_switch` off-CPU map | **supersedes** the perf tier's approximation (`off_cpu`): when eBPF is active the summary and the samples table read eBPF's off-CPU only |
| `manifest.json` `bpf` | the session | `active`, `spans`, `drops` (ring reserve failures), `spool`, `offcpu` (`ebpf` or `perf`) |
| `manifest.json` `probes` | the uprobe maps | calls, total and max ns per probe |

The summary's syscall rows, findings (`syscall.excessive`, `syscall.small_io`, `syscall.errors`, `syscall.slow`)
and top syscalls come from the in-kernel totals, so they are exact even when spans are dropped.

## Measured

In the test VM (KVM, 2 vCPUs, medians of 5 runs; `scripts/test.d/e2e/job.sh` prints them). The target phase is the
time from the release to the exit, reported by `BLOODHOUND_TIMING`; the wall time is the whole `bloodhound run`,
which includes setup, symbolization and seal.

| run | plain | events (default) | aggregate-only |
|---|---|---|---|
| `rfx small-writes 200000`, target phase | 113 ms | 207 ms | 180 ms |
| the same, wall time | 113 ms | 443 ms | 246 ms |
| `rfx small-writes 10`, wall time | 8 ms | 127 ms | 129 ms |

Per syscall, end to end (target phase minus plain, over 200 000 calls): **about 470 ns** with spans and
**about 335 ns** aggregate-only. The target phase also pays for the perf tier's sampling (999 Hz), which runs in
these numbers. The fixed cost of a `bloodhound run` (the wall time at 10 writes, above the plain 8 ms) is about
110 ms of setup, symbolization and seal, and it does not grow with the calls. The seal of 200 000 spans is most of
the events wall time over aggregate-only (about 200 ms).

`--unwind cfi` on `rfx hot 500` (about 4.6 s, 5 runs each): target phase 4602 ms with fp, 4635 ms with cfi (+0.7%).
The perf spool grows from 0.71 MB to 79 MB: 4771 samples carry a 16 KB stack snapshot each (about 16.6 KB per
sample), so the snapshot is the cost, not the registers. `--stack-bytes` sets it.

Spans and drops add up to the totals: for every run, spans + drops = the totals' calls (checked in
`scripts/test.d/e2e/check.py`). The spans are spooled raw during the run and decoded at seal, so the collector never decodes.

## Host use

The eBPF tier needs CAP_BPF and CAP_PERFMON (or root). Without them `bloodhound run` still runs the perf tier and
reports the eBPF collector as inactive with the reason; `doctor` says the same. `bloodhound doctor` without the capabilities (unprivileged, on the host):

    {"kernel":"7.4.0","perf_event_paranoid":"2","perf_sampling_on_child":true,"perf_detail":"ok","ebpf_active":false,"ebpf_detail":"bpf: EPERM (needs CAP_BPF and CAP_PERFMON)"}

With the capabilities (the same process privileges the wrapper gives, measured as root in the test VM):

    {"kernel":"6.18.68","perf_event_paranoid":"2","perf_sampling_on_child":true,"perf_detail":"ok","ebpf_active":true,"ebpf_detail":""}

On NixOS, give the built binary the two capabilities through a wrapper, so users do not run bloodhound as root:

```nix
security.wrappers.bloodhound = {
  source = "${bloodhound}/bin/bloodhound";   # the built binary (this flake's package, or the path of a build)
  owner = "root";
  group = "root";
  permissions = "u+rx,g+x,o+x";
  capabilities = "cap_bpf,cap_perfmon+ep";
};
```

Then `getcap /run/wrappers/bin/bloodhound` shows `cap_bpf,cap_perfmon=ep`. The capabilities belong to the bloodhound
process only: a target bloodhound spawns does not get them (they are not ambient), so the target runs unprivileged.
`doctor` then reports `ebpf_active: true`. (The snippet is not applied to any machine here; it is the wrapper
form the design calls for.)

## Trying it

```sh
out/bh_bpf_tool [--offcpu] [--aggregate-only] [--stacks] [--probe BIN:SYMBOL]... -- CMD ARGS   # JSON on stdout
```

`--aggregate-only` turns the spans off (totals only). `--stacks` captures a user stack per syscall span.
The JSON has `syscalls` (totals), `spans` (count, drops, and count and duration per syscall), `offcpu`,
`probes` and `collectors`.

Run as root in the test VM (`scripts/vm-run`, docs/vm.md). `scripts/test.d/bpf.sh` builds the tool and the
fixtures and runs the proofs there:

1. every program loads (the verifier's log is printed on refusal) and attaches;
2. syscall counts for `rfx small-writes 5000`, `rfx enoent 200`, `rfx threads 2 1000` and
   `bfx small-writes 5000` against `strace -f -c` of the same command in the same VM: write and openat
   calls and errors match exactly, and the write bytes equal N;
3. `rfx fork 3`: the children's execve and openat calls match strace (children are followed);
4. the shell case, `sh -c true` with argv[0] resolved: execve matches (1 call, 0 errors);
5. `rfx sleepy 3 50`: off-CPU total at least 150 ms, and the top stack in `sleepy`/`sleepy_wait`;
6. a uprobe on `hot_spin` for `rfx hot 50`: 50 calls;
6b. events mode, `rfx small-writes 5000`: spans plus drops equal the calls; per syscall the span count equals
   the total (when nothing dropped); the span durations sum to the in-kernel total within 1%;
6c. `--aggregate-only`: the totals are still exact and there are no spans;
7. on an unprivileged host: the collectors are inactive with an EPERM detail, and the command runs.

Results of this commit, in the VM (`nix develop -c bash scripts/test.d/bpf.sh`, ALL PASS):

| proof | ours | strace -f -c |
|---|---|---|
| small-writes 5000: write | 5000 (0 errors) | 5000 (0) |
| small-writes 5000: openat | 20 (16 errors) | 20 (16) |
| enoent 200: openat | 219 (216) | 219 (216) |
| threads 2 1000: write | 2000 | 2000 |
| threads 2 1000: openat | 21 (16) | 21 (16) |
| bfx small-writes 5000: write | 5000 | 5000 |
| bfx small-writes 5000: openat | 17 (15) | 17 (15) |
| write bytes (5000 writes) | 5000 | 5000 |
| fork 3: execve | 16 (12 errors) | 16 (12) |
| fork 3: openat | 127 (112) | 127 (112) |
| sh -c true: execve | 1 (0) | 1 (0) |
| sleepy 3 50: off-CPU | 153 ms | at least 150 ms |
| sleepy 3 50: top stack | frame in `sleepy` (the sleepy_wait call site) | n/a |
| hot 50: hot_spin calls | 50 | 50 |
| small-writes 5000: spans + drops = calls | 5090 + 0 | 5090 |
| small-writes 5000: spans per syscall = calls | all equal | |
| small-writes 5000: span durations vs total_ns | equal (within 1%) | |
| aggregate-only: write calls, spans | 5000, 0 spans | 5000 |

The counts are taken from the moment the held target is released, so they include the target's execve
and the exec's startup calls, which strace also counts. No constant offset is needed.

Two notes on the table:

- `sleepy_wait` ends in a tail call to `std::thread::sleep`, so it has no frame of its own. The top
  stack's leaf user frame is its caller `sleepy`, at the `sleepy_wait` call site (src/main.rs:147).
  The check accepts a frame in either symbol.
- The shell case takes argv[0] as its absolute path. bash behaves differently when it is started as
  `sh` (its POSIX path reads more files), so `sh -c true` with the name left as `sh` shows about 58
  newfstatat calls where the absolute path shows 20. The strace in the table runs the same absolute
  path, so the comparison is like for like. Passing the exec path separately from argv[0] would keep
  the target's argv[0]; that needs `bh_sys.spawn_held` to take the path (a request, not done here).

## Overhead

Measured in the VM with a plain loop (5 runs each, medians of wall time) on `rfx small-writes 200000`,
which makes 200 000 write calls. The session's fixed cost is measured with `rfx small-writes 10`:

| run | 200 000 writes | 10 writes |
|---|---|---|
| plain | 70.5 ms | 12.9 ms |
| `bh_bpf_tool --aggregate-only` | 135.9 ms | 27.1 ms |
| `bh_bpf_tool` (events, default) | 148.9 ms | 28.6 ms |
| `bh_bpf_tool --stacks` (events, stacks), from the previous run | 308 ms | |

- The fixed cost (open, attach, finish, the BTF read) is about 14 ms.
- Per syscall, with the fixed cost included: **327 ns** aggregate-only and **392 ns** with events (from the
  raw medians: (135.9 - 70.5) / 200k and (148.9 - 70.5) / 200k). Without the fixed cost: about 256 ns and
  320 ns.
- The previous build measured 525 ns per syscall (71.9 ms plain, 177.1 ms under the tool, with the fixed
  cost inside). This build has the in-flight records in a hash updated in place (lookups, no insert or
  delete on the hot path), one lookup fewer per syscall on exit (no targets lookup), and the per-syscall
  stack capture off by default. The first run of this build measured 339 ns aggregate-only and 395 ns with
  events; the enter path change after it moved the numbers within noise.
- `--stacks` is expensive: a stack walk per syscall adds about 1.1 µs, so it is off by default.
- Measured on a 2-vCPU KVM guest, so the absolute values will differ on other hardware.
- Not re-measured: the miss path (an untracked process while a tracked one sleeps). The enter path now
  looks up the thread's in-flight record before the targets map, so an untracked syscall costs one more
  hash lookup than before.

Where the time goes now: each target syscall does three hash lookups (in-flight at enter and exit, targets
at enter only when the record is missing), one per-CPU array lookup for the totals, two `ktime_get_ns` calls
and three or four other helper calls. The in-flight record is the remaining hash. A per-CPU array for it
would need the thread to stay on its CPU between enter and exit, which it does not; a task-local store
would avoid the hash, if the kernel's helpers for it are available to raw tracepoints on the kernels we
target.

## Unwinding: `--unwind cfi`

`--unwind fp` (the default) takes the frame-pointer chain from the kernel's callchain. `--unwind cfi` makes the perf
session also copy each on-CPU sample's user registers and a snapshot of the user stack (`PERF_SAMPLE_REGS_USER`
and `PERF_SAMPLE_STACK_USER`, `--stack-bytes`, 16 KB by default). The replay thread unwinds each sample with
`bh_unwind` from the `.eh_frame` of every module the process maps (MMAP2), one unwinder per pid, as the spool is
decoded. This is not done at seal, so the spool holds the raw snapshots and the target pays only for the kernel's copy.

The manifest's `unwind` block says how the frames were found: `mode`, `samples`, `unwound` (samples with a CFI
unwind), `no_regs` (samples without registers, kept on their callchain), `stack_truncated`, `frames_cfi`,
`frames_fp` (frames from bh_unwind's frame-pointer fallback), `modules` and `tables_failed`. These are per sample:
the stack trie interns the resulting stacks as before, so a stack carries no per-frame source.

Checked in the VM: `rfx hot 50` with cfi unwinds every sample by CFI (no fallback frames). `rfx-nofp`, the same crate
built with `-C force-frame-pointers=no`, unwinds every sample with CFI and its deepest stacks reach `main`
(`scripts/test.d/e2e/check.py`). The frame-pointer walk on that build also reaches `main` for some samples (printed as
INFO), so the walk is not useless there; CFI is what makes the deep stacks complete.

## Stack losses (`ebpf.stacks`)

The eBPF tier reads the user stack of each off-CPU switch and of each traced syscall. A walk can fail, and each failure has a
reason:

- **-EFAULT on an off-CPU switch** is expected, and it was seen on every eBPF run in the VM. A task's first switch can come before
  it has user pages (it was just created), and a kernel thread has none. The kernel cannot copy the stack, so the time is
  counted without one. These walks are counted in the collector note (`EFAULT`) and are not losses.
- **-EEXIST** is a bucket collision: another stack held the map's bucket. It is a loss.
- **Other errors** on a walk, and reads of a stack id that fail, are losses.

`ebpf.stacks` is **active** while the losses are at most `STACK_LOSS_PCT` (5%) of all walks, and its note has the counts.
It is **inactive** above that share, and then the run's `drops` (see `data.dropped` in `docs/findings.md`) counts the
losses. The expected EFAULT walks are never in `drops`. The syscall totals are not affected by stack losses; only the
stacks of the spans and samples that lost them are.

## Limits

- x86_64 only: the arguments come from the pt_regs layout of that ABI.
- Uprobes fire in the target process only. Each probed call is a span (kind `function`, named after the probe, nested
  like syscalls) when eBPF spans are on, and the probe's totals (calls, total and max time, the histogram) go to the
  manifest's `probes`. With `--aggregate-only` there are totals only.
- `--unwind cfi` unwinds the on-CPU samples only; off-CPU and fault stacks stay on the frame-pointer chain. The
  replay unwinds with bh_unwind's tables, so a module without `.eh_frame` falls back to frame pointers (counted in
  `tables_failed` and `frames_fp`).
- The eBPF off-CPU samples carry ts = 0 (the in-kernel map keeps totals per stack, not times), so the samples table's
  time column is not meaningful for `off_cpu_bpf`.
- Targets are not removed from the target map when they exit, so a reused pid would be followed.
- `BpfSession.close` closes the attachment fds and unmaps the ring, not the map and program fds.
- The spans need a reader: drain while the target runs, or the ring drops them (counted, not lost from the totals).