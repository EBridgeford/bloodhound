# bh_bpf

The eBPF tier's loader and session, in Blood (no Blood packages, no C beyond the syscall shim in
pkg/sys). It loads the probe objects that pkg/probe_objects embeds (built by bpfc from pkg/probes),
creates their maps, patches the config map from BTF, attaches the programs, and reads the maps back
into bh_model. `bh_bpf_tool` (pkg/bpf_tool) is the test driver; the CLI will call the same API.

## API

```
BpfSession.open(target_pid: i32, options: BpfOptions) -> BpfSession
    needs { bh_sys.Sys, Libc, std.sys.Fs } fails { BpfError }
BpfOptions { syscalls, off_cpu, events, probes: Vec<ProbeSpec> }   BpfOptions.default()
ProbeSpec { binary: str, symbol: str }       binary: the ELF file (absolute path is safest)
BpfSession.collectors(s) -> Vec<bh_model.Collector>    one per program or probe: active, or why not
BpfSession.fds(s) -> Vec<i32>                          ring fds to poll: none (see limits)
BpfSession.drain(s, mut agg)                           no-op (see limits)
BpfSession.finish(s, mut agg) -> Vec<ProbeRow>         the final map reads (see below)
BpfSession.close(move s)                               closes the attachment fds
probe_privileges() -> bh_model.Collector               a socket-filter load: EPERM -> "needs CAP_BPF and CAP_PERFMON"
BpfError                                               Sys (errno), Verifier (the log), Map, Btf, Probe, Elf, Object, Io
BpfError.is_permission(e)                              EPERM/EACCES: the tier is inactive, the run goes on
```

`open` does everything before the target runs: parses the objects, creates the maps, loads the
programs (`BPF_PROG_LOAD`, license GPL, a 256 KiB verifier log per program, returned in
`BpfError.Verifier` on refusal), writes the config map, inserts `target_pid` into `targets`, and
attaches. The target is held before exec (`bh_sys.spawn_held`), so the first syscall after the
release is counted, and the execve itself too.

`finish` sums each per-CPU map across the possible CPUs (`/sys/devices/system/cpu/possible`), and
writes into `agg`: `add_syscall_totals` (per syscall: calls, errors, total/min/max ns, bytes),
`add_sample(.OffCpu, weight = ns, ips)` for each off-CPU (tgid, tid, stack) entry, and the uprobe rows.

## Maps and rodata

Maps come from bpfc's `map` section of each object (pkg/bpfc/README.md has the layouts). The probes
use: `targets` (tgid to 1), `inflight`, `stats` (percpu, 560 bytes per syscall), `stacks`,
`config`, `offcpu_start`, `offcpu`, `uentry`, `ustats` (percpu), and `negcache` (an LRU hash
of tgids known not to be targets, value = task pointer).

The config map (array, key 0) carries the flags and the BTF offsets the probes read at run time:
`flags` @0 (bit 0: per-event mode, which is not built here), `pid` @8, `tgid` @16 (task_struct),
`real_parent` @24 (task_struct). The offsets come from BTF, below.

The loader does not freeze a `.rodata` map: bpfc's probes keep their constants in code, and the
only values that depend on the running kernel are these config fields.

## Attach mechanics

- Raw tracepoints (`sys_enter`, `sys_exit`, `task_newtask`, `sched_switch`): `BPF_RAW_TRACEPOINT_OPEN`
  by name. No tracefs.
- Uprobes: `perf_event_open` on the uprobe PMU (type from `/sys/bus/event_source/devices/uprobe/type`),
  with config1 = a NUL-terminated path (kept alive across the syscall with `keep`) and config2 = the
  file offset. The offset is the symbol's address mapped through the ELF's PT_LOAD segments.
  `uprobe` and `uretprobe` share the same offset; the retprobe bit comes from
  `/sys/bus/event_source/devices/uprobe/format/retprobe`. Each event is linked to its program with
  `BPF_LINK_CREATE` (a perf_event link), whose cookie is the probe's index in the options, then enabled
  with `PERF_EVENT_IOC_ENABLE`. The cookie tells the shared entry and return programs which function fired.
  The events are filtered to the target's pid (`perf_event_open` with pid), so they fire in the target only.
- The symbol is matched by its exact name, or by its Rust legacy or v0 mangling (`_ZN...` ending
  in `<len>name17h<hash>E`, or `_R...` ending in `<len>name`).

## BTF

`/sys/kernel/btf/vmlinux` is parsed in Blood (`btf.blood`): the header, the type section, and the
string section. It finds the `task_struct` members `pid`, `tgid` and `real_parent` and their byte
offsets (bit offset / 8). The config map gets them, and the probes read the fields with
`bpf_probe_read_kernel`.

## Following the process tree

A child of a target is a target before its first syscall, by two paths:

1. `raw_tracepoint/task_newtask` fires in `copy_process` (current is the parent), so the child is
   inserted at creation. This is the early path, and a child whose parent has already exited is still
   caught here.
2. Lazy lineage in `sys_enter`: a tgid not in `targets` reads `current->real_parent->tgid`
   (`real_parent`, not `parent`, because ptrace changes `parent`). If that tgid is a target, the
   current tgid is inserted and the syscall is counted. A tgid whose parent is not a target goes in
   `negcache` with the task pointer, so later syscalls of that tgid cost one lookup; a reused pid is a
   new task pointer and is checked again.

A vfork child runs and execs before its parent's clone returns, so a check at the parent's clone return
is too late. Both paths run before the child's first syscall, so `strace -f` and the probes count the
same syscalls in children (checked by proof 3 in scripts/test.d/bpf.sh).

## Limits

- No per-event mode: `events` is accepted, and its collector reports "not in this build". So there is
  no ring buffer, no `fds()`, and `drain` does nothing. Everything is read in `finish`.
- `close` closes the attachment fds only. Map and program fds stay open until the process exits.
- Targets are never removed from `targets`: a target's pid, reused after it exits, would be followed.
  The CLI runs one session per target, so this matters only for long runs that spawn many processes.
- Uprobes fire in the target process only: the perf events are filtered to its pid, and children that
  run the same binary are not counted. The syscall and off-CPU probes do follow children.
- The uprobe path must be the binary's path as the kernel sees it (relative paths resolve against the
  process's cwd, which is the same for the loader).
- `bh_bpf_tool` resolves `argv[0]` to its absolute path before the spawn (the held child execs once,
  not once per PATH entry). The target's own `argv[0]` is then the absolute path, which a shell or
  any program that reads `argv[0]` can notice. A `spawn_held` that takes the exec path separately
  would avoid that (see docs/ebpf.md).
- The eBPF tier needs CAP_BPF and CAP_PERFMON (or root) on this kernel; unprivileged, every open fails
  with EPERM and the run continues without the tier.
- Tests run in the KVM VM (docs/vm.md): `scripts/test.d/bpf.sh`.
