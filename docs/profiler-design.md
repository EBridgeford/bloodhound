# Profiler design

How the new `bloodhound` is built. What it must do is in [profiler-spec.md](profiler-spec.md); why it is built this way is in
[profiler-stage-a.md](profiler-stage-a.md). This page is the contract between the packages.

## Packages

| Package | Does | Depends on |
|---|---|---|
| `bh_runlog` | The run directory: data types, writing blocks, reading a run back, recovery of an unfinished run, dropping old event blocks | `bh_sys` |
| `bh_remote` | Reads a stopped thread's stack from outside (`/proc/PID/mem` and unwind tables), without stopping it | `bh_elf`, `bh_unwind`, `binfmt` |
| `bh_traceid` | Finds and verifies the kernel's trace IDs for system calls as an ordinary user | `bh_sys` |
| `bh_record` | Starts the target held, opens the kernel events, merges the rings, builds the stack table, limits its own cost, writes through `bh_runlog` | the four above |
| `bh_names` | Addresses to functions, lines and inlined frames, with a cache for each build | `bh_elf`, `bh_dwarf`, `bh_demangle` |
| `bh_disasm` | x86-64 instructions as text, and whether one is in a loop | `binfmt`, `bh_elf`, `bh_dwarf` |
| `bh_store` | `totals.db`: tables, IDs that stay the same across runs, read-only SQL; call sites and annotated code | `bh_runlog`, `bh_names`, `bh_disasm`, `bsqlite` |
| `bloodhound` | The five commands and their output | all |

## The run directory

`$BLOODHOUND_HOME/runs/rN/`. `BLOODHOUND_HOME` defaults to `$XDG_STATE_HOME/bloodhound`, then `~/.local/state/bloodhound`. `N` is one more than the
highest number ever used there.

| File | Holds | Dropped for space |
|---|---|---|
| `stacks` | Facts about the run, files seen, stack tables, totals, threads, processes, reductions, losses, the final record | Never |
| `events.0000`, `events.0001`, ... | Ordered event blocks, 8 MB a file | Middle files, except blocks around the slowest waits |
| `pending` | The block being filled, memory-mapped, 1 MB at most | Never |
| `wakes` | How each wait ended, one row each, 8 MB at most; past that rows stop and the sums go on (a `wakes_dropped` reduction) | Never |
| `totals.db` | SQLite: the totals with names and lines. Written whole and renamed, not synced | Can be rebuilt from `stacks` while the binaries exist |

The sums of how waits ended and the words waited on are in `stacks`; `bh_record`'s disk budget adds up every file of the
directory, so `wakes` counts against it like the rest. A kill loses the rows of the last flush interval at most.

`totals.db` is not synced to the disk: it holds nothing the run's own files do not. One that a power cut left empty or
zeroed is built again when it is next asked for.

**At the end of a run.** Closing the last trace event of a kind waits about 40 ms in the kernel. The recorder does not
wait: it forks a child that holds those descriptors and nothing below or above them, and ends at once, so the wait is that
child's exit. It holds no terminal or pipe of the recorder's standard streams. A recording started in those tens of
milliseconds waits in the kernel when it opens a trace event.

All three kinds of file are a sequence of sections: magic `BH`, kind, stored size, raw size, CRC-32C of the stored bytes, then zstd data. A
reader stops at the first section that is cut short or fails its checksum and reports how much it left out. A block is written at least
every half second. Until then its events, and the files, nodes and sites it added, are in `pending`, a file mapped into the recorder's
memory, so they survive the profiler being killed. The reader takes them from there. `pending` is removed when a run ends normally.

**Long runs.** The recorder holds the threads and processes there are, not those there were: the record of one that ended is written to
`stacks` and let go, as are the losses. Each entry is written with its index, the last one for an index stands, and the live ones are
written again now and then, so a run cut short has those written so far. Code addresses that come back in every table are written once.
`totals.db` is built from one epoch of the stack table at a time. `stacks` says which version of its format it is; a run written in
another is refused in one sentence.

`bh_runlog/types.blood` defines the types. The rules that matter:

- **Address:** the file number (from 1) in the top 16 bits and the offset in that file in the low 48. File 0 means no file is known.
- **Stack table:** a tree of call sites. Node 0 is the root. A call site already on the path folds back to it, so recursion stays small.
- **Site:** what totals and events refer to. It is a node, the exact address inside it (the leaf), what happened there, and the system
  call when one is known. The leaf function of a sample is the function of the leaf address, not of the node.
- **Epoch:** when the table is full, its totals are written out and a new table starts. The reader joins all epochs into one tree, so
  nothing is folded away.
- **Call sites:** the address of a node is the return address minus one, so it lies in the call. Names are looked up for it as it stands. A leaf is
  the exact address.
