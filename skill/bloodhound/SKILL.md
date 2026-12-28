---
name: bloodhound
description: Where a Linux program's time went. Use to measure, inspect or compare runs of a program.
---
`bloodhound run PROGRAM ARGS...` runs it, saves the profile as r1, r2, ... and prints a summary on stderr: times, counts, functions (f1), waits (w1), processes (p1), what was not recorded. `--calls`, before PROGRAM, counts many system calls by place, at a stated cost.

| Command | Gives |
|---|---|
| `bloodhound show [RUN...] [ID...]` | the summary, or a function (lines, call sites with file:line and "in a loop"), wait, thread (t1) or process. `show r1 r2 f1 w1` |
| `show f1 --code` | its instructions, with samples on each |
| `bloodhound diff A B` | A, B and B-A, each a run or several: `diff r1,r3,r5 r2,r4,r6`; `r1..r5` is a range |
| `bloodhound around w1 [RUN]` | each thread around the longest wait of w1 |
| `bloodhound query [RUN...] "SQL"` | read-only SQL, several statements with `;`; `bloodhound query --schema` lists tables |

No RUN means the latest. f and w IDs are the same in every run. `--json` works too.

What the numbers mean:
- Threads are running, blocked or pushed off the CPU (ready). Times are exact, summed over threads.
- Program code against kernel time is sampled by the kernel's clock tick. Only program code is sampled by function. "Own code" leaves out callees; "with callees" includes them. ± is the 95% range of sampling only.
- Call sites count samples, not calls.
- "Blocked by place": the system call and the program's inner functions, caller after `<`. An idle thread is blocked too. "Last sample before": only the nearest known place. Long runs may drop events that wait detail and `around` use; output says so.
- Counters and read/write totals are exact, the whole process tree. Only futex calls are recorded by place without `--calls`; "counted for N % of the run": partial.
- With several runs `diff` gives medians, lowest and highest; within that spread is "same".
- "Not recorded" is not zero.

The tool measures; it does not say what a number means or what to do.
