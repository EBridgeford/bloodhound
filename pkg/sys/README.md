# bh_sys

The syscall layer for bloodhound, in pure Blood. There is no C in this package: libc is bound with std-style
`extern` declarations (`raw.blood`), and everything above it is Blood. Nothing here needs LLVM, libbpf, libelf or
sqlite at runtime. `package.blood` declares only the libc symbols that `raw.blood` binds (`scripts/test.d/sys.sh`
checks that the two lists match).

## Layers

- **`Raw`** (`raw.blood`): one `shareable extern service` of libc calls (`c_read`, `c_mmap`, `c_wait4`, `c_signalfd`, ...).
  A failing call returns `std.os.Errno`. `Child`: the calls the forked child may make (`read`, `close`, `execve`,
  `_exit`, `sigprocmask`), with no `fails`.
- **`Sys`** (`sys.blood`): a shareable service of ops. Each op returns `>= 0` on success and `-errno` on failure.
  `Sys.Live` is the layer over `Raw` and `Child`. Roots and tests `provide { Sys.Live, Raw, Child, ... }`.
- **Typed helpers** (`spawn.blood`, `signals.blood`, `ring.blood`): `ok` turns a `Sys` result into `SysError`.

## API

Ops (`Sys.*`, all `-errno` on failure):

| Group | Ops |
|---|---|
| perf and bpf | `perf_event_open(attr, pid, cpu, group_fd, flags)`, `bpf(cmd, attr)`, `ioctl(fd, req, arg)` |
| fds | `close`, `read`, `write`, `pipe2(fds, flags)`, `poll(fds, timeout_ms, revents)` (at most 64 fds per call), `release(gate)` |
| memory | `mmap(fd, len, prot, flags, off)`, `map_anon(len)`, `munmap(addr, len)`, `peek(addr, out)`, `poke(addr, src)` |
| rings | `perf_ring_drain(base, out: Bytes)`, `bpf_ring_drain(cons, prod, data_size, out: Bytes)` |
| processes | `fork_held(rfd, wfd, path, argv, envp)`, `wait(pid, options, out)`, `kill(pid, sig)`, `getpid`, `gettid`, `tgkill(tgid, tid, sig)` |
| signals | `sigprocmask(how, set, old)`, `signalfd(mask, flags)`, `ignored(sig)` (SIG_IGN on entry) |
| time and system | `clock_ns(clockid)`, `page_size`, `ncpus`, `env_get(name, out)`, `is_exec_file(path)`, `realpath(path, out)` |

Typed API:

- `SysError { call: SysCall, errno: i64 }`, `ok(call, r) -> u64`, `SysError.is_permission`, constants `EPERM` ... `EOPNOTSUPP`.
- `ChildExit { pid, exit_code, signalled, utime_ns, stime_ns, maxrss_kb, minflt, majflt, nvcsw, nivcsw, blockio }`
  and `wait_child(pid, nohang) -> Option<ChildExit>` (wait4, EINTR retried).
