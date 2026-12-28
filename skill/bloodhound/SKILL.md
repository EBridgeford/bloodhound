---
name: bloodhound
description: Where a Linux program's time went. Use to measure or compare runs of a program.
---
`bloodhound run PROGRAM ARGS...` runs it, saves the profile as r1, r2, ... and prints a summary on stderr: times, counts, functions (f1), waits (w1), processes (p1), what was not recorded. `--calls`, before PROGRAM, counts more system calls, at a stated cost.

| Command | Gives |
|---|---|
| `bloodhound show [RUN...] [ID...]` | the summary, or a function (lines, call sites, "in a loop"), wait, thread or process. `show r1 r2 f1 w1` |
| `show t1` | the main thread over time: functions, waits, what ran meanwhile. `show r1 t1 --from 2 --to 3 --slices 40` |
| `show f1 --code` | its instructions, with samples on each |
| `bloodhound diff A B` | A, B and B-A, each a run or several: `diff r1,r3,r5 r2,r4,r6`; `r1..r5` is a range |
| `bloodhound around w1 [RUN]` | each thread around the longest wait of w1 |
| `bloodhound query [RUN...] "SQL"` | read-only SQL; `bloodhound query --schema` lists tables |

No RUN means the latest. f and w IDs are the same in every run. `--json` works too, with every row of a query.

What the numbers mean:
- Threads run, are blocked or pushed off CPU (ready). Times are exact, summed over threads.
- Only program code is sampled by function. "Own code" leaves out callees; "with callees" includes them. ± is the 95% range of sampling only.
- "In parts": each sample counts for one function; large callers are replaced by what they call, library time is its caller's.
- Call sites count samples, not calls.
- "Blocked by place": the system call and the program's inner functions, caller after `<`. An idle thread is blocked too. "Last sample before": only the nearest known place.
- Counters and read/write totals are exact, for all processes. Without `--calls` only futex calls are counted by place.
- `diff` of several runs a side gives medians [lowest-highest]; one run has no known range.
- "Not recorded" is not zero.

The tool measures; it does not say what a number means or what to do.
