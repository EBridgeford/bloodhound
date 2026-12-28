---
name: bloodhound
description: Where a Linux program's time went. Use to measure, inspect or compare runs of a program.
---
`bloodhound run PROGRAM ARGS...` runs a program, saves the profile as r1, r2, ... and prints a summary on stderr. `--calls` (before PROGRAM) records every system call.

| Command | Gives |
|---|---|
| `bloodhound show [RUN...] [ID...]` | the summary, or what was recorded about a function (f1: lines, callers, waits, calls), wait (w1: stack, lengths, threads), thread (t1) or process (p1). Several at once: `show r1 r6 f1 w1` |
| `bloodhound diff A B` | the numbers of both and the difference. A and B are a run (r1) or several (r1..r5, r1,r3) |
| `bloodhound around w1 [RUN]` | what each thread did around the longest wait of w1 |
| `bloodhound query [RUN...] "SQL"` | read-only SQL; `query --schema` lists the tables |

No RUN means the latest. f and w IDs are the same in every run. `--json` works everywhere.

What the numbers mean:
- Each thread is running, blocked, or pushed off the CPU (it could run, another thread had the CPU). Times are exact and summed over threads, so they can exceed wall time.
- Program code against kernel time is sampled by the kernel's clock tick. Only program code is sampled by function. "Own code" leaves out called functions; "with callees" includes them. ± is the 95% range of the sampling only.
- "Blocked by place" gives the system call and the program's innermost functions, caller after `<`. An idle thread is also blocked. "Last sample before" means the place is only the nearest known one. `show w1` and `around` use events, which long runs may drop; output says so.
- Counters are exact. Only futex calls are recorded by place unless `--calls`; "counted for N % of the run" means the counts are partial. Read and write totals cover the whole process tree.
- `diff` gives medians of several runs, with lowest and highest, and leaves out what is within that spread.
- "Not recorded" is not zero.

The tool measures; it does not say what a number means or what to do.
