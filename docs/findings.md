# Findings

What each finding code means for an agent, and what to change. Codes are stable; thresholds are in
`pkg/analyze/thresholds.blood`, and the trigger table is in `pkg/analyze/README.md`. Each finding
names a `subject` (a syscall, a function, a thread) and a `metric`; `value` and `threshold` are in
the metric's unit. Rust fixes assume the target is a Rust program; Blood fixes assume a Blood one.

`syscall.*` codes come from the eBPF tier, so on the perf tier they never fire; `data.collector_missing` says why a
collector did not run. `findings.json` beside `summary.json` holds every finding (the summary keeps the first five).
In the optimization loop a finding is a lead, not a verdict: confirm it with `bloodhound bench` and `bloodhound diff`
(`skill/bloodhound/SKILL.md`, sections 4 and 6).

## Drill-down

summary.json shows the top rows only. Each row carries the ids that open the rest of the run:

- `hot_functions[].function_id`, `by_physical[].function_id` and `off_cpu[].function_id`: the row of the run's
  `functions` table (the same ids `bloodhound top` uses).
- `top_syscalls[].nr`, and `findings[].nr` on `syscall.*`: the syscall number.
- `findings[].function_id` on `cpu.*`: the function the finding is about.
- `findings[].next`: the command to run next. CPU findings: `bloodhound explain DIR STACK_ID` when `stack_id` is set (the finding's hottest stack), else `bloodhound top DIR --kind function --by self`;
  syscall findings: `bloodhound hist DIR NAME` (the syscall's histogram); data quality: `bloodhound report DIR`.
- `findings` holds the first 5 findings, most severe first, without the `data.collector_missing` notes (those are in
  `run.inactive`); `findings_total` counts all of them.
- `findings.json` beside `summary.json` holds every finding, notes included, with the same ids and `next` (the e2e
  checks read it).
- `metrics.json` beside `summary.json` holds the flat metric table (the names in `pkg/analyze/README.md`).
- `dir` is the run directory the summary describes; `next` lists the query commands for it.

Stack ids (for `bloodhound explain`) are in the summary: `hot_functions[].stack_id` is the trie node of the function's hottest
on-CPU stack, and `findings[].stack_id` is the hottest stack a finding is about (a `cpu.*` finding's function as the leaf, the
hottest syscall or off-CPU stack for `syscall.*` and `offcpu.blocking`). 0 means the row is about no stack. The ids are the
nodes of the run's `stacks` table, the same ones `bloodhound explain RUN STACK_ID` takes.

## Syscalls

### `syscall.excessive`
Many syscalls for the wall time: the program pays a kernel crossing for each item. Find the loop
issuing them (the `syscall` samples point at the call site).
- Rust: batch the work (`BufWriter`/`BufReader` for I/O, `readv`/`writev` for scatter/gather, one
  `stat` per directory listing instead of per entry). Keep fds open rather than reopening.
- Blood: accumulate into one `std.bytes.Bytes` and write once; open files once and pass the handle.

### `syscall.small_io`
Read/write calls with a small average size: each one moves a few bytes, so the cost is the crossing,
not the copy. The title names the hottest site that issues them.
- Rust: wrap the writer in `BufWriter::with_capacity(64 * 1024, file)` and the reader in
  `BufReader`; for line-by-line output, write to a `Vec<u8>` and flush at a size threshold.
- Blood: collect bytes in `std.bytes.Bytes` and flush at a size threshold (a batch of 64 KiB is a
  reasonable start); check that the flush happens on every exit path.

### `syscall.errors`
Many calls fail. The count does not say why: find the errno with `strace -f -e trace=<name>`.
ENOENT storms from `openat`, `statx` or `access` usually mean existence checks before each open.
- Rust: open and handle `NotFound` rather than calling `Path::exists` first; cache negative results.
- Blood: match the open's failure (`fails { std.sys.IoError }`) instead of probing with `exists`
  before it.

### `syscall.slow`
One syscall holds at least a tenth of wall time. The total is summed over threads, so it can exceed
the wall time when threads overlap; the max per call tells whether it is many short calls or a few
long ones.
- `futex`/`poll`/`epoll_wait`: waiting on another thread. Look at the lock or queue (see
  `offcpu.blocking`).
- `read`/`recvfrom` on sockets: remote latency. Pipeline requests instead of waiting for each.
- `fsync`/`fdatasync`: disk latency; see `syscall.unexpected`.
- Rust: find the caller in the `syscall` samples. Blood: the same, through the `stacks` trie (`bloodhound top` reads the same counts).

### `syscall.unexpected`
Syscalls that a steady program should not issue in volume:
- `fsync`/`fdatasync` (at least 100 calls): each waits for the disk. Group commits: sync once per
  batch, not once per record.
- `sched_yield` (at least 1000): a spin-wait burns CPU. Block instead.
  Rust: `Mutex`/`Condvar`, `park`/`unpark`. Blood: a condition variable or a futex wait service.
- `mmap`/`munmap` churn (at least 1000 of each): large allocations are mapped and unmapped on every
  use. Reuse buffers. Rust: keep a pool, or `mallopt`/`M_MMAP_THRESHOLD` through `libc` for glibc.
  Blood: reuse the buffer, or allocate it once in an arena.

## CPU

### `cpu.hot_function`
A function is the leaf of at least 5% of on-CPU samples. The title names the function's **user-code** `file:line`:
the frame's own line if that is user code, else the innermost user frame of its inline chain, else the nearest
user-code caller in a sample's stack (rustc, core, std, alloc, the cargo registry and Blood's std are not user
code). The database keeps it as `findings.user_file` and `user_line`. If the function is inlined into another,
`inlined_into` (`functions` table) names the outer one; the physical function's self share is in `by_physical`
of the summary.
- Check whether the function does work that could be cached, skipped or moved out of a loop.
- Rust: look for allocations and bounds checks in the loop; `#[inline]` only after measuring.
- Blood: check for per-call `Vec` and `Map` allocation; keep the hot loop on `[T]` views.

### `cpu.hot_path`
Most on-CPU time is under a function that is not hot itself (self is at most a fifth of total, total
between 50% and 95%). The time is in what it calls. Look at its callees in the stack view: the
function is a place to split work, not the place to optimize.

### `cpu.low_ipc`
Instructions per cycle under 0.5: the core is stalled, usually on memory. Check
`cpu.cache_misses` first.
- Rust: structure of arrays for hot data; reduce pointer chasing (`Vec` of values, not `Box` of
  nodes).
- Blood: `Vec<T>` of plain values for hot data; avoid `Box` in the hot path.

### `cpu.cache_misses`
At least 5% of cache references miss. Smaller hot structs, sequential access, and fewer random
lookups into large maps help. Rust: sort or index before the loop, `#[repr(C)]` when the layout
matters. Blood: `std.Map` lookups in a loop are random access; batch or index them.

### `cpu.branch_misses`
At least 2% of branches miss. Data-dependent branches in the hot loop are the usual cause. Sort or
partition the input, or make the choice branchless (`select`-style arithmetic). Check the function at
the `cpu.hot_function` site first.

## Off-CPU and memory

### `offcpu.blocking`
Threads spend at least a fifth of wall time off-CPU. The title gives the share; the detail lists the
top blocking stacks (their leaf and the time they block).
- Lock waits: shrink the critical section, shard the lock, or use a read-mostly structure.
- I/O waits: pipeline, batch, or read ahead.
- Sleeps or timed waits: remove polling loops; block on the event instead.

### `mem.page_faults`
Minor faults at least 1000 and 10000 per second, or any major fault (`subject` `majflt`, medium).
- Minor: the program maps fresh memory constantly. Reuse buffers, or pre-fault large ones once
  (Rust: `MAP_POPULATE` through `libc`; Blood: allocate once and reuse).
- Major: memory is paged out to disk. Reduce the working set or add RAM; a major fault is never
  cheap.

### `mem.rss`
Peak resident set at least 1 GiB. Find the container that grows with the input: `with_capacity`,
streaming instead of collecting, and dropping intermediate buffers. In Blood, use an arena with a
budget.

## Scheduling

### `sched.involuntary`
Threads are preempted at least 500 times per second, with at least 100 in total: more runnable
threads than cores. Use fewer threads, or give each less work; check `threads.imbalance` too.

### `sched.voluntary`
Threads block at least 5000 times per second, with at least 500 in total. Usually locks or I/O. Read
`offcpu.blocking` for where they block.

## Threads

### `threads.imbalance`
The busiest thread did at least twice the mean on-CPU work of the threads that ran. One thread is a
bottleneck: split the work into chunks sized for the number of cores, or pipeline it. The subject is
the thread (`tid` and comm).

## Measurement

### `measure.noise_floor`
Written by `bench --abba` for every session (`summary.json`, `findings`). The session's A/A block (the same command on both
sides, interleaved, `--aa-rounds`) gives the noise floor of the gate metric: `mde_pct` is the larger distance of the A/A
time ratio's interval bounds from 1, in percent. An A/B delta smaller than it is `BelowNoiseFloor`: it is not a
difference this host can show. `rounds` is the A/A block's rounds. When the A/A block itself says faster or slower the
session is `UnstableEnvironment`: the host is not quiet enough, and nothing in that session is judged. Finding fields:
`metric`, `mde_pct`, `rounds`. Read the floor before the verdict: a `faster` of 3% on a 26% floor is not a result.