- **Threads:** events name a thread by its index in the thread table, because the kernel reuses thread numbers.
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
| Blocked time by place, last sample before | Exact time, place only the nearest known | The thread's last CPU sample. The call is named when the trace or an outside read said it, without a whole stack |
| `futex` calls by place | Exact while traced | Trace events, opened during the run unless `--full` ("Locks, opened late"). If tracing was off for part of the run, the count is called partial, with the share of time covered; never traced, it is not recorded, not zero |
| Read and write calls and bytes | Exact, whole process tree | `/proc/PID/io` at exit, before the target is reaped |
| `wait4` by place | A wait over 5 ms | Its call and arguments are read from `/proc/PID/task/TID/syscall` during the stop; counted only with `--calls` |
| Other system calls | Not recorded, and listed as such | With `--calls`: exact count, time and place |
| Instructions, cycles, cache and branch misses, page faults | Exact | Counters inherited by all threads |
| Page faults by function | Sampled; with `--full` exact while few, then sampled | The kernel's page fault event, user mode only |
| Resident memory over time and its peaks | Read at intervals | `/proc/PID/statm` and `VmHWM` of the live processes; the largest process's peak from `wait4` |
| Callers in a program without frame pointers | Sampled, or exact for a traced call read whole | A copy of the stack (8 KB a sample, 1 KB a call) and unwind tables. One cut short is joined to the thread's last whole stack (`joined_stacks`), or counted in `cut_stacks`. A joined one is never called exact |
| Threads too short to sample | Exact CPU time, too few samples | Threads that ran under 10 ms: how many, their CPU time, and the samples they got |

A number that was reduced, lost or partial is never printed as if it were whole.

## Allocations

`run --allocs` estimates the calls of the C library's allocator, their bytes, and where they come from. Nothing of it is
opened or changed without the flag.

