# The eBPF tier

`pkg/bpf` observes a target with kernel-side probes and reads the results back from maps and a ringbuf. It needs
privileges, so the profiler does not use it: it is kept for an admin helper ([profiler-spec.md](profiler-spec.md),
section 4). The probes are assembled in memory with `pkg/bpfasm`: no ELF objects, no LLVM, no C. `pkg/bpf_tool` is the
driver the tests use, and the record layouts are in [pkg/bpf/README.md](../pkg/bpf/README.md).

## What it measures

- **Syscalls** (`sys_enter`/`sys_exit`, raw tracepoints): totals per CPU in the kernel, summed in user space: calls,
  errors, total, min and max latency, bytes for the byte-counting calls, a log2 histogram.
- **Spans** (the default): one ringbuf record for each syscall, with thread, number, start, duration, return value, four
  arguments and optionally a user stack id. The totals are kept too, so counts stay exact when the ring drops; the drops
  are counted.
- **Execs:** the argv of every execve and execveat.
- **Off-CPU** (`sched_switch`): the time each target thread spends off the CPU, by user stack, state and syscall.
- **Block I/O:** each request issued and completed, with its latency and whether a target issued it.
- **Uprobes** on named functions: calls, total and maximum time, a histogram.
- Children are followed.

## Privileges

Loading and attaching needs CAP_BPF and CAP_PERFMON, or root. Without them `bh_bpf_tool` says so in its collectors and
runs the command anyway:

```text
{"exit_code":0,"collectors":[{"name":"ebpf","active":false,"detail":"bpf: EPERM (needs CAP_BPF and CAP_PERFMON)"}],...}
```

On NixOS a wrapper can give a built binary the two capabilities without running it as root
(`security.wrappers.<name>.capabilities = "cap_bpf,cap_perfmon+ep"`). They are not ambient, so a target it spawns runs
without them.

## Trying it

```text
out/bh_bpf_tool [--offcpu] [--aggregate-only] [--stacks] [--probe BIN:SYMBOL]... -- CMD ARGS   # JSON on stdout
```

`scripts/test.d/bpf.sh`, `sched.sh` and `bpftp.sh` run the proofs in the test VM ([vm.md](vm.md)), with `strace` as the
oracle: syscall counts and errors, followed children, off-CPU time and wait states, uprobe counts, spans plus drops
equal to the totals, exec argv, and block requests.

## Overhead

Measured in the VM (2 vCPUs, medians of 5 runs) on `rfx small-writes 200000`, when the probes were written:

| run | 200,000 writes | 10 writes |
|---|---|---|
| plain | 70.5 ms | 12.9 ms |
| `bh_bpf_tool --aggregate-only` | 135.9 ms | 27.1 ms |
| `bh_bpf_tool` | 148.9 ms | 28.6 ms |
| `bh_bpf_tool --stacks` (an earlier build) | 308 ms | |

That is about 14 ms of fixed cost and, with it left out, about 256 ns a syscall for totals and 320 ns with spans. A stack
a syscall adds about 1.1 µs, so it is off by default.

## Stack losses

A user stack walk can fail. `-EFAULT` on an off-CPU switch is expected: a new task's first switch can come before it has
user pages, and a kernel thread has none. `-EEXIST` is a bucket collision in the stack map, and is a loss. A record whose
stack was not stored carries a negative id.

## Limits

- x86-64 only.
- Uprobes fire in the target process only.
- Targets are not removed from the target map when they exit, so a reused pid would be followed.
- `BpfSession.close` closes the attachment fds and unmaps the ring, not the map and program fds.
- Drain the ring while the target runs, or it drops spans (counted; the totals are not affected).
