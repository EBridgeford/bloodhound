# Profiler design

How the new `bloodhound` is built. What it must do is in [profiler-spec.md](profiler-spec.md); why it is built this way is in
[profiler-stage-a.md](profiler-stage-a.md). This page is the contract between the packages.

## Packages

| Package | Does | Depends on |
|---|---|---|
| `bh_runlog` | The run directory: data types, writing blocks, reading a run back, recovery of an unfinished run, dropping old event blocks | nothing of ours |
| `bh_remote` | Reads a stopped thread's stack from outside (`/proc/PID/mem` and unwind tables), without stopping it | `bh_elf`, `bh_unwind` |
| `bh_traceid` | Finds and verifies the kernel's trace IDs for system calls as an ordinary user | `bh_sys` |
| `bh_record` | Starts the target held, opens the kernel events, merges the rings, builds the stack table, limits its own cost, writes through `bh_runlog` | the four above |
| `bh_names` | Addresses to functions, lines and inlined frames, with a cache for each build | `bh_elf`, `bh_dwarf`, `bh_demangle` |
| `bh_store` | `totals.db`: tables, IDs that stay the same across runs, read-only SQL | `bh_runlog`, `bh_names`, `bsqlite` |
| `bloodhound` | The five commands and their output | all |

## The run directory

`$BLOODHOUND_HOME/runs/rN/`. `BLOODHOUND_HOME` defaults to `$XDG_STATE_HOME/bloodhound`, then `~/.local/state/bloodhound`. `N` is one more than the
highest number ever used there.

| File | Holds | Dropped for space |
|---|---|---|
| `stacks` | Facts about the run, files seen, stack tables, totals, threads, processes, reductions, losses, the final record | Never |
| `events.0000`, `events.0001`, ... | Ordered event blocks, 8 MB a file | Middle files, except blocks around the slowest waits |
| `totals.db` | SQLite: the totals with names and lines | Can be rebuilt from `stacks` while the binaries exist |

Both kinds of file are a sequence of sections: magic `BH`, kind, stored size, raw size, CRC-32C of the stored bytes, then zstd data. A
reader stops at the first section that is cut short or fails its checksum and reports how much it left out. A block is written at least
every half second, so if the profiler is killed the run lacks at most its last half second.

`bh_runlog/types.blood` defines the types. The rules that matter:

- **Address:** the file number (from 1) in the top 16 bits and the offset in that file in the low 48. File 0 means no file is known.
- **Stack table:** a tree of call sites. Node 0 is the root. A call site already on the path folds back to it, so recursion stays small.
- **Site:** what totals and events refer to. It is a node, the exact address inside it (the leaf), what happened there, and the system
  call when one is known. The leaf function of a sample is the function of the leaf address, not of the node.
- **Epoch:** when the table is full, its totals are written out and a new table starts. The reader joins all epochs into one tree, so
  nothing is folded away.
- **Weight:** each CPU sample carries the number of cycles it stands for, because the rate can change during a run. Shares are shares of
  weight. The sample count is kept as well, and gives the precision.

## What each number is

| Number | Kind | Source |
|---|---|---|
| Wall time, exit status | Exact | Clock, `wait4` |
| Per thread: running, blocked, pushed off CPU | Exact | Switch records. A stop with the preempt mark is "pushed off CPU" |
| Program code against kernel time | Sampled by the kernel's clock tick | `rusage`, whole process tree |
| CPU by function, line, stack | Sampled | Precise sampling of user code |
| Blocked time by place, stack exact | Exact time, exact stack | `futex` traced, or the stack read from outside during the same stop |
| Blocked time by place, last sample before | Exact time, place only the nearest known | The thread's last CPU sample |
| `futex` calls by place | Exact while traced | Trace events. If tracing was off for part of the run, the count is called partial, with the share of time covered |
| Read and write calls and bytes | Exact, whole process tree | `/proc/PID/io` at exit, before the target is reaped |
| Other system calls | Not recorded, and listed as such | With `--calls`: exact count, time and place |
| Instructions, cycles, cache and branch misses, page faults | Exact | Counters inherited by all threads |
| Threads too short to sample | Exact CPU time, too few samples | Threads that ran under 10 ms: how many, their CPU time, and the samples they got |

A number that was reduced, lost or partial is never printed as if it were whole.

## Cost limit

The recorder keeps an estimate of what it costs the target: its own CPU time, plus a measured price for each kernel record by kind. Every
50 ms it compares the total with the target's CPU time, after an allowance for start-up.

1. Samples may use 0.9%. Above that the rate halves, down to 125 a second. Weights keep shares right.
2. Everything together may use 4.5%. Above that, `futex` tracing runs for part of the time only. Waits in the gaps get the last sample
   before them or an outside read, and `futex` counts become partial.
3. If that is not enough the trace events are closed.

Every change is a reduction record: when, what, and why. Stops and starts of threads are never reduced.

## Disk limit

250 MB at once, then 69,000 bytes a second on average. When a run is over it, in this order: the sample rate halves; then the oldest
middle `events` files are dropped, keeping the first, the latest and the blocks around the slowest waits. Totals already hold everything
that was in a dropped block. Each drop is a reduction record with the time range that lost its order. If a write fails or less than 1 GB
is free, event blocks stop and totals go on.