**How.** Hardware execution breakpoints on `malloc`, `calloc`, `realloc` and one of `posix_memalign` and `aligned_alloc`
(four debug registers), opened on the held program, inherited by its threads and processes, and given their addresses once
the C library is mapped (a static program's own, when it has symbols). No code is changed and there is no ptrace. A hit is
about 1.4 us of the program's time, so they are on only in a window of each slot (10 ms in the first second, then 50 ms),
at a random place in it, and the window's length follows the hit rate (0.6 % to 16 % of the slot, aiming at hits of 1.1 % of CPU).
The breakpoints and a count of user instructions form one group on each CPU. The estimate of a slot is hits in the window /
instructions in the window × instructions in the slot: per instruction, so that the slowing inside the window does not
enter. Each hit keeps the function, the size asked for, the thread, the return address and the callers.

**Ranges** are 95 %, from how the rate differs between neighbouring windows, with a floor of 1 % of a total (0.3 points of
a share) for what the method itself may be off by. They are not given (`±?`, NULL) with fewer than 20 windows, with less than
half the instructions in usable slots, or for a quantity held as unevenly as by fewer than 10 equal windows.

**Counted once.** glibc passes `realloc(NULL, n)`, and aligned requests of 16 bytes or less, on to its `malloc`. The inner
hit is dropped: the same thread, size, return address and stack pointer as the hit before, or a return address inside the
outer function.

**No numbers at all**, with the reason in the output, when:
- any process exec's a program after the first (the addresses then mean other code); so also a shell script or a wrapper;
- the program is static without a symbol `malloc` (stripped), or defines `malloc` itself, or a mapped library does;
- it imports two of the aligned allocation functions;
- no debug register or instruction counter is free, the counters were multiplexed, or the limit on locked memory is used up
  (another profiler running);
- there are more than 300 threads, or switching a window took over 5 ms;
- more than 2 % of the instructions ran before the breakpoints were armed (a run of a few tens of milliseconds);
- records of exec were lost.

**What is not seen:** allocations of an allocator of the program's own, of the Blood runtime, of `mmap`, and calls of the
aligned functions that have no breakpoint (`memalign`, `valloc`, and of `aligned_alloc` / `posix_memalign` the other one,
called by a library). Only the recognised cases are named (the Blood runtime, jemalloc, mimalloc, tcmalloc); a program's own
arena shows only as the blocks it asks `malloc` for. The stretch before arming is taken to be like the rest. A function's
own allocations are those where it is the innermost of the program's functions, library code counting for its caller.

**Cost,** measured, is in docs/profiler-results.md.

## Cost limit

The recorder keeps an estimate of what it costs the target: its own CPU time, plus a measured price for each kernel record by kind. It
compares the total with the target's CPU time as it goes, after 10 ms of allowance. Its limits leave out the first 30 ms of the recorder's own CPU
time, which every run has once; the estimate that is reported (`est_cost_ns`) holds all of it.

The reported estimate also holds what the limits are not held against, because closing windows of tracing would not give it back:

- **Each new thread** inherits every event of every CPU. Per event it costs 7 us for a traced call's, 1 us for another and 2.5 us for a counter:
  about 0.67 ms a thread on 16 CPUs with the default events. A disabled event costs the same as an enabled one, measured with threads and with
  forks, one and 16 at a time. About as much again is spent on other CPUs, outside the program's own CPU time, and is not counted.
- **Each new process** costs 0.15 ms besides its thread, and **each exec** after the first program's 0.3 ms.
- **Each switch record** stands for 2 us besides its price: the kernel takes the thread's events off the CPU or puts them on it. Disabled
  events cost about a third of that, so tracing in windows would save little of it.
- 15 ms once, for writing the run and the summary after the recorder has taken its own CPU time.

It stays an estimate. Where recording added more than 3% of CPU it was 0.9 to 1.15 of the measured cost, but for a compiler's edit build,
where it is about 0.6 ([profiler-results.md](profiler-results.md)).
It wakes at least every 5 ms, on `epoll`. Each CPU has a ring of 64 pages for samples and switches and one of 128 for traced calls alone,
so that a storm of calls can lose only calls and never a stop or a sample.

1. Samples may use 0.9%. Above that the rate halves, down to 125 a second. Weights keep shares right.
2. Everything together may use 3.5%, by prices that are too low for some programs. While it fits, `futex` tracing, once opened, is on all the time.
   Once it does not, tracing runs in windows for the rest of the run, never closed for good: each check (every 50 ms) draws whether it is
   on, with a chance that makes calls cost what the rest leaves of the total, as measured in earlier windows (the newest weighing most),
   less what was overspent or plus what was left. A burst of calls lowers the chance and a calm time raises it again, up to always on.
   Where switching takes long (many threads: about 0.6 ms with 35) a window lasts at least 50 times as long. A traced call counts with
   0.6 us of the recorder's time besides the price of its records.
3. Calls get at least 1% of the program's CPU time, so the total can pass 3.5% by that much. Above 3.5%, once there are 25,000
   samples, the sample rate halves too (twice at most), at any check. With `--calls` tracing stays on whatever it costs, and the summary
   says what that is.

Every traced event costs a program at each context switch, whether it makes the call or not, for the kernel schedules each event
of a thread there. It also costs every thread that is ever started: about 7 us for each event and CPU, enabled or not, against under
1 us for another event. So by default only the entry and return of `futex` are traced. `wait4` is read from outside, and the end of
a thread waking `pthread_join` needs no event of its own (see "Who ended a wait"). `--calls` traces every call of the table, `waitid`
and `wait4` among them.

### Locks, opened late

Unless `--full` or `--calls` asks, no trace event is opened at the start and no trace ID is looked up. A run that turns out to be
long enough opens them on its running threads (`pkg/record/attach.blood`, `late_pays` in `limit.blood`): after 3 s of CPU time; or
after 0.5 s of wall time with two or more threads that use under a quarter of a CPU. In both cases the threads started so far, at 32
events of 7 us each, must be at most 1 % of the CPU time (waiting: or of the wall time), and at most 200 threads may be alive.

Each pass opens the events, disabled, on every thread of the run that may not have them, from the fork records checked against
`/proc/PID/task`. A thread inherits what its creator has when it is made; one made while its creator was being opened is opened
too, and has its events twice: a second record of an entry or return, within 50 us of the first and with the same data, is dropped.
A pass that opens nothing ends it: all are enabled. A program that starts threads faster than passes can follow them for 2 s stays
untraced, and so does one where an event cannot be opened; the run says why. Up to then the run has a gap like any other: waits are
not traced. One line says from when locks were recorded (`futex_late`), or that they were not and why.

Counts in the windows are exact and are never scaled up: they are of the share of the run in `runs.futex_traced`. Waits in the gaps get
the last sample before them or an outside read. One `futex_partial` reduction covers all the windows and says how many there were.

Every change is a reduction record: when, what, and why. Other kinds of reduction: `counters_multiplexed`, `calls_partial` (the kernel held
traced calls back), `cut` (an unfinished run: what could not be read back). Stops and starts of threads are never reduced.

**Page faults give way first.** By default one in 37 of each thread's faults on each CPU is recorded from the start and stands for
37, from one event a CPU, so a thread inherits one; a short program then has few records or none, and the exact total is the kernel's
counter. When the records of those cost too much (the rule below), the event counts in one window of 16 (50 ms each, picked at
random) and a record stands for 592. With `--full`, a record costs about 1.5 us of the program's CPU time and 1 us of the recorder's (measured
on short stacks: 1.2 to 1.4 us in all), and while all of them fit 0.3 % of the program's CPU time and 10 ms more (4,000 records),
every fault is recorded. From then on one in 37 is. When the records of those
cost more than 0.3 % of the CPU time since and 15 ms, one in 599 is, and stands for 599. A total over 3.5 % does not do this:
each count of a thread on a CPU ends with up to a period of faults that no record stands for, which at 599 was 11 % of a cold
compiler build (3.2 million faults, 1,149 threads, 1,700 such counts) and at 37 is 1 %. Their ring is 64 pages a CPU
and their own, so a burst can lose faults and nothing else.

On a compiler's edit build (2.1 s of CPU, 167,000 faults, 55 threads, 16 CPUs) page faults add about 70 ms of CPU, medians of
20 interleaved runs: about 40 ms for the three events, which every thread inherits on every CPU, and about 35 ms for 8,400
records and what is made of them.

## Disk limit

250 MB at once, then 69,000 bytes a second on average. When a run is over it, in this order: the sample rate halves; then the oldest
middle `events` files are dropped, keeping the first, the latest and the blocks around the slowest waits. Totals already hold everything
that was in a dropped block. Each drop is a reduction record with the time range that lost its order. If a write fails or less than 1 GB
is free, event blocks stop and totals go on.

## Tables

What `bloodhound query` offers. Every table but `functions` and `waits` has a `run` column, so several runs can be queried at once: `query r1 r2 "SQL"` or `r1..r5`.
Without a run the latest is used. Times are ns. Columns are exact unless marked.

| Table | Columns | Kind |
|---|---|---|
| `runs` | `run, command, wall_ns, exit_code, signal, processes, threads, running_ns, program_ns, kernel_ns, pushed_off_ns, blocked_ns, samples, sampler, instructions, cycles, cache_misses, branch_misses, page_faults, read_calls, read_bytes, write_calls, write_bytes, futex_traced, short_threads, short_threads_ns, short_threads_samples, lost_records, lost_call_records, own_cpu_ns, est_cost_ns, complete, peak_rss, alloc_count, alloc_count_range, alloc_bytes, alloc_bytes_range, alloc_windows` | Exact, except `program_ns` and `kernel_ns` (kernel's clock tick). NULL means not recorded. `futex_traced` is the share of the run it was on. `peak_rss` is the highest sum of resident memory that was read, in bytes |
| `functions` | `id, name, file, line, module` | |
| `cpu` | `run, function, self_samples, total_samples, self_share, total_share, self_ns, total_ns` | Sampled. Shares and ns are of program code |
| `lines` | `run, function, file, line, samples, share` | Sampled |
| `allocs` | `run, function, count, total_count, bytes, total_bytes, count_share, total_count_share, bytes_share, total_bytes_share`, each with `_range`; `size_range, seen` | `--allocs` only. Estimated ("Allocations") |
| `waits` | `id, call, place` | One row for each place. `place` is up to three of the program's own functions, innermost first |
| `wait_times` | `run, wait, count, total_ns, max_ns, stack_is` | Times exact. `stack_is` is `exact` or `last sample before` |
| `wait_lengths` | `run, wait, from_ns, to_ns, count, total_ns` | Exact |
| `calls` | `run, call, function, count, total_ns, blocked_ns, counted` | `counted` is `exact` or `partial` |
| `threads` | `run, id, tid, process, name, start_ns, end_ns, running_ns, pushed_off_ns, blocked_ns, samples, creator` | Exact. `creator` is the thread that made it, NULL when not known |
| `processes` | `run, id, pid, parent, name, command, start_ns, end_ns, threads, running_ns, peak_rss` | Exact, except `peak_rss`: the highest resident memory read of it (bytes), NULL when it was never read |
| `faults` | `run, function, own, total, own_share, total_share, counted, own_range, total_range` | Page faults in program code by function: innermost (`own`) and anywhere on the stack (`total`). `counted` is `exact`, `SAMPLED` or `partial`; the ranges are 95 % ranges of the shares, 0 when every fault was recorded |
| `memory` | `run, process, t_ns, resident_bytes` | Resident memory at the times it was read. `process` NULL: the sum over the processes |
| `wakes` | `run, wait, how, function, place, lock, count, total_ns, max_ns` | How waits in `futex`, `wait4` and (with `--calls`) `waitid` ended. `how` is `thread`, `thread exit`, `child exit`, `timeout`, `signal`, `one of several`, `not traced` or `not seen`. `function` and `place` are where the waker made its call; `function` by the rule of `calls.function`. Exact where it names a waker. From the sums, so whole when rows were dropped |
| `locks` | `run, id, process, name, address, waits, total_ns` | Words that threads waited on with `futex`. `id` is `k1`, `k2` ... by total waiting time, within the run. `name` is a data symbol of a binary and the offset in it (`jobq::QUEUE+8`) for a word in the writable data of a file that is still the recorded one, else NULL. `address` is text, `0x...` |
| `slowest` | `run, wait, t_ns, thread, dur_ns, stack_is` | Up to 100 longest waits, exact |
| `stacks` | `run, id, function, wait, kind, call, count, total_ns, path` | `path` is outermost first, joined with ` > ` |
| `events` | `run, t_ns, thread, kind, dur_ns, function, wait, stack, how, woken_by, woken_at, waker_function, lock` | Every event, in order. The last five are for waits in `wakes`: `woken_by` is a thread, `woken_at` the time of its call |
| `reductions` | `run, from_ns, to_ns, what, detail` | |

A page fault is in `stacks` (kind `fault`: `count` is the faults, `total_ns` NULL) and in `events` (`dur_ns` is the number of faults the record stands for).

IDs are text in every table (`f12`, `w3`, `t1`, `p1`, `s1`, `k1`). Shares are fractions from 0 to 1. Kinds of events and stacks: `sample`, `pushed off CPU`, `blocked`, `call`,
and for events `start`, `end`, `exec`. `--from` and `--to` keep events that overlap the range.

`select ... from sqlite_master` lists every table above, `stacks` and `events` included. Several statements split by `;` are run in order and
give one table each; all must be reads.

`stacks` and `events` are not stored in `totals.db`. They are read from the run's own files when a query names them. `--from` and `--to` limit
`events` to part of the run; past 1,000,000 events a range is required.

**The format of `totals.db`.** Its `user_version` says which version of what it holds made it (0 before there was one;
`bh_store.Store.format`). Two runs whose numbers differ had their names read by different versions of `bloodhound`, so one
function can be under two IDs. Old totals are not built again; a table they lack reads as empty.

**IDs.** `f12` is the same function and `w3` the same place in every run: `$BLOODHOUND_HOME/ids` holds them. A function is its module's file
name and its name without the compiler's hash. A place is the system call and its functions. New IDs go to a run's functions in order of
CPU time, so important ones stay short. `t1` (thread) and `p1` (process) count within one run.

## Commands

    bloodhound run [--full] [--calls] [--allocs] PROGRAM ARGS...
    bloodhound show [RUN...] [ID...] [--code]
    bloodhound show [RUN...] [t1] [--from S] [--to S] [--slices N]
    bloodhound show [RUN...] chain [--from S] [--to S] [--slices N]
    bloodhound show [RUN...] memory [--from S] [--to S] [--slices N]
    bloodhound around ID [RUN]
    bloodhound diff A B            A and B are r1, r1..r5 or r1,r3
    bloodhound diff --runs N [--full] [--calls] [--allocs] 'COMMAND A' 'COMMAND B'
    bloodhound query [RUN...] [--from S] [--to S] "SQL"      or query --schema [TABLE]

- Everything after PROGRAM belongs to it. Options of `run` come before it. `--` is accepted and not needed.
- `run` prints the summary on stderr. The program's stdin, stdout, stderr, exit code and death by signal pass through. SIGINT, SIGTERM and
  the like sent to `bloodhound` go to the target; the profile is still finished.
- If the profiler cannot work, the program still runs, and one line on stderr says what is missing.
- `--json` before or after any command's arguments (but before PROGRAM for `run`) gives the same facts as JSON.
- Exit codes: `run` gives the program's; the others 0, or 2 for a wrong request; `diff --runs` 1 when a run fails.
- The summary is at most 2,048 bytes, `diff` at most 3,000, one `--code` listing at most 3,000, a thread, a chain or memory at most 3,000 (more only when over 20 slices are asked for) and `query --schema` at most 2,048. Rows
  left out are counted.
### What the text leaves out

The text is shorter than `--json`, which keeps these rows (up to the facts' own caps). Each list counts what it did not show.

- A function with one sample or less, or whose 95 % sampling range is as large as its share, is not a row of the summary, of
  its parts or of a chain's functions; a thread's samples by function leave out those of one. A row of page faults is left out
  for a sampled share inside its range, or under 0.5 % of the faults.
- `show fN`: at most 5 lines, 3 callers, 3 callees, each with at least two samples and a twentieth of the largest row's, and 3
  places blocked inside it.
- `show wN`: 6 frames, 3 of the longest waits, and the lengths that hold a fiftieth of the waits or of the blocked time, the
  others added up.
- `show` with several runs: lines under a heading that an earlier run has too are replaced by `the same N lines as in r1`.
- `show memory`: 10 rows of time unless `--slices` asks otherwise.
- `show fN --code`: an instruction with one sample is left out like one with none (the line that counts them says how many
  samples they had), and the text is at most 2,400 bytes.
- `show t1`: a slice that mostly ran with one sample at most names no function, and such neighbours are joined; so are
  mostly blocked neighbours in which no function has half, when they waited at one place, the process's other threads were
  in the same function (when one had over 60 %) and other processes either ran or did not.

`diff` does not list a change that is beyond the runs' range but too small to mean much: under 1 % of the larger median or
under 1 ms for a time, under 0.1 % for a count, under 0.1 % or 1 KB for bytes. A count or bytes that were nothing on one side
are always listed, The sizes come from what the numbers resolve:
exact counters of two equal programs differ by far less than 0.1 %, and thread times by up to about 1 %. One line names the
totals left out this way with B's median, another counts the functions, blocked places and call places. Notes on what a run
lost or reduced are said once, with the runs they are true of.

- `query` prints at most 30 rows as text, or as many as the statement's LIMIT. When rows are left out, the first line says how many, and so does a
  line on stderr. `--json` holds every row.
- `diff` compares no wakes. When the compared runs' totals are of different formats it says in one line, never left out, which were
  read by an older version of `bloodhound`: one function may then be listed as two.
- `show` prints what there is for each ID and run, and one line where there is nothing: `f12 in r1: no samples` (threads, processes and
  waits: `not in this run`). An ID that no run knows is named on stderr with exit code 2, after the others are printed.
- `diff` leaves out a function on over 95 % of the samples on both sides with the same own time (`main` and what calls it), and counts
  these in one line. Counts of 100 million and more are printed with four digits; `--json` has them whole.

### Repeated runs: `diff --runs`

`diff --runs N` records N runs (1 to 50) of each of two commands and prints `diff` of them, so they can be shown and queried
like any runs. The code is `pkg/tool/repeat.blood`.

- Each command is one word of the command line, split into words by the shell's quoting rules (quotes, backslash). Nothing is
  expanded and no shell runs it: an unquoted `$`, `` ` ``, `|`, `;`, `<`, `>`, `*`, `&`, `~` or newline is refused. `sh -c '...'` runs
  one, and the shell is then part of the recording.
- One warm-up run of each side comes first, recorded like the others so that the caches of the program and of the profiler
  are filled, and then removed. Its run number is not used again.
- The recorded runs alternate A B B A A B B A .., so that a steady drift of the machine or the program falls on both
  sides alike. With an odd N the sides are not exactly balanced against a drift: A's median is one run earlier than B's.
- The programs' stdin and stdout are `/dev/null`; stderr goes to a file in memory, of which the last 5 lines are shown when
  a run fails. A program that looks at what its streams are sees no terminal.
- A run that does not exit with 0, a warm-up too, stops everything: stderr says which run, how it ended and its last lines,
  and which runs were finished; exit code 1, no comparison.
- A signal (Ctrl-C) reaches the program as under `run`. Its run is saved and not counted, the finished runs are kept and
  named, nothing is compared, and `bloodhound` ends by SIGINT.
- With a terminal on stderr, one line there follows each run. The comparison is on stdout, after one line that gives the
  order, the runs and, when the 1-minute load before the first run was half the CPUs or more, that load. `--json` adds
  `order` (a letter a recorded run), `warm_ups`, `warm_ups_compared` and `load` to `diff`'s JSON.

With several runs a side, every change `diff` prints says `ranges overlap` or `ranges apart`: whether some value lies
between the lowest and highest of both sides. This is a fact about the runs made, not a test. For two equal programs, and
runs that do not depend on each other, the ranges of one metric are apart by chance in 2 of C(2N, N) comparisons: 10 % with
N = 3, 0.8 % with N = 5, 0.001 % with N = 10. One comparison prints many metrics, functions and places, chosen because
their medians differ, so among them some are apart by chance; runs close in time are also not independent. Ranges apart
with a small N say that a difference is worth repeating, not that it is real, and ranges that overlap do not show that two
programs are alike: a difference smaller than the spread between runs is not seen. Neither says anything about other
inputs or machines.

### Which functions get a row

One rule, in `pkg/tool/parts.blood`, serves the summary, `diff` and a thread's slices. It cuts the tree of sampled stacks so that each
sample counts for exactly one function:

1. Standard library and C library functions, and functions a compiler made up (thunks, drop code), are not rows here: their time counts for the
   program's function that called them. If a stack has no such function, its innermost library function stands for it.
2. Each stack is given to its outermost function. Functions on over 95 % of the samples are *opened*: what they call takes their place.
3. The function with the most time over 10 % is opened if the parts of at least 2 % then hold at least half of what it had. Otherwise it stays.
   This repeats until none is left.
4. Parts under 2 % are not listed; their sum is.

The summary lists functions by own code (at least 0.5 %, up to 8), then parts that are not in that list. When space is short the smallest row of
either list goes first. Compiler-made functions get no row by own code; one line gives their number and share. Processes are added up by
program name.

`diff` applies the rule to the change between the medians: a function is opened if changes of what it calls, in the same direction, hold at least
half of its own. Changes within the runs' or the sampling range count as none. A function with time on one side only is not opened. Then come up to three
other functions by change of own code, library functions included.

### A thread over time

`show t1` gives the thread's totals and its life in 20 equal slices; `--from`, `--to` and `--slices` (up to 200) choose others and leave out the totals.
Without an ID they mean `t1`, the main thread. It is part of `show` because it answers a question about one ID, like a function's or a wait's page.

- Running, blocked and pushed-off time in a slice is exact. Functions are the parts of the slice by the rule above, but opened over 50 % and
  listed from 10 %, at most 3. Samples share the running time; a wait counts with its own length at the place it happened.
- `±` is the most a share can be off by sampling, in points of the slice, 95 %. Under 20 samples the line says how many there were.
- Neighbours are joined when the same function has at least half of both and both are mostly blocked or neither is (the text
  joins more, see above).
- A slice blocked for half its time or more also shows running time of the process's other threads, with their functions, and of other processes
  by program name. It states what ran at the time, not that the thread waited for it.
- Where the order of events was dropped, the slice says that it is not known.

### Page faults and resident memory

`show memory` (`memory` stands where an ID does) gives the sum of resident memory over the range in about 10 rows (20 in JSON), joined where
it stayed level, each with its change and the faults taken in it, with the function that took most; then the functions by
faults, the highest sum read with the processes holding it, and the kernel's peak of the largest single process. A function's
library and compiler-made callees count for it, as in "in parts". A library function is a row only for the stacks with no
function of the program on them (the loader's, or a copy routine whose caller was not found), and the row says so. `show fN` adds a line with the function's faults. The summary
adds one line, above 32 MB: the highest sum, when, and the function with most faults. `diff` compares the highest sum.

**What a fault is.** The first touch of a page since it was mapped, or since `madvise` or `fork` took it away; a read from
the file cache counts too. With transparent huge pages one fault can be 2 MB, so faults are not bytes. Faults taken inside
system calls (a `read` into fresh memory) are not in this event: the output says how many when the kernel's total shows they
are a noticeable part. A program that faults and ends before its ring is read loses the records; while every fault is to be
recorded, the difference from the `page_faults` counter says how many, and `counted` is then `partial`.

**Sampled faults.** Each record stands for the number of faults its event stands for. Each count of a thread on a CPU starts
from nothing, so the faults after its last record (up to 36, or 598) have none: the records fall short of the counter where
there are many short threads, and these are under-represented. A share's range is that of the sampling (the records taken as
that many fewer equal ones, the sum of weight times weight less one) and, added to it, the share of the counter's faults that
no record stands for, which could be anyone's; `show memory` says how many when over 1 %. Both periods are prime, so only a
pattern that repeats with the period would be seen at one point of it.

**Resident memory** is read from `statm` every 50 ms, further apart as the run goes on so that at most 2,048 readings are kept.
With more than 48 live processes the 32 largest are read each time and the others in turn. Shared pages are counted in each
process that holds them. A process too short to be read has no peak, never 0.

**Cost of starting a recording.** The first fault of a program waits while its files are read, some milliseconds; a burst of
many thousands of faults in that time can lose records.

### Who ended a wait

The recorder keeps the arguments and the return value of every traced `futex` call (with `--calls` of `wait4` and `waitid` too). The rule (`pkg/record/wakes.blood`) reads them in time order. A call has one row, for the last
time it was blocked: only that stop ended with the call's return.

- What the return says needs nothing else: a timeout, or a signal.
- A `futex` wait that returns 0 was woken. Every wake call that could have done it is a candidate: it was going on at the same time
  as the wait, was entered before the waiter ran again, is of a kind and bit set that meets the wait, on the same word (a requeued
  waiter: on either word), and did not return 0. A call that returns after the waiter ran is waited for. A wait has a waker only when
  all candidates are of one thread. The order of the calls is never taken as proof.
- On a word the call marks private, waits are also counted off: a wake ends no more waits than it returned, so one used up by a wait
  it alone could have ended is taken off the others. Not on a shared word, where a waiter outside the run may have been woken.
- A private word is one (process, address). A shared word is what the process has mapped there, read from `/proc/PID/maps`: the same
  file and offset in two processes are one word. When a shared wake of another process cannot be placed, shared waits it overlaps
  get no waker.
- A wait that could be `pthread_join`'s is `FUTEX_WAIT_BITSET` for any bit, not marked private, on the process's own
  memory, returning 0, with no traced wake call on the word during it. Older glibc waits for the joined thread's id, which
  names it. Later glibc (2.44 here) waits for a state in the joined thread's own block at the top of its stack: the thread
  is then the one of the process whose stack pointer, as last seen at a sample, traced call or outside read, lies within
  16 KiB below the word, 16 KiB being the smallest stack a thread may have, and which was started before the wait began.
  Its end must be recorded during the wait or up to 10 ms after it (the kernel wakes the joiner before it writes the
  record); two such threads, or one never seen, leave the wait `not seen`. This is what glibc's layout gives, not
  something the kernel states. musl's join is woken by a wake call and needs no rule.
- A `wait4` that was not traced, in a stop read from outside (so over 5 ms): without `WNOHANG`, `WUNTRACED`, `WCONTINUED`,
  `__WCLONE` or `__WNOTHREAD`, and for any child or one by number, it was woken by the first such child's end recorded during the
  stop that no earlier wait was given. Not known: a process group; another thread of the process also waiting for children during the stop (`one of several`; one
  that only polls with `WNOHANG` is not seen); records lost then; a child's end in the millisecond before the stop. Shorter waits
  have no call and no row.
- A traced `wait4` or `waitid` (`--calls`) ends with the child it returned, when the record of that child's end came before the waiter ran again. A child
  that only stopped or went on has no such record and is not said to have ended.
- `one of several`: more than one thread is left, or a bound was hit (a word with more than 256 waiters, 128 ended waits or 32 wake
  calls undecided). `not traced`: tracing was off, or records were lost or may have been (a ring found almost full), during some of
  the wait. `not seen`: all of it was traced and nothing that could have ended it was seen: the kernel (a robust lock's owner died,
  `io_uring`), a program outside the run, or a `futex2` call; or the call returned an error such as a changed value.
- A wait still going on when the run ends has no row. A lock taken without waiting makes no system call, so who holds a lock is not
  known, only who released it to a waiter. Waits in other system calls have no row.

### A pipe that closed: observed, not proved

A parent that waits for its children in `epoll_wait`, `epoll_pwait` or `epoll_pwait2` for their output to close, as a
compiler's driver does for `clang` and `ld.lld`, has no proved waker. The recorder (`pkg/record/pipes.blood`) keeps one
observation instead, "its pipe closed during the wait (not proved)", with no new kernel event and no tracepoint:

- The outside read of a wait over 5 ms gives the call and the epoll descriptor; `/proc/PID/fdinfo/EPFD` gives the
  inodes of the set's members (read again after 8 ms). Children of such a process that have exec'd are read once: the
  pipes that are their standard output and error. No other descriptor and no grandchild is looked at. `poll` and
  `select` are not covered.
- A child that ends while no other process that was read writes to its pipe, and with no child of its own alive, may
  have closed it. A wait on a set holding that pipe that was over from 0.5 ms before to 2 ms after the child's end gets
  the observation. Two such children: none.
- Rounds with a time-out: a wait whose call was not read, up to 15 ms long, is taken as one more round on the set when a
  wait read as one ended less than 100 ms before and no wait in another call came between. A guess, like the rest.

Why it proves nothing: data on another member, a time-out or a signal can end the wait just as a child ends (another
child that writes while this one ends gets the wrong child named); the end of the process is read, not the close of
the pipe; a writer that was not read may hold the pipe on. A child that ends before it is read is missed, and so is a
wait that the end of the child did not interrupt for long enough to be read. The row has `how` = `pipe closed (not
proved)`, no `woken_by`, and `events.pipe_closed_by`, the child's first thread. `show wN` and `around wN` say it in
the same words.

On `fixtures/known/pipes.c` (children in rounds, through a shell, ending early, closing early, with a grandchild, two
at once) no observation named a wrong child except in the case made for it (data from one child while another ends);
about 9 in 10 of the children's ends that could be seen got one. Some are given to the round before the one that read
the end of file, which is the same child. On edit builds of this repository run under `strace`, 22 of 22 observations named a
child whose pipe the compiler then read to its end. The reads of `/proc` on a cold build (1,100 processes) were 545 of a
set and 562 links, 44 ms under `strace`, 0.03 % of the build's CPU.

### A wait, its end, and the summary

`show wN` says after the totals how the waits of the place ended, from `wakes`: up to 5 waker places (function ID and place) with
their waits and blocked time, then `thread exit`, `child exit`, `timeout` and `signal`, one line for the waits whose end is not
known, with how many of each kind, and up to 3 locks with a count of more. A lock is `k1 jobq::QUEUE+8`, or its address and process
where it has no name. These are whole when rows were dropped. Waits that have no row are counted as not recorded, never as none.

The threads that made the calls (up to 3, the rest counted) and the programs whose exit was waited for come from `events`, which name
the waker's function and not its place: where one function has several places, its threads are given for all of them together.
Threads and programs are left out, and the reason said, when events or their ends were dropped or there are too many to read.

A place in another call (`epoll_pwait2`, `nanosleep`, `read`) gets one line: who ended waits in that call is not recorded. A run
without rows for a `futex`, `wait4` or `waitid` place says `how it ended: not recorded`.

`around wN` takes the longest wait of the place and says first how it ended: the thread, the time of its call, the function and
place, and the lock; or the exit, timeout or signal; or why it is not known (`one of several`, `not traced`, `not seen`, not
recorded). The place is given when the rows with that function and lock name one place only. Where a thread is named, its states
from the start of the wait to its call (or exit) follow, as shares of that time: running, blocked and pushed off the CPU are exact,
the functions are the innermost ones of up to 3 counts of samples, and the places it blocked at are up to 3. Its line comes right
after the waiting thread's. `around` takes a wait ID only: no thread and time.

The summary adds to a listed wait `ended from f7 jobq::push 96 %` when the ends of at least half of its time are known (not `one
of several`, `not traced` or `not seen`) and one function's calls woke at least half of that known time; the share is of the wait's
whole time. The addition is the first thing given up after long names when the summary is too long. `not recorded` then names
wake-ups in other calls and uncontended locks; for a run with no rows it says wake-ups.

That a thread woke a wait is said only for `how` = `thread`. A lock taken without waiting is not seen, so nothing here says who
had a lock at a given time.

### The chain of waits behind the end of a run

`show chain` walks back from the end of the main thread through who woke whom, across threads and processes, to `--from`
(the start); `--to` moves the end, which is always on `t1`. At each moment the chain is on one thread, so its states add
up to the length of the range. Other threads may have run at the same time, and shortening a piece on the chain can make
another chain the longest.

The rule (`pkg/store/chain.blood`), at thread X and time T:

- X ran or was pushed off the CPU back to the end of its last blocked stop before T.
- That stop, by how it ended: woken by a thread: from the call to X running is "waking up", and the chain goes on with
  the waker at the time of its call. A thread's exit: the same, with that thread. A child's exit: the same, with the
  thread of the child that ended last. A timeout, or a stop in `nanosleep` or `clock_nanosleep` where the call is
  known: a timer, on X. Anything else (a signal, one of several, not traced, not seen, or a call for which who ends it
  is not recorded, such as `read` or `epoll_wait`): **not known**, on X, and the chain goes on with X before the stop.
  A waker is never guessed.
- **A step that is not proved.** Where the walk would stay on X at a wait with the observation "its pipe closed during
  the wait", a second walk goes on into that child, from its end. It only fills time that the first walk says is not
  known; what the first knows stays as it is, so the proved share is what it is without this. Every piece the second
  walk adds, and everything before it in time reached only through it, is marked `not proved` (in JSON `not_proved`,
  and `observed` on the step). The text then gives three shares of the whole, proved, not proved and not known, names the
  children gone into, and marks the functions, stretches and unknown waits that are not proved.
- At X's beginning it goes on with the thread that made X; the wait for X's first CPU is "starting", counted with pushed
  off. A thread whose creator is not recorded ends the walk: the rest is not known.
- Where events were dropped or cannot be read, the walk starts later and says so.

It reads the event blocks once, latest end first, holding the events of the blocks whose times overlap (normally one
block, about 25,000 events), one interval for each thread, the rows of `wakes` (8 MiB on disk at most), up to 10,000
pieces and 200,000 intervals of unknown waits. A second reading, block by block, says what ran during the three largest
groups of unknown waits.

The text (at most 3,000 bytes; more only for over 20 rows) gives the time by state, the running time on the chain by
function (the parts rule; ± from sampling) with the program that had most of it, the places where the chain could not go
on with what ran meanwhile, and the chain over time: about 20 rows (`--slices` up to 200), each with its thread and its
largest function or wait. A stretch on one thread of a 40th of the range or more is its own row before neighbours are
joined. `--json` has all pieces, the latest 10,000 when there are more. Limits: time of a waker blocked in a call that
is not recorded stays on the waiter; lost switch records make a wait count as running (the text says when records were
lost); a run of an older version has no creators, so its chain ends at the first thread's beginning it meets.
### Call sites

`show fN` lists where samples passed into and out of the function, one row for each call site: samples, the function on the far side,
the file and line of the call in the calling function, `inlined` when the callee's code was put into the caller's, and `in a loop`.
The lines are kept in `totals.db`. `in a loop` is read from the binary when `show` runs, only if the file is still the recorded one (size,
time and build ID); otherwise nothing is said about loops and one line says the binary is gone or changed. It means: in the calling
function, the call lies between the target of a backward jump and that jump, and execution can come from the call back to it (so
out-of-line code that jumps back does not count; an indirect jump in between counts as able to). For an inlined callee, the callee's own
backward jumps do not count.

### Code

`show fN --code` lists the function's instructions with the samples on each, call targets named, jumps with their target as an offset,
and the source line where it changes. With a precise sampler the address is the sampled instruction itself; the sampler is named.
Samples include those in code inlined into the function. For an inlined function, only its instructions within the function that got
the most samples of it are shown, and the listing says so. Instructions without samples (in the text: with one at most) that are not calls, jumps or jump targets are
left out and counted; when that is still too long, those with the most samples are kept, with the calls and the backward jumps of loops
that hold a tenth of the samples or more.
- No output names a cause, judges a number or suggests a command.
- Names, paths and text from the target are printed with control characters escaped.