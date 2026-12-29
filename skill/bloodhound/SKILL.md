---
name: bloodhound
description: Where a program's time went. Use to measure or compare runs of a program.
---
`bloodhound run PROGRAM ARGS...` runs it, saves r1, r2, ... and prints a summary on stderr: times, counts, functions (f1), waits (w1), processes (p1), what was not recorded. `--calls`, before PROGRAM, counts more system calls, at a cost.

| Command | Gives |
|---|---|
| `bloodhound show [RUN...] [ID...]` | the summary, or a function (lines, call sites, "in a loop"), wait, thread, process: `show r1 r2 f1 w1` |
| `show t1` | a thread over time: `show r1 t1 --from 2 --to 3 --slices 40` |
| `show f1 --code` | its instructions, with samples |
| `bloodhound diff A B` | A, B, B-A; a side is runs: `diff r1,r3 r2,r4`, `r1..r5` |
| `bloodhound around w1 [RUN]` | every thread around w1's longest wait |
| `bloodhound query [RUN...] "SQL"` | read-only SQL; `bloodhound query --schema` lists tables |

No RUN means the latest. f and w IDs are the same in every run. `--json` works too.

Who released a lock, and what was it doing: `show w1` (who woke its waits, locks), then `around w1` (the longest wait: the waker and what it did meanwhile). A waker is named only when proved. A lock taken without waiting is not seen.

What the numbers mean:
- Thread time (running, blocked, pushed off CPU) is exact, summed over threads. Counters and read/write totals cover all processes.
- Functions are sampled, program code only. "Own code" leaves out callees. "In parts": each sample counts for one function, library time for its caller. ± is the 95% range of sampling.
- Call sites count samples, not calls.
- A place: the call, the program's inner functions, caller after `<`. Idle threads block too. "Last sample before": only the nearest known place.
- Without `--calls` only futex and wait4 calls are counted by place; in windows, not scaled up.
- `diff` of several runs a side gives medians [lowest-highest].
- "Not recorded" is not zero.

It measures; it does not say what a number means or what to do.
