---
name: bloodhound
description: Where a Linux program's time went. Use to measure, inspect or compare runs of a program.
---
`bloodhound run PROGRAM ARGS...` runs it, saves the profile as r1, r2, ... and prints a summary on stderr: times, counts, functions (f1), waits (w1), processes (p1), what was not recorded. `--calls`, before PROGRAM, counts many system calls by place, at a cost it states.

| Command | Gives |
|---|---|
| `bloodhound show [RUN...] [ID...]` | the summary, or a function (lines, callers, callees, waits, calls), wait (stack, lengths, threads), thread (t1) or process. `show r1 r2 f1 w1` |
| `bloodhound diff A B` | A, B and B-A. A and B are a run or several. Run old and new in turn, then `diff r1,r3,r5 r2,r4,r6`; `r1..r5` is a range |
| `bloodhound around w1 [RUN]` | what each thread did around the longest wait of w1 |
| `bloodhound query [RUN...] "SQL"` | read-only SQL; `bloodhound query --schema` lists tables |

No RUN means the latest. f and w IDs are the same in every run. `--json` works too.

What the numbers mean:
- Each thread is running, blocked or pushed off the CPU (ready, not running). Times are exact, summed over threads, so can exceed wall time.
- Program code against kernel time is sampled by the kernel's clock tick. Only program code is sampled by function. "Own code" leaves out callees; "with callees" includes them. ± is the 95% range of sampling only.
- "Blocked by place": the system call and the program's inner functions, caller after `<`. An idle thread is blocked too. "Last sample before": only the nearest known place. Wait detail and `around` use events, which long runs may drop; output says so.
- Counters and read/write totals are exact, the whole process tree. Only futex calls are recorded by place without `--calls`; "counted for N % of the run": partial.
- With several runs `diff` gives medians, with lowest and highest, and lists what is within that spread as the same.
- "Not recorded" is not zero.

The tool measures; it does not say what a number means or what to do.
