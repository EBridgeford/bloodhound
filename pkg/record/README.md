# bh_record

The live recorder (docs/profiler-design.md). Starts the program held, opens the kernel events on it, releases it,
merges the rings in time order and writes the run through `bh_runlog`.

## API

    bh_record.record(Options { home, calls, check }, args) -> Outcome    fails { NotStarted }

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
| `decode.blood`, `wrappers.blood` | Records to calls on the state machine; frames libc's walk skips |
| `names.blood`, `outside.blood` | `/proc` of a program just exec'd; stacks read from outside |
| `limit.blood`, `disk.blood`, `govern.blood` | Cost and disk budgets, and the reductions |
| `sink.blood` | State machine to `bh_runlog.Writer` |

## What differs from a plain reading of the design

- The kernel refuses trace event filters to an ordinary user (EACCES), so every `futex` call is traced, wake-ups
  included.
- The sample rate is halved by sampling part of the time, in 50 ms windows picked at random, with each sample's
  weight doubled. Changing an event's period does not reach the copies that threads inherited.
- A traced wait needs a whole stack: when the copied 64 bytes do not reach past libc's frames, the wait falls
  back to an outside read or the last sample.
- `Final.counters` also holds `stored_bytes` (memory held for stored data) and `left_running`. A multiplexed
  counter is left out and named in a `counters_multiplexed` reduction.

## Known limits

- Each thread inherits about five events for each CPU, and five counters. On 16 CPUs a program that makes
  threads pays for that on each one (measured: about 0.4 ms of CPU a thread).
- Exact counters are reprogrammed at switches: a program that mostly switches threads pays for them.
- The thread and process lists grow with the run; past a few tens of thousands of threads stored data passes 16 MB.
- A program that ends within about a millisecond of `exec` may have no arguments recorded.

## Checks

`blood test pkg/record` (the state machine, limiter and disk rules on made-up records) and
`scripts/test.d/record.sh` (the programs of `fixtures/known` through `bh_record_tool`).
