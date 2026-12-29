---
name: bloodhound
description: Where a program's time went. Use to measure or compare runs of a program.
---
`bloodhound run PROGRAM ARGS...` runs it, saves r1, r2, ... and prints on stderr: times, counts, functions (f1), waits (w1), processes (p1), what was not recorded. `--calls`, before PROGRAM, counts more system calls, at a cost.

| Command | Gives |
|---|---|
| `bloodhound show [RUN...] [ID...]` | the summary, or a function (lines, call sites, loops), wait, thread, process: `show r1 r2 f1 w1` |
| `show t1` | a thread over time: `show r1 t1 --from 2 --to 3 --slices 40` |
| `show chain` | waits leading to t1's end, who woke whom (--from, --to) |
| `show f1 --code` | instructions and samples |
| `show memory` | resident memory and page faults over time (--from, --to) |
| `bloodhound diff A B` | A, B, B-A; a side is runs: `diff r1,r3 r2,r4`, `r1..r5` (medians [lowest-highest]) |
| `bloodhound around w1 [RUN]` | every thread around w1's longest wait |
| `bloodhound query [RUN...] "SQL"` | read-only SQL; `query --schema` lists tables |

No RUN: latest. f and w IDs hold across runs. `--json` works too.

Who released a lock, doing what: `show w1`, then `around w1`. Wakers are named only when proved; uncontended locks are not seen.

What the numbers mean:
- A chain is not all that ran: shortening a piece may make another chain longest.
- Thread time is exact, summed over threads; counters and read/write totals cover all processes.
- Functions are sampled, program code only. "Own code" excludes callees. "In parts": each sample counts for one function, library time for its caller. ± is sampling's 95% range.
- Call sites count samples, not calls.
- A place: the call, then inner functions, caller after `<`. Idle threads block too. "Last sample before": nearest known place only.
- Without `--calls` only futex and wait4 calls are counted by place, in windows, not scaled up.
- Page faults are first touches (4 KB or 2 MB), not bytes; many are sampled.
- "Not recorded" is not zero.

Numbers only: no judgement or advice.
