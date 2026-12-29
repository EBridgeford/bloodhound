---
name: bloodhound
description: Where a program's time went. Use to measure or compare runs of a program.
---
`bloodhound run PROGRAM ARGS...` saves r1, r2...; stderr gets times, counts, functions (f1), waits (w1), processes (p1), what was not recorded. Before PROGRAM, at a cost: `--full` (locks, faults from the start), `--calls` (more system calls), `--allocs` (C library allocations, estimated).

|Command|Gives|
|-|-|
|`bloodhound show [RUN...] [ID...]`|summary, function (lines, call sites, loops), wait, thread, process: `show r1 r2 f1 w1`|
|`show t1`|thread over time: `show r1 t1 --from 2 --to 3 --slices 40`|
|`show chain`|waits leading to t1's end, wakers (--from, --to)|
|`show f1 --code`|instructions, samples|
|`show memory`|resident memory, faults, allocations; --from, --to for the first two|
|`bloodhound diff A B`|A, B, B-A; sides: `r1,r3`, `r1..r5` (medians [lowest-highest])|
|`diff --runs 5 'OLD' 'NEW'`|records both in turns after a warm-up, no shell|
|`bloodhound around w1 [RUN]`|all threads at w1's longest wait|
|`bloodhound query [RUN...] "SQL"`|read-only SQL; `--schema`: tables|

No RUN: latest. f, w IDs hold across runs. `--json`.

Lock releasers: `show w1`, `around w1`. Wakers only if proved; uncontended locks unseen.

The numbers:
- Chance parts ranges: 1 metric in 10 at 3 runs, 1 in 125 at 5.
- A chain isn't all that ran: shorten it and another may lead.
- Thread time: exact, summed. Counters, read/write totals: all processes.
- Functions: sampled program code. "Own code" excludes callees. "In parts": each sample counts for one function, library time for its caller. ± is sampling's 95% range.
- Call sites: samples.
- A place: call, functions, caller after `<`. Idle threads block too. "Last sample before": nearest known place.
- No `--full`: locks recorded late or never. No `--calls`: only futex counted by place, unscaled.
- Page faults: first touches (4 KB, 2 MB), not bytes; sampled.
- Allocations: ±95%, none if unsure; other allocators unseen.
- "Not recorded" is not zero.

Numbers only.
