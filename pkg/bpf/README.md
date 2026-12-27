# bh_bpf

The eBPF tier's loader and session, in Blood. The probes are assembled in memory with bh_bpfasm
(programs.blood): there are no ELF objects, no relocations, no llc and no C anywhere: the syscalls are
std-style libc bindings in pkg/sys. `bh_bpf_tool` (pkg/bpf_tool) is the test driver; the CLI will call the same API.

## API

```
BpfSession.open(target_pid: i32, options: BpfOptions) -> BpfSession
    needs { bh_sys.Sys, Libc, std.sys.Fs } fails { BpfError }
BpfOptions { syscalls, off_cpu, events, aggregate_only, syscall_stacks, probes: Vec<ProbeSpec> }
BpfOptions.default()      syscalls, off_cpu and events on; aggregate_only and syscall_stacks off
BpfOptions.events_on(o)   events && !aggregate_only: whether the per-event spans are captured
ProbeSpec { binary: str, symbol: str }        binary: the ELF file (absolute path is safest)
BpfSession.collectors(s) -> Vec<bh_model.Collector>    one per program or probe: active, or why not
BpfSession.fds(s) -> Vec<i32>                          the events ring's fd, for the collector's poll (empty without spans)
BpfSession.drain(mut s) -> Vec<SyscallSpan>            the spans in the ring since the last call
    needs { bh_sys.Sys } (a failing read is an empty result)
BpfSession.offcpu_detail(s) -> Vec<OffCpuDetail>      per key: tgid, tid, state, blocking_nr (-1 none), ns, stack (offcpu.blood)
BpfSession.drops(s) -> u64                             spans the ring could not take, summed over CPUs
BpfSession.finish(s, mut agg) -> Vec<ProbeRow>         the final map reads into agg (see below)
BpfSession.close(move s)                               unmaps the ring, closes the attachment fds
probe_privileges() -> bh_model.Collector               a socket-filter load: EPERM -> "needs CAP_BPF and CAP_PERFMON"
SyscallSpan { tid, pid, nr, cpu: u32; start_ns, dur_ns: u64; ret: i64; a0..a3: u64; stack_id: i64 }
BpfError                                               Sys (errno), Verifier (the log), Map, Object, Btf, Probe, Io, Elf
BpfError.is_permission(e)                              EPERM/EACCES: the tier is inactive, the run goes on
```

`open` builds the programs, creates the maps, loads and verifies them (a refusal carries the verifier's
log in `BpfError.Verifier`), tracks `target_pid`, and attaches. The target is held before exec
(`bh_sys.spawn_held`), so the first syscall after the release is counted, and the execve itself too.

## What the programs do

Each program is built by a Blood function that calls bh_bpfasm, with the map fds, the BTF offsets and the
flags as immediates. The verifier checks the result at load.