- `spawn_held(exec_path, argv, env) -> HeldChild`, `HeldChild.release` (returns the pid), `HeldChild.abandon`,
  `spawn_inherit(argv)` (resolves argv[0] on PATH and passes this process's environment), `inherited_env()`.
- `resolve_exe(name) -> str` (fails `ExecNotFound`), `path_var()`, `realpath(p)`, `mono_ns()` (CLOCK_MONOTONIC).
- `SignalForwarder.open()`, `SignalForwarder.fd(f) -> i32`, `SignalForwarder.close(move f)`,
  `forward_pending(fd, pid) -> Option<i32>`, `watched_bits()`.
- `remove_file(path) -> bool` (unlink) and `remove_dir(path) -> bool` (rmdir), for the raw capture.
- `perf_drain` and `bpf_drain` are the Blood drains (behind `Sys.perf_ring_drain` and `Sys.bpf_ring_drain`).

## Ring drains

A ring is read with libc `memcpy`, one call per contiguous run of bytes, never byte by byte. The perf drain copies
the new bytes (split once where the data area wraps), walks the record headers in the copy to keep whole records only,
and then publishes `data_tail` with release ordering after an acquire on `data_head`. The BPF drain reads each
`[u32 len]` header with one 4-byte copy, copies the body, pads to 8, and stores the consumer position after each record.
Both are written with `Bytes` (not `[u8]`), so the caller's buffer keeps its length.

Design choice against the brief: the brief suggested 8-byte `Ptr<u64>.read`. This package does not dereference pointers,
so it needs no `std.Unsafe`; the copies are libc `memcpy` calls, and the header and tail words are 8-byte copies. The
`Ptr<u64>.read` path was not built, so there is no measurement comparing it with memcpy.

Measured with `pkg/perf/bench.blood` (`scripts/test.d/perf.sh`) and an equivalent C harness (the old
`bh_sys.c` byte-loop drain, built with clang 21 `-O2` from the base commit), on the same host, same workload: 72-byte
records, a 4 MiB data area, 512 rounds, 1 GiB in total, 14.9 M records, drain time only:

| drain | time | throughput | records/s |
|---|---|---|---|
| Blood (3 runs) | 50–51 ms | 20.7–21.2 GB/s | 287–294 M |
| C, old byte loop (3 runs) | 106–107 ms | 10.0–10.1 GB/s | 139–140 M |

Blood is about 2.0–2.1× the C drain, inside the brief's "within 2×" target. The BPF drain has no separate
benchmark yet: its proof is `scripts/test.d/bpf.sh` (strace comparisons through the VM).

## Spawn safety

`spawn_held` builds everything the child needs before `fork`: the exec path, argv and envp strings and their pointer
arrays go into one anonymous mapping, and the gate pipe is opened with `O_CLOEXEC`. The child's read buffer and the
unblock set are allocated before `fork` too. Between `fork` and `execve` the child runs only `sigprocmask`, `close`,
`read` (retried, with a cap), `execve` and `_exit`, all through `Child`. It exits 127 if `execve` fails. The parent
closes its copies of the gate's read end and the mapping, and keeps the write end: `HeldChild.release` closes it, and
the child's `read` then returns 0. A held child that is never released is killed by `HeldChild.abandon`.

Tests: 200 held spawns complete while a PoolTasks worker busy-loops (`sys_tests.blood`), and a spawn passes its env
through and keeps argv[0] as typed while the exec path is separate.

## Signal rules

`SignalForwarder.open` blocks SIGHUP, SIGINT, SIGQUIT and SIGTERM in the calling thread (only those not already
SIG_IGN on entry, so a background job's ignored SIGINT stays ignored) and opens a non-blocking, close-on-exec signalfd
on them. The collector polls the signalfd with its perf fds (`bh_cli.gather`). Its `forward_pending(fd, pid)` reads
every record and forwards a signal only if a process sent it: `ssi_code` SI_USER (0), SI_QUEUE (-1) or SI_TKILL (-6)
with `ssi_pid != 0`. A terminal ^C (SI_KERNEL) is not forwarded, since the foreground group already delivered it to
the target. The held child unblocks the four signals before `execve`, because a mask survives exec.

`close` drains whatever is still pending on the signalfd and discards it (the child is gone, so there is nothing to
forward it to), closes the signalfd, and unblocks only the bits this forwarder newly blocked. Without the drain, a signal
that was pending when the mask came off would take its default action.

The main thread waits with `waitid(WNOWAIT)` (`wait_exited`): the child exits but stays a zombie, so its pid cannot be
reused while the collector may still forward to it. The cli joins the collector, then reaps with `wait_child`.

## Limits

- `sigprocmask` is per thread. Open the forwarder before the threads that must see the block exist: a thread created
  later inherits the mask, an earlier one keeps its default dispositions. The cli opens it before the collector.
- A signal that arrives between `close`'s drain and its unblock can still take its default action (a small window).
- `poll` takes at most 64 fds. There is no epoll binding: the collector's fds fit one poll call, and poll costs one
  syscall per wakeup just as epoll_wait would.
- A failed open of the perf session still forwards signals (the collector idles on the signalfd until stop).

## Tests

`blood test -k sys` covers each op (perf_event_open, ioctl, read, close, pipe2, poll, kill/getpid/sysconf, mmap/munmap,
clock, realpath, PATH search, ENOENT spawn), the held spawn (argv, env, 200 spawns under a busy pool worker), the
signalfd forwarder (a tgkill from this thread is read and forwarded to a `sleep`, and the child exits 143) and the mask
restore on close. `scripts/test.d/sys.sh` checks the package has no C and that the bound and declared libc symbols match.
The cli, perf, bpf and unwind shell gates exercise the same code end to end.
