# The eBPF tier

bloodhound's eBPF tier observes a target with kernel-side probes and reads the results back from maps.
It is the privileged tier: unprivileged, it reports itself inactive and the run goes on without it. The
loader, the session and the test driver are in pkg/bpf and pkg/bpf_tool; the probes are in pkg/probes,
compiled by bpfc (pkg/bpfc) into the objects in pkg/probes/objects, which pkg/probe_objects embeds.

## What it measures

- **Syscalls** (`sys_enter`/`sys_exit`, raw tracepoints): per syscall, calls, errors, total, min and max
  latency, bytes for the byte-counting calls, and a log2 histogram. The counters are per CPU in the kernel
  and summed in userspace. Children are followed (see pkg/bpf/README.md).
- **Off-CPU** (`sched_switch`): the time each target thread spends off the CPU, by its user stack.
- **Uprobes** on named functions (entry and return): calls, total and max time, and a histogram, for the
  target process.
- Not built: the per-event ring buffer (`events`).

## Privileges

Attaching raw tracepoints and uprobes and loading programs needs CAP_BPF and CAP_PERFMON (or root).
Without them, `bh_bpf_tool` prints:

    {"exit_code":0,"collectors":[{"name":"ebpf","active":false,"detail":"bpf: EPERM (needs CAP_BPF and CAP_PERFMON)"}],...}

and runs the command anyway. `probe_privileges()` is the cheap check the CLI uses to report this.

On NixOS the built bloodhound binary can get the two capabilities through a wrapper, so that users do
not run it as root:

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
out/bh_bpf_tool [--offcpu] [--probe BIN:SYMBOL]... -- CMD ARGS   # JSON on stdout
```

Run as root in the test VM (`scripts/vm-run`, docs/vm.md). `scripts/test.d/bpf.sh` builds the tool and
the fixtures and runs the proofs there:

1. every program loads (the verifier's log is printed on refusal) and attaches;
2. syscall counts for `rfx small-writes 5000`, `rfx enoent 200`, `rfx threads 2 1000` and
   `bfx small-writes 5000` against `strace -f -c` of the same command in the same VM: write and openat
   calls and errors match exactly, and the write bytes equal N;
3. `rfx fork 3`: the children's execve and openat calls match strace (children are followed);
4. the shell case, `sh -c true` with argv[0] resolved: execve matches (1 call, 0 errors);
5. `rfx sleepy 3 50`: off-CPU total at least 150 ms, and the top stack in `sleepy`/`sleepy_wait`;
6. a uprobe on `hot_spin` for `rfx hot 50`: 50 calls;
7. on an unprivileged host: the collectors are inactive with an EPERM detail, and the command runs.

Measured results (the run of this commit, in the VM):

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
| sleepy 3 50: off-CPU | 155 ms | at least 150 ms |
| sleepy 3 50: top stack | frame in `sleepy` (0x1b9e8, the sleepy_wait call site) | n/a |
| hot 50: hot_spin calls | 50 | 50 |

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

Measured in the VM with `scripts/overhead-bench` (5 runs each; the medians):

- **Per syscall in a target**: `rfx small-writes 200000`, plain 71.9 ms (range 70.0 to 73.1), under
  `bh_bpf_tool` 177.1 ms (174.7 to 178.2). That is about **525 ns per syscall**. The session's fixed cost
  (open and attach) is inside that figure; it was not measured on its own.
- **Miss path** (an untracked process while a tracked one sleeps; this is the cost on the rest of the
  system): `rfx small-writes 200000` 69 ms plain, 101 ms with the tool attached, about **160 ns per
  syscall**. Without the `negcache` lookup (the miss path then reads `real_parent` on every syscall of
  an untracked tgid), the same run was 72 ms and 108 ms, about 180 ns. The negative cache saves about
  20 ns per syscall and is kept.

Where the time goes: the hot path does one hash insert and one delete per syscall (the in-flight
record, keyed by tid) and two lookups, plus the stats update. The statistics are per-CPU arrays, as the
design asks, but the in-flight record is a hash. Moving it to a per-CPU array indexed by the CPU is the
next thing to try if the 525 ns matters. Measurements are on a 2-vCPU KVM guest, so the absolute values
will differ on other hardware.

## Limits

- No per-event ring buffer yet (`events`); the session reports that collector as not built.
- Uprobes fire in the target process only (perf events filtered to its pid).
- Targets are not removed from the target map when they exit, so a reused pid would be followed.
- `BpfSession.close` closes the attachment fds, not the map and program fds.
