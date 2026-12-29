# bh_record

The live recorder (docs/profiler-design.md). Starts the program held, opens the kernel events on it, releases it,
merges the rings in time order and writes the run through `bh_runlog`.

## API

    bh_record.record(Options { home, calls, full, check }, args) -> Outcome    fails { NotStarted }

It fails only when the program cannot be started. When it cannot be recorded it runs all the same and `problem`
says why; `dir` is then "". The caller provides `bh_sys.Sys.Live`, `bh_sys.Raw`, `bh_sys.Child`,
`bh_traceid.Probe.Live`, `std.os.Libc` and the host.

## Files

| File | Holds |
|---|---|
| `record.blood` | The run: start, loop, end |
| `core.blood` | The state machine: records in time order to threads, stops, calls, events. No I/O |
| `stacks.blood`, `threads.blood`, `procs.blood`, `gaps.blood`, `block.blood` | Its parts |
| `attrs.blood`, `session.blood`, `rings.blood` | Events, rings, time order across rings |
| `attach.blood` | Opening the calls' events on running threads (without `--full` or `--calls`) |
| `frames.blood`, `deep.blood` | Whether a program keeps frame pointers; callers from copies of the stack |
| `leaf.blood` | Callers that the frame pointer chain skips |
| `wakes.blood`, `ends.blood`, `places.blood` | Who ended each wait (no I/O); its rows, sums and locks; where a shared word is |
| `pipes.blood` | Waits in epoll during which a child's pipe closed: observed, not proved |
| `decode.blood`, `wrappers.blood` | Records to calls on the state machine; frames libc's walk skips |
| `names.blood`, `outside.blood` | `/proc` of a program just exec'd; stacks read from outside |
| `limit.blood`, `disk.blood`, `govern.blood` | Cost and disk budgets, the estimate that is reported, and the reductions |
| `sink.blood` | State machine to `bh_runlog.Writer` |
| `allocs.blood`, `image.blood`, `windows.blood` | `--allocs`: breakpoints in windows; where the allocator is; how long a window is (docs/profiler-design.md, "Allocations") |

## Calls opened during the run

The rule is in docs/profiler-design.md, "Locks, opened late". `record.blood` asks `late_pays` at each check, then runs one
`Late.pass` a few ms apart, so that the rings are drained between passes. Coverage is judged from each thread's creator
and start time in `Core`; the events are enabled only after a pass that opened nothing. From then on `Core` drops second
records (`doubled_enter`, `doubled_leave`), and `limit.blood` measures and windows the calls as usual.

## Tracing in windows

`limit.blood` decides and `govern.blood` applies it; the rule is in docs/profiler-design.md, Cost limit. `gaps.blood` keeps up to
4,096 times without tracing apart from each other, so that a call entered in one window is not believed past the next gap; with
more, everything before the oldest dropped one is distrusted. A wait is taken for traced only when its entry was seen and no gap
lies between the entry and the block.

## Bursts of calls

In a burst merging takes longer than a ring of calls has room for, so the rings are emptied again every 128 records
merged, while under 96 MiB is held for merging. A stage at least doubles when it grows and is compacted only when what
was taken is the larger part, so a burst moves each byte a bounded number of times.

## Page faults and resident memory

One page fault event on each CPU, with period 37; with `--full` also one for every fault and one with period 599, all
into a ring of 64 pages of their own. A
switch is by enable and disable, which reaches the copies threads inherited; a new period would not. The sample type has no
`PERF_SAMPLE_PERIOD`: with it the kernel overflows at every fault whatever the period. The weight of a record follows from
which event wrote it. A merge that takes over 0.5 ms empties the rings again, because
the first fault of a program waits for its files to be read. `memory.blood` reads `statm` from the loop.

## Who ended a wait

The rule is in docs/profiler-design.md and in `wakes.blood`, which holds only calls that are going on and waits that are undecided,
each with a bound. Undecided waits are settled before a stack table's epoch ends and at the end of the run. A ring found within one
record of full counts as a possible loss: the kernel states a loss only with the next record it can write.

## Programs without frame pointers

Judged from the unwind tables before the events are opened: `main` keeps none, or more than 10 % of a sample of
the functions of the program and its own libraries has none. The runtime libraries are left out; what cannot be
told counts as keeping them.

