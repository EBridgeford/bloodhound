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

## Limits

- x86_64 only: the arguments come from the pt_regs layout of that ABI.
- Uprobes fire in the target process only.
- Targets are not removed from the target map when they exit, so a reused pid would be followed.
- `BpfSession.close` closes the attachment fds and unmaps the ring, not the map and program fds.
- The spans need a reader: drain while the target runs, or the ring drops them (counted, not lost from the totals).