## Data quality

### `data.lost`
Records were dropped (`subject` `lost`), or samples had no user stack (`subject` `empty_stacks`).
Every count may under-report, so treat the function numbers as lower bounds. Rerun with a larger ring
or a lower sample rate, or build the target with frame pointers or debug info.

### `data.dropped`
The run kept fewer records than the target produced. Three sources add up to `drops` (the headline and the metric):
perf's ring (`lost`), the eBPF ring (`bpf.drops`), and stacks the eBPF tier could not read beyond the expected EFAULT walks
(`ebpf.stacks`). What it means for each table:
- `syscall_totals`: exact. Calls, errors and total time are summed in the kernel, so a dropped span does not change them.
- `spans` (the timed syscall calls) and the syscall histograms (`bloodhound hist`): incomplete. Their quantiles are biased
  toward the calls that were kept.
- `samples` and the function tables (`functions`, `by_physical`, `top`): perf's lost records are missing samples, so the
  numbers are lower bounds. Treat the function shares as a ranking, not as totals.
Confirm a change with `bloodhound bench` and `bloodhound diff`; `diff` warns when either side dropped records.
Rerun with a larger ring or a lower sample rate to get the full picture.


The headline also has `throttled`: the perf throttle events (PERF_RECORD_THROTTLE). The kernel stops a sampling event for a while when its rate is too high for the CPU; the samples of those spans are missing. It is not a finding and not in `drops`; read it as `lost` is read: the counts are lower bounds.
### `data.collector_missing`
A collector did not run. The detail says why (for example, `EPERM` for eBPF without CAP_BPF). Its
metrics are absent, not zero. Rerun with the privileges it needs, or accept that the numbers are
missing.
## Unsymbolized functions

A frame with no function name and no symbol is named `<module>+0x<offset>` (the module's base name and its offset in the
file), or `[unknown]` when no module is known. Such a function has no cross-build key, so `diff` never pairs it: it is left
out of the pairing and the verdicts, and its count is in the diff's `unsymbolized_base` and `unsymbolized_current`.
Symbolize it (debug info, or the symbol table of the module) to get a name that pairs.

## Collector notes that are not losses

- `ebpf.stacks` is active with a note when the only walks that failed are off-CPU EFAULT walks (see `docs/ebpf.md`).
- `perf.counters` is active with a note when some hardware counters did not count during the run. Their metrics are absent
  from the report: a counter that never ran is never 0.