Then each CPU sample carries rbp, rsp, rip and 8 KB of the stack, and each traced call 1 KB, and the callers are
read with the unwind tables of the mapped files (`bh_remote`'s table cache).

- A walk that leaves the copy takes the rest from the thread's last stack read whole, when that has the same
  return address at the same place and the next one where this walk expects it. This is not a proof, so such a
  stack never makes a wait exact: the wait is read from outside, or gets the last sample. `Final.counters` holds
  `joined_stacks` (samples completed this way) and `cut_stacks` (samples left cut); `partial_stacks` counts
  traced calls not read whole from the copy.
- The way of reading is fixed for the run. A later program without frame pointers in a run that follows them is
  named in a `frame_pointers_only` reduction.

## Callers the frame pointer chain skips

A function with no frame set up (a small leaf in code built without leaf frame pointers, any function in its first
and last instructions, a linkage table entry) leaves rbp at its caller's frame, so the kernel's chain misses the
caller. Each CPU sample also carries rbp, rsp, rip and 64 bytes of the stack. Where the unwind row of the
interrupted instruction finds the frame from rsp, the return address is read from the copy and put into the chain,
if the chain does not have it already, and the same is done for the frame above, up to 8. It is used only when it
lies in mapped code right after a call. A saved rbp that no longer equals the register ends the chain there.

A sample is taken a few instructions before the interrupt whose chain this is. A function that was called in
between is dropped from the chain. A function that returned in between is put back under the interrupted one, or
under one above it, only where that one's code calls it directly (for the interrupted one also through the linkage
table, or by an indirect call just before it). Where none does, and the sampled function has no jump out of it, the chain belongs to another moment: the sample keeps its
own address and no callers, and is counted.

What depends on the mapped files alone is kept from one sample to the next, in fixed room (`cache.blood`): the unwind
rule of an address, whether a call before a return address can have led to a function, where a function calls
another, whether it may jump out. The same files are mapped by every process of a build, so this serves all of them.

A traced call made by the program's own code is treated the same way, from its 64 bytes of stack; libc's and the
loader's frames are read by `wrappers.blood`.

`Final.counters` holds `callers_unproved`: samples and traced calls whose chain was left as it was because no
unwind row is known, the return address is past the copy, what is there does not follow a call, or the sampled
function had returned and no call of it is found. Such a traced
call is not exact. Every measured first frame needed 8 or 16 bytes.

## What differs from a plain reading of the design

- The kernel refuses trace event filters to an ordinary user (EACCES), so every `futex` call is traced, wake-ups
  included.
- The sample rate is halved by sampling part of the time, in 50 ms windows picked at random, with each sample's
  weight doubled. Changing an event's period does not reach the copies that threads inherited.
- A traced wait needs a whole stack: when the copied 64 bytes do not reach past libc's frames, the wait falls
  back to an outside read or the last sample.
- When the kernel throttles a traced call (it does so to any event past
  `kernel.perf_event_max_sample_rate` / HZ a tick, a limit it lowers itself on a busy machine) the calls are
  missed without a lost record. That time is taken out of `traced_ns` and stated in a `calls_partial` reduction.
- `Final.counters` also holds `stored_bytes` (memory held for stored data) and `left_running`. A multiplexed
  counter is left out and named in a `counters_multiplexed` reduction.

## Known limits

- Without frame pointers a call's record is about 1.2 KB. A program making 500,000 traced calls a second loses
  some records (stated as lost), and a call deeper than 1 KB of stack is partial.
- A frame larger than the copy cuts every stack below it.
- By default a thread inherits, for each CPU, the events of switches, exec names, samples and one of page faults, and
  the counters; once the calls are opened, two of `futex` more, about 7 us each against about 1 us for the others,
  enabled or not. With `--full` those from the start and two more page fault events. The limits do not count it, since
  closing windows does not give it back; the reported estimate does.
- A wait that began before the calls were opened has no `how`, and a `pthread_join` or `wait4` under 5 ms no call.
- Exact counters are reprogrammed at switches: a program that mostly switches threads pays for them.
- The thread and process lists grow with the run; past a few tens of thousands of threads stored data passes 16 MB.
- A program that ends within about a millisecond of `exec` may have no arguments recorded.

## Checks

`blood test pkg/record` (the state machine, limiter, disk rules and caller finding on made-up data) and
`scripts/test.d/record.sh` (the programs of `fixtures/known` through `bh_record_tool`).
