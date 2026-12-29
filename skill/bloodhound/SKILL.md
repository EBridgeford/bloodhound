---
name: bloodhound
description: Where a program's time went. Use to measure or compare runs of a program.
---
`bloodhound run PROGRAM ARGS...` saves r1, r2...; stderr gets times, counts, functions (f1), waits (w1), processes (p1), what's not recorded. Before PROGRAM, at a cost: `--full` (locks and page faults from the start), `--calls` (more system calls), `--allocs` (C library allocations, estimated).

|Command|Gives|
|-|-|
|`bloodhound show [RUN...] [ID...]`|summary, function (lines, call sites, loops), wait, thread, process: `show r1 r2 f1 w1`|
|`show t1`|thread over time: `show r1 t1 --from 2 --to 3 --slices 40`|
|`show chain`|waits leading to t1's end, wakers (--from, --to)|
|`show f1 --code`|instructions|
|`show memory`|resident memory, faults, allocations|
|`bloodhound diff A B`|A, B, B-A; sides: `r1,r3`, `r1..r5` (medians [lowest-highest])|
|`diff --runs 5 'OLD' 'NEW'`|records both in turns|
|`bloodhound around w1 [RUN]`|all threads at w1's longest|
|`bloodhound query [RUN...] "SQL"`|read-only SQL; `--schema`: tables|

No RUN: latest. f, w IDs hold across runs. `--json`.

Who released a lock: `show w1`, `around w1`. Wakers only if proved ("not proved": a child's pipe closed in an epoll wait). Uncontended locks unseen.

The numbers:
- Without `--full`, locks are recorded late, in short runs never.
- Ranges apart by chance: 1 metric in 10 at 3 runs, 1 in 125 at 5.
- A chain isn't all that ran: shorten it and another may be longest.
- Thread time: exact, summed. Counters, read/write totals: all processes.
- Functions: sampled program code. "Own code" excludes callees. "In parts": each sample counts for one function, library time for its caller. ± is sampling's 95% range.
- Call sites: samples.
- A place: call, functions, caller after `<`. Idle threads block too. "Last sample before": nearest known place.
- Page faults: first touches (4 KB, 2 MB), not bytes; sampled.
- Allocations: ±95%, none if unsure; other allocators unseen.
- "Not recorded" is not zero.
- `diff` omits changes < 0.1% (time: 1%, 1 ms).