- **sys_enter / sys_exit** (raw tracepoints): per syscall, the in-flight record is found by tid (a record
  carries its tgid, so a target's syscall needs no targets lookup). The record is updated in place, so the
  hot path does lookups and no hash inserts or deletes; sys_exit marks it done. Totals are per-CPU
  (`stats`): calls, errors, total, min and max ns, bytes for the byte-counting calls, and a log2 histogram.
- **Events** (the default): sys_exit also reserves one ringbuf record of 80 bytes (layout below). A failed
  reserve adds one to the per-CPU `drops` counter. The totals are kept in either mode, so counts stay exact
  when the ring drops.
- **Stacks** (`syscall_stacks`, default off): sys_enter stores a user stack id in the record.
- **task_newtask**: a child of a target is a target at creation (before it runs, so a vfork child too).
- **Lazy lineage** (sys_enter, when the tid's record is missing or belongs to another tgid): a tgid
  not in `targets` reads `current->real_parent->tgid`; if that is a target, the tgid becomes one. A
  tgid whose parent is not a target goes in `negcache` with its task pointer.
- **sched_switch** (off-CPU): at switch-out, the time, the user stack, the raw state (prev_state, with the preempt flag
  above bit 32) and the blocking syscall (the thread's in-flight record, when its state is 1; else -1) go in
  `bh_offcpu_start`. At switch-in the blocked time is added to (tgid, tid, stack, raw state, blocking syscall) in
  `offcpu`. The next task's pid and tgid are read at the BTF offsets. A preempted switch (still runnable) is
  reported as `off_cpu_preempted`, a blocked one as `off_cpu`.
- **Exec argv** (events on; execs.blood): a second raw sys_enter program, for a target's `execve` (59) and `execveat`
  (322). At the call (before the kernel replaces the image) it copies the argv: the pointer from pt_regs (rsi, or rdx for
  execveat), then the first 32 strings, each read with `probe_read_user_str` into a 256-byte slot. A string of 255 bytes or
  more, or more than 32 entries, sets the truncated flag. A read that fails sets the unreadable flag. The record goes to the
  events ring; a failed reserve counts in `bh_drops[1]`.
- **Block I/O** (events on; blockio.blood): raw tracepoints `block_rq_issue` and `block_rq_complete`. Issue stores the
  request's start, device (part->bd_dev), op flags, sector, bytes and the issuing thread in `bh_blk_inflight`, keyed by the
  request pointer. Each completion adds its bytes; the one that reaches the bytes asked writes a 64-byte record and deletes the
  entry. A failed reserve deletes the entry and counts in `bh_drops[2]`.
- **Uprobes**: entry stores the time per thread; return adds the duration to the probe's row in `ustats`
  (per CPU, the cookie is the probe's index).

## Maps

The map table below lists the maps the events and block programs use as well:

| Name | Type | Key | Value | Holds |
|---|---|---|---|---|
| bh_blk_inflight | hash | u64 request pointer | 56 bytes | block requests in flight: start, tid, tgid, dev, cmd_flags, sector, bytes asked, bytes done, status, target flag (blockio.blood) |

`bh_drops` (percpu array, 3 entries): index 0 the span drops (the events ring's reserve failures for syscalls), 1 the exec records' drops (`exec_drops`), 2 the block records' drops (`block_drops`). The span count and drops still add up to the in-kernel count, since indices 1 and 2 are not spans.


| Name | Type | Key | Value | Holds |
|---|---|---|---|---|
| bh_targets | hash | u64 tgid | u64 | 1 for a traced process |
| bh_inflight | hash | u64 tid | 72 bytes | the syscall in flight (layout below) |
| bh_stats | percpu array | u32 nr | 560 bytes | totals per syscall: calls, errors, total, min, max, bytes, 64 buckets |
| bh_negcache | LRU hash | u64 tgid | u64 task | tgids known not to be targets |
| bh_events | ringbuf (1 MiB) | | | span records |
| bh_drops | percpu array | u32 0 | u64 | reserve failures |
| bh_stacks | stack trace | u32 id | 127 frames | user stacks (off-CPU, and syscalls with `syscall_stacks`) |
| bh_stacks2 | stack trace | u32 id | 127 frames | the same walk when bh_stacks refused it with -EEXIST (its id is tagged with `STACK_TAG2`, 2^20) |
| bh_offcpu_start | hash | u64 tid | 48 bytes | switch-out time, stack, raw state, blocking syscall, its first two arguments (events on) |
| bh_offcpu | hash | (tgid, tid, stack, raw state, blocking syscall, arg0, arg1) 56 bytes | u64 ns | blocked time |
| bh_uentry | hash | u64 tid | u64 ns | uprobe entry time |
| bh_ustats | percpu array | u32 probe | 536 bytes | calls, total, max, 64 buckets |

The programs use only the maps their session created (a map that was not created has fd 0 and is not
referenced). A session creates `bh_events` and `bh_drops` only in events mode.

## The exec record (ringbuf, 8224 bytes)

| Offset | Type | Field |
|---|---|---|
| 0 | u32 | tid |
| 4 | u32 | pid (tgid) |
| 8 | u32 | nr (59 execve, 322 execveat) |
| 12 | u32 | cpu |
| 16 | u64 | start_ns (CLOCK_MONOTONIC, at sys_enter) |
| 24 | u32 | argc: the entries read (at most 32) |
| 28 | u32 | flags: bit 0 truncated (more than 32 entries, or a string at the 255-byte limit), bit 1 unreadable |
| 32 | 32 x 256 bytes | argv strings, NUL-terminated in their slot (zeroed first) |

Decoded by `decode_execs` (ExecArgs). The span decoder skips it (its length is not 80).

## The block record (ringbuf, 64 bytes)

| Offset | Type | Field |
|---|---|---|
| 0 | u32 | tid (the issuing thread) |
| 4 | u32 | tgid |
| 8 | u32 | dev (MKDEV: major << 20 \| minor) |
| 12 | u32 | cmd_flags |
| 16 | u64 | sector |
| 24 | u64 | bytes asked (the request's `__data_len` at issue) |
| 32 | u64 | start_ns (the issue time) |
| 40 | u64 | dur_ns (the issue to the completion that finished the request) |
| 48 | i32 | error (blk_status_t; a nonzero status from any completion is kept) |
| 52 | u32 | cpu of the finishing completion |
| 56 | u32 | issuer_target (1 when the issuing tgid was a target at issue) |

Decoded by `decode_blocks` (BlockIo). Partial completions do not write records: the request is one row.

## Off-CPU state and the blocking syscall

The raw state packs the kernel's preempt flag (bit 32) and prev_state (the low 32 bits). `offcpu.blood` names it:

| state | raw | kind in the samples | meaning |
|---|---|---|---|
| `preempted` | preempt flag, or prev_state 0 | `off_cpu_preempted` | still runnable (another task ran) |
| `interruptible` | prev_state bit 0 (S) | `off_cpu` | sleeping: nanosleep, futex, a read on an empty pipe |
| `uninterruptible` | prev_state bit 1 (D) | `off_cpu` | waiting for I/O (a killable wait counts here too) |
| `other` | anything else | `off_cpu` | stopped, traced, dead, parked |

`blocking_syscall` is the number the thread was in when it switched out (`bh_inflight`, state 1), named by
`bh_model.syscall_name`; `null` when none (the switch-out was not in a syscall). The sealed tables carry the state and
the syscall (samples: `wait_state`, `blocking_nr`, `blocking_syscall`, `blocking_args`, docs/tables.md); `bh_bpf_tool --offcpu` prints
them per key in `offcpu_detail`, with the two arguments (`arg0`, `arg1`: futex's uaddr and op, an fd). scripts/test.d/sched.sh
checks each wait kind in the VM (nanosleep, a pipe read, a futex, fsync) and sets the blocked time beside
`strace -f -T` of the same command.

## The span record (ringbuf, 80 bytes)

| Offset | Type | Field |
|---|---|---|
| 0 | u32 | tid |
| 4 | u32 | pid (tgid) |
| 8 | u32 | nr (syscall number) |
| 12 | u32 | cpu (where sys_exit ran) |
| 16 | u64 | start_ns (CLOCK_MONOTONIC, at sys_enter) |
| 24 | u64 | dur_ns (sys_exit minus sys_enter) |
| 32 | i64 | ret |
| 40 | u64 | a0 (rdi) |
| 48 | u64 | a1 (rsi) |
| 56 | u64 | a2 (rdx) |
| 64 | u64 | a3 (r10) |
| 72 | i64 | stack_id (0 unless `syscall_stacks`; negative when the walk failed) |

The arguments are read from pt_regs (x86_64) at sys_enter in one 64-byte read. `drain` returns the records
decoded (`decode_into` in spans.blood); the ring submits without a wakeup, so the reader drains on its own
schedule. bh_bpf_tool drains every millisecond while the target runs, and once after it exits.

The in-flight record (bh_inflight, 72 bytes): state u64 at 0 (1 in flight, 0 done), nr at 8, start at 16,
stack id at 24, a0..a3 at 32..56 (events only), tgid at 64.

## Attach mechanics

- Raw tracepoints (`sys_enter`, `sys_exit`, `task_newtask`, `sched_switch`): `BPF_RAW_TRACEPOINT_OPEN`
  by name. No tracefs.
- Uprobes: `perf_event_open` on the uprobe PMU (type from `/sys/bus/event_source/devices/uprobe/type`),
  with config1 = a NUL-terminated path (kept alive across the syscall) and config2 = the file offset (the
  symbol's address mapped through the ELF's PT_LOAD segments). `uprobe` and `uretprobe` share the offset;
  the retprobe bit comes from `format/retprobe`. Each event is linked to its program with
  `BPF_LINK_CREATE` (a perf_event link, whose cookie is the probe's index) and enabled with
  `PERF_EVENT_IOC_ENABLE`. Events are filtered to the target's pid.
- The symbol is matched by its exact name, or by its Rust legacy or v0 mangling.
- The ring is mapped twice: the consumer page read-write at offset 0, and the producer page and data
  read-only at offset 4096. `bh_sys.bpf_ring_drain` copies whole records and advances the consumer.

## BTF

The block programs also read `struct request` (`__sector`, `__data_len`, `cmd_flags`, `part`) and
`struct block_device` (`bd_dev`) through `struct_offsets` (btf.blood, the same walk as task_offsets). A kernel whose BTF lacks
them refuses the block collector only (`ebpf.block_io`): the syscall, exec and off-CPU collectors still run.

## BTF (task_struct)


`/sys/kernel/btf/vmlinux` is parsed in Blood (`btf.blood`): the `task_struct` members `pid`, `tgid` and
`real_parent` and `__state` (prev_state) and their byte offsets; a kernel without `__state` (or `state`) is a BTF refusal. They become immediates in the programs.

## Limits

- Block requests are device-wide: a request another task issued is recorded with `issuer_target` 0, and its `tid` names that
  task (a kernel thread for writeback). The probes do not filter them by target.
- A request issued before the run has no issue entry, so its completion makes no record. Insert and queue time are not captured.
- The exec probe reads at most 32 arguments of 255 bytes each (the sizes W3's execs fit; see execs.blood); execveat's argv is its third argument (rdx), as the x86_64 ABI gives it.

- The programs are for x86_64: the syscall arguments come from pt_regs offsets for that ABI.
- Uprobes fire in the target process only (perf events are filtered to its pid); the syscall and
  off-CPU programs follow children.
- Targets are never removed from `targets`, so a pid reused after its process exits is followed. The
  in-flight record is not deleted at exit, so a reused tid is matched by its tgid (a tgid reuse is not).
- `fds()` is the ring's fd: the collector polls it (the kernel wakes a poller when a record lands in an empty ring)
  and drains with `drain_raw`. The caller drains; nothing is pushed.
- `finish` reads the totals; the spans must be drained while the target runs, or the ring drops them
  (counted in `drops`).
- `close` closes the attachment fds and unmaps the ring; map and program fds stay open until the process exits.
- The probe programs are only checked at load (the verifier runs in the VM: scripts/test.d/bpf.sh).
- Tests run in the KVM VM (docs/vm.md): scripts/test.d/bpf.sh.