# Profiler stage A: results

Four risk tests from section 13 of [profiler-spec.md](profiler-spec.md), run on 2026-12-28 with throwaway programs in Blood
(not in this repository). Machine: AMD Zen 4, 8 cores, 16 threads, Linux 7.4, ordinary user, no admin helper.

| Test | Result | Against the target |
|---|---|---|
| A1 Live cost | CPU samples only: **+1.3%** on `blood check`. With waits traced: **+4.3%** | Samples miss 1% narrowly. Waits pass 5%. Disk passes with futex traced (213 MB an hour), fails without (281). Memory for stored data was not measured on its own |
| A2 Exact stacks at waits | **99.95%** of blocked time, no records lost, +4.3% CPU | Passes on `blood check`. Programs that mostly switch threads cost 9 to 19% |
| A3 Storage | Every query under 100 ms on an hour of data | Queries pass. A single SQLite file is costly to write during a run; two files are cheap |
| A4 Agents | Right cause in 33 of 36 trials, 11 of 12 cases, no false alarms | Accuracy passes over all cases, and misses narrowly on planted problems alone (8 of 9). Output size fails: about 2 in 3 trials stayed within 2,000 tokens |

## How it was timed

Variants took turns within each round, on a machine with no other work of ours (load 2 to 5, partly the test itself). Figures are
medians. CPU counts the target and the recorder. `blood check` ran cold with its cache in memory, to remove disk noise. The untraced
runs themselves varied by about 2%, so differences under about 0.5 points mean little.

## A1 and A2: live cost and waits

The recorder reads the kernel's records, merges them in time order, builds the stack tree and writes a compressed log during the run.
"Outside reads" are new: when a thread has been blocked for 5 ms, the recorder reads its stack from outside, without stopping it.

`blood check` of one package, 11 rounds, 31 s of CPU in 8 s:

| Recorded | Added CPU | Blocked time with an exact stack | Disk per hour | Most records lost in a run |
|---|---|---|---|---|
| CPU samples | +1.3% | none | 132 MB | 0 |
| + thread stops, outside reads | +2.1% | 94.1% | 281 MB | 0 |
| + `futex` traced | **+4.3%** | **99.95%** | 213 MB | 0 |
| 14 blocking calls traced, no outside reads (earlier, 9 rounds) | +12.1% | 99.9% | 208 MB | 2,990 |

Sampling 500 times a second instead of 1,000 cost +0.9% (9 rounds).

Other programs, 9 rounds:

| Program | Stops + outside reads | + `futex` traced |
|---|---|---|
| Fixed parallel work, two programs | -0.4%, +0.2% | -0.4%, +0.3% |
| Single thread, two programs | +0.8%, +0.9% | +1.2%, +0.7% |
| 1.8 million small reads | +0.4% | +3.5% |
| Job queue, many short waits | +1.4% | **+9.5%** |
| Channel pipeline, over 100,000 switches a second | +2.5% | **+18.7%** |

- **Outside reads do not see short waits.** They gave an exact stack for 0% of blocked time in the job queue and 37% in the pipeline.
- **The two ways of getting a stack agree.** On 35,009 waits seen by both, in 24 runs, none differed. The first comparison found an
  error in our unwind table for traced calls, since fixed.
- **Time adds up (P1).** Running, blocked and pushed-off time matched the kernel's own CPU total within 0.13%.
- **Losses** of up to 8,251 records in a run came from waking the reader too late. After waking it at a quarter of the buffer and copying
  less stack, 35 runs lost none.
- **Finish (P6):** the log was complete at most 2.1 ms after exit. Writing totals takes about 25 ms more in the storage test. The two
  have not been run together, and names and lines are not included.
- **Memory (P5):** 17 to 19 MB for the whole recorder, buffers and program included. The part that counts towards the 16 MB target was
  not measured alone.
- **Heavy switchers exceed the disk average:** 0.9 to 2.1 GB an hour at their rate. The reduction steps in section 6 were not built.
- **The cost limiter is not good enough.** Set to 3%, it held for the small-reads program but `blood check` with 14 calls still cost
  +12.5%.

### New problem: short threads are not sampled

Each new thread starts with a full sampling period, so a thread that ends sooner is never sampled. A test spent 1 second of CPU in
threads of a fixed length, which should give roughly 900 samples:

