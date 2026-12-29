---
name: bloodhound
description: Where a program's time went. Use to measure or compare runs of a program.
---
`bloodhound run PROGRAM ARGS...` saves r1, r2, ... and prints on stderr times, counts, functions (f1), waits (w1), processes (p1), what was not recorded. Before PROGRAM, `--calls` counts more system calls and `--allocs` estimates C library allocations, at a cost.

| Command | Gives |
|---|---|
| `bloodhound show [RUN...] [ID...]` | summary, function (lines, call sites, loops), wait, thread, process: `show r1 r2 f1 w1` |
| `show t1` | a thread over time: `show r1 t1 --from 2 --to 3 --slices 40` |
| `show chain` | waits leading to t1's end, wakers (--from, --to) |
| `show f1 --code` | instructions and samples |
| `show memory` | resident memory, faults, allocations over the run; --from, --to for the first two |
| `bloodhound diff A B` | A, B, B-A; a side is runs: `r1,r3`, `r1..r5` (medians [lowest-highest]) |
| `bloodhound around w1 [RUN]` | all threads around w1's longest wait |
| `bloodhound query [RUN...] "SQL"` | read-only SQL; `--schema`: tables |

No RUN: latest. f, w IDs hold across runs. `--json` works.

Who released a lock: `show w1`, `around w1`. Wakers are named only when proved; uncontended locks are not seen.

What the numbers mean:
- A chain isn't all that ran: shortening it may leave another longest.
- Thread time: exact, summed over threads. Counters, read/write totals: all processes.
- Functions: sampled, program code only. "Own code" excludes callees. "In parts": each sample counts for one function, library time for its caller. ± is sampling's 95% range.
- Call sites count samples.
- A place: call, inner functions, caller after `<`. Idle threads block too. "Last sample before": nearest known place.
- Without `--calls` only futex and wait4 are counted by place, in windows, not scaled up.
- Page faults: first touches (4 KB or 2 MB), not bytes; many sampled.
- Allocations: estimates (±95%), none if unsure; other allocators unseen.
- "Not recorded" is not zero.

Numbers only, no advice.