| Thread length | Samples, fixed period |
|---|---|
| 0.5 ms | 1 |
| 1.5 ms | 219 |
| 10 ms | 722 |
| 100 ms | 880 |

`perf` with its adaptive rate does collect samples there, but they favour the start of each thread: with 0.5 ms threads it gave 87% to a
function whose true share was about 70%. All methods were within 2 points at 20 ms. No accurate method for an ordinary user was found. Each
thread's CPU time is known exactly, so the report can at least say how much of it was not sampled.

## A3: storage

A synthetic hour (50 million events, about 252 MB), 7 rounds, written with `pkg/bsqlite`:

| Layout | Writing the hour | Longest stall | Final step |
|---|---|---|---|
| One file, WAL journal | 10.4 s | 199 ms | 202 ms |
| One file, delete journal | 1.5 s | 0.5 ms | 24 ms |
| **Log file and a SQLite totals file** | **0.13 s** | **0.1 ms** | **26 ms** |
| The same, merged into one file at the end | 0.13 s | 0.1 ms | 1,152 ms |

Totals queries took 2 to 13 ms. A one-second window of events took 18 ms with two files and 36 ms with one, and 32 to 46 ms when
returning rows. `pkg/bsqlite` has no `ATTACH`, temporary tables or recursive queries, so the tool must load the events a query needs itself.
The delete journal is a workable single-file choice.

## A4: agents

12 programs in C, Rust and Blood, each in builds A and B. Nine had a planted problem and three had no change. Fresh Sonnet agents (medium
effort) got a mock of the commands, filled from real recordings made with `futex` traced, and a 1.9 KB skill. Others got `perf`
recordings of the same programs and a short `perf` guide. All got the same question and could not see the source. Each case ran three times.
The AI agent that ran the tests graded the answers against the planted cause, not blind. Tokens are estimated as characters divided by 3.

| Round 2 | Mock | `perf` |
|---|---|---|
| Right cause | 33 of 36 | 33 of 36 (one is borderline) |
| False alarms | 0 of 9 | 0 of 9 |
| Commands, median (most) | 2 (4) | 6 (15) |
| At most 3 commands | 35 of 36 | 0 of 36 |
| Tokens read, median (most) | 1,249 (3,340) | 3,500 (15,932) |
| At most 2,000 tokens | 24 of 36 | 10 of 36 |
| Right, 3 commands and 2,000 tokens together | 21 of 36 | 0 of 36 |

- Round 1 had two faults in the test: `a; b` was refused, and answers were forced after 9 commands. There the mock had 33 right with a median
  of 5 commands, and `perf` 28 with 9. Round 2 fixed both and let `show` take several runs and IDs. It used the same cases.
- **With enough commands, `perf` agents were as accurate.** What the mock saved was about two thirds of the commands and output.
- **All three misses are one case**, a cache that never hits. Agents named the slow function but guessed that it got longer lists, not that
  it was called more often. Nothing recorded counts calls. `perf` agents missed it three times too.
- Agents separated measured facts from guesses in nearly every answer.
- The mock summary stayed under 2 KB in all cases, and `diff` ran from 2.3 to 3.8 KB. `diff` followed by a `show` of several runs and IDs is
  what passes 2,000 tokens.
- Not tested: other models, larger programs, open questions without an A and a B, and the cheaper mode without `futex` traced. The lock
  case and the pipeline case relied on it.

## What this changes in the design

1. Trace `futex` only, and read long waits from outside. Do not trace all blocking calls by default.
2. Two files per run in one directory: the ordered log, and SQLite totals.
3. Reset the stack table when it fills and write its nodes and totals out, so nothing is folded away.
4. Split running time into program code and kernel, and give sample shares of program code only.
5. Say how much CPU time was in threads too short to sample.
6. Let `show` take several runs and IDs, and shorten `diff`.
7. Read and write totals come free from the kernel at exit. Other syscalls are not counted by default.

## Not known

- How to sample short threads fairly, and how to record how often a function is called.
- Whether the numbers for `futex` can be found on other kernels. Closing the probes used to find them takes about 45 s in the
  background, and other users of kernel tracing wait during that time.
- Whether a real one-hour run stays within memory and disk. The hour in A3 was synthetic.
- Intel, virtual machines, and programs without frame pointers.