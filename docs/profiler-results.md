# Profiler results

Stage B: the profiler as built, measured against the targets in section 3 of [profiler-spec.md](profiler-spec.md). Machine: AMD
Zen 4, 8 cores, 16 threads, Linux 7.4, ordinary user (`perf_event_paranoid` 2), no admin helper. December 2026. Nothing was tried on
Intel, on another kernel or in a virtual machine.

| # | Target | Result | |
|---|---|---|---|
| P1 | Running + pushed off + blocked = lifetime, 1% | 0.000% off on every thread checked. Until stage D, a thread left running after the program's end could be 50 to 120 µs over (5 of 160 recordings of a 3 ms one; none of 160 since). Running time of busy threads against their own clock: within 0.6%, but 1.2% low over a run of 2,000 short threads and 6% low over 1,000 short processes | Pass; **misses for threads and processes under about 10 ms** |
| P2 | Shares within 2 points | Within 2 points on the programs that split work, recurse, or lack frame pointers, lines or symbols. `tiny` is 8 points off, short threads 3, short processes 17 | **Miss on three programs** |
| P3 | Every stop once, in order | 160 of 160 stops of known length, start within 0.03 ms, length within 0.15 ms | Pass |
| P4 | At most 1% for samples, 5% with waits | Samples 1.2%, with waits 1.4% on a 10 s program (3.1% in the first run after a boot, see Cost). Programs of about 1 to 6 s: 1.3 to 4.6% with waits, one at 5.7%. The Blood compiler, cold: 4.7% | Samples **miss narrowly**; waits pass but for the kinds of program below. Short programs with many threads **miss**: a compiler's edit build +9.9% (+18.6% with `--full`), see "After stage F" |
| P5 | 16 MB for stored data; 250 MB an hour after the first 250 | One hour, 20,915 threads: memory 48 MB in all, 27 MB more than at the start, flat after half an hour. Disk 483 MB while recording, 505 MB with the totals; the allowance is 498 | **Memory misses as measured from outside; disk misses by 1%** |
| P6 | Report 100 ms after a 10 s run | 75 ms, start-up included (62 in an earlier session). At most 96 ms over 31 programs. 0.3 s after a cold compiler build of 19 processes, 3.3 s after the hour | Pass |
| P7 | Exact or sampled, losses shown | Every reduction and loss tested is shown. Two silent ones were found by the hour and by agents, and fixed | Pass, as far as tested |
| P8 | Target unchanged | Output, exit code and signals pass through; SIGKILL of the profiler, a full disk and a target that aborts are tested | Pass |
| P9 | No setup | `bloodhound run PROGRAM ARGS` | Pass |
| P10 | Questions under 100 ms | 2 to 9 ms on a 10 s run; summary of the hour 33 ms. `diff` of two hour-long runs 200 ms; `events` of a whole long run needs a time range | Pass but for those |
| P11 | 9 of 10 right, 3 commands, 2,000 tokens | 65 of 66 right, no false alarm in 12. Within 3 commands: 51. Within 2,000 tokens: 32 (median 2,006) | Accuracy passes; **tokens miss** |

## Cost

Whole CPU time of everything started (program, recorder, report) against the program alone. Medians of 9 runs, ways taken in turn.

| Program | Alone | Samples only | `bloodhound run` | After exit and before start |
|---|---|---|---|---|
| split-c, 10 s | 10.2 s | +1.2% | +1.4% | 75 ms |
| 22 agent programs, 0.8 to 5.7 s of CPU | | +1.0 to 3.4% | +1.3 to 4.6%, thermal +5.7% | 20 to 96 ms |
| memory | 3.3 s | +2.2% | +2.6% | 84 ms |
| 2,000 short threads | 12.6 s | +1.8% | +5.6% | 95 ms |
| 1,000 short processes | 1.9 s | +6.3% | +19.4% | 36 ms |
| io: many small calls | 0.3 s | +4.6% | +12.6% | 23 ms |
| pingpong: two threads passing messages | 0.1 s | +130% | +198% | 24 ms |

**The first run costs more.** The table keeps the profiler's own caches from run to run, as a user has them. With an empty `$BLOODHOUND_HOME`, or after a boot,
the kernel's numbers for the traced calls have to be found first: about 175 ms of CPU and 150 ms of wall time, once. Measured in one session on split-c, 10 s,
7 rounds: +1.42% with the caches, +3.1% with an empty home, the same for the tools of stages B and C.

About 25 to 35 ms of CPU is spent once for each run, which is most of the cost of a program of one second.
The compiler building this repository cold, five pairs: 40.1 s of CPU against 38.3 (+4.7%), 9.85 s of wall time against 9.50 (+3.7%).

**The limiter cannot hold 5%** for programs that mostly switch threads (pingpong, and thermal with 17,000 stops a second), start many
short threads or processes, or are short and make many small calls. Thread stops are never given up, and with tracing off most of the cost
of such programs stays. **Short programs with many threads or processes miss P4**: a
compiler's edit build (2.05 s of CPU, 55 threads, 23 processes) costs 9.9% of CPU (12.6% at stage D, 21.5% at stage F), 500 short processes 53%, 5,000 short threads 15%.

## Recording cost, estimated

CPU added by `bloodhound run`, all processes, against the estimate the summary gives. Medians of interleaved runs on a quiet machine (10 for
the edit build, 5 for the others). "Before" is the estimate without the price of inherited events, switches' events, processes, execs and the
finish; the recorder's work on the target is the same in both.

| Program | Alone | Added, measured | Estimate before | Estimate | Estimate / measured |
|---|---|---|---|---|---|
| Compiler, edit build | 2.19 s | 0.48 to 0.53 s (22 to 24%) | 212 ms | 319 ms | **0.60** |
| 5,000 short threads | 31.5 s | 4.76 s (15%) | 1,013 ms | 4,406 ms | 0.93 |
| 500 short processes | 0.97 s | 517 ms (53%) | 87 ms | 510 ms | 0.99 |
| 300 times `env true` | 0.97 s | 622 ms (64%) | 209 ms | 654 ms | 1.05 |
| pingpong 200000 | 1.06 s | 2.2 s (207%) | 406 ms | 2,018 ms | 0.92 |
| tree | 0.70 s | 42 ms (6%) | 18 ms | 39 ms | 0.93 |
| one thread, 1 s | 0.98 s | 39 ms (4%) | 30 ms | 44 ms | 1.13 |
| split-c 8 | 3.48 s | 57 ms (1.6%) | 54 ms | 75 ms | 1.3 |
| phases steady | 11.9 s | 165 ms (1.4%) | 489 ms | 497 ms | 3.0 |

- **The edit build is not within a quarter.** Known and not priced: the recorder spends 50 to 60 ms after its own time is taken on this
  program, against 15 ms priced (2,400 stacks to name, where the others have under 220). The rest, about 100 ms in the compiler itself, is not
  explained.
- **`phases steady` is estimated three times too high**, as before; its cost is under 3%.
- The program sizes the prices were fitted on are the ones in the table: the fit is not tested on other programs or machines.

## Known answers

`scripts/known/check.py all`: all but 10 of 483 checks held, the 10 being in tiny and shorts:

- **tiny**: one tight chain of multiplies. AMD's precise sampler in cycle mode gives the function 17% where instruction latency says 25%.
- **shorts**: threads and processes under about 10 ms. The first sample comes after 1 ms of a thread, so what runs late in it is favoured. The
  kernel's work to remove the profiler's events after each exit is not in the thread's time.
- **leaf**, fixed since: about 1 sample in 40,000 had a caller that did not call it. Its address and its registers were of different moments. The
  caller is now kept only if its call can have led to the sampled function: 102 runs of the check without one.

## Agents

22 programs in C, Rust and Blood, each in builds A and B, 18 with a planted cause and 4 without. Fresh Sonnet agents (medium effort) were asked
whether B is slower and why, without the source. Three trials a case. Answers were graded blind to the tool by another model (Opus),
three votes each. Tokens are characters divided by 3. Harness: [scripts/agent-test](../scripts/agent-test/README.md).

| | bloodhound | `perf` |
|---|---|---|
| **Round 1**, 14 cases: right | 32 of 42 | 39 of 42 |
| **Round 2**, 22 cases: right | 65 of 66 | 63 of 66 |
| of these, 8 cases first used in round 2 | 24 of 24 | 21 of 24 |
| False alarms, round 2 | 0 of 12 | 0 of 12 |
| Commands, median (most) | 2 (8) | 4 (15) |
| Tokens read, median (most) | 2,006 (6,393) | 3,745 (14,357) |
| Right within 3 commands and 2,000 tokens | 32 of 66 | 15 of 66 |

Round 1 showed what was missing: callers of small functions were wrong, and nothing showed that a call sits in a loop. Both were fixed (call
sites, `show --code`). One "no change" case was really 1.8% slower and was corrected. So round 2 is not a fair test on the 14 old cases;
the 8 new ones were written by an agent that did not work on the tool and were not looked at before the trials. The one miss in round 2
is a wait of 2 ms whose place is not recorded: waits under 5 ms outside `futex` have only the last sample before them, unless `--calls` is given.
The recorder and storage changed after round 2 (limiter, long runs); the trials were not repeated.

## Stage D: large programs

The summary cuts time with callees into parts, `show t1` gives a thread over time, and `diff` opens the functions that hold a change
([profiler-design.md](profiler-design.md)). "Old" is the tool of commit 28a2977.

**The compiler, the question of [profiler-compiler-loop.md](profiler-compiler-loop.md) again**, on new recordings:

| Question | Then | Now |
|---|---|---|
| What holds up a cold build? | SQL on `processes`, and 30 lines of Python over `events` and `stacks` | `show r7 t1`: from 11.8 to 39.4 s the main thread waits in `emit_run_batch_leased` while 562 `clang` processes run |
| Where does the time after an edit go? | SQL on `cpu`, and the script | `show r1`, `show r1 t1`: buffer facts of the whole program from about 0.84 to 1.33 s, then `clang`, then the linker |
| What did the change do? | `diff` named five wrappers; a query by name | `diff`: `emit_buf_clean_range` and `emit_buf_decode_all` come first, from 391 and 367 ms to none |

**Blind agents, old and new tool on the same recordings.** Sonnet, medium effort; Opus grades without knowing the tool, three votes, all 86 unanimous.
Large: five new programs of 311,000 to 1.9 million lines that were not seen while the rules were made, and two compiler cases (after an edit; what a cold build waits
for), 3 trials each. The rules were made on other recordings of that same compiler, so those two are not unseen. Small: the 22 programs above, one trial each.

| | Large, old | Large, new | Small, old | Small, new |
|---|---|---|---|---|
| Right | 21 of 21 | 21 of 21 | 21 of 22 | 21 of 22 |
| Commands, median (most) | 4 (6) | 3 (7) | 3 (7) | 3 (8) |
| Tokens read, median (most) | 3,633 (7,123) | 3,808 (11,110) | 3,084 (6,761) | 3,000 (7,601) |
| Within 3 commands | 8 | 13 | 15 | 12 |
| Within 2,000 tokens | 6 | 2 | 6 | 5 |

- **Accuracy did not change**: the old tool already gave the facts to an agent that wrote SQL.
- **"What is the build waiting for" got shorter**: 2 commands and no SQL, against 4 to 6 commands with SQL in every trial.
- **Tokens miss the target of 2,000 on both, and are not lower.** After the edit of the compiler agents read 8,500 to 11,100 tokens against 6,300 to 7,100: they open the
  pages of the functions that `diff` now names, and the timelines of both builds.
- The one wrong answer, `thermal`, is the recordings' fault: they were made on a busy machine, and there build B was the faster one.

**Cost**, old and new in turn on a quiet machine: split-c 10 s +3.2% and +3.1% of CPU (empty home each time, see Cost); the compiler, cold, 4 rounds, +3.4% [2.4-4.4] and +4.6% [2.4-5.1]. The
recorder is the same but for the fix of P1. The report after a cold compiler build takes 386 ms against 349, showing it again 47 ms against 21, and `totals.db` has 10.1 MB against 8.3.

Known defects: some long C++ names stay undecoded (parameter packs that are empty); `diff` can show `futex` counts falling to 0 when one side counted them for a small part of
the run, and the note that says so can be cut for space; much of a program with very flat time is still "in parts under 2%" (about half, for the compiler).
Not repeated: the hour-long run. Its disk result is now a little worse if anything, since `totals.db` grew.

## Stage F: locks and wake-ups, chain of waits, memory, repeated runs

"Old" is the tool after stage D (8465733). Compiler builds: Blood 0.0.26 with `BLOOD_JOBS=8`. Quiet machine, ways taken in turn, CPU of everything started.

**Cost**, added CPU, median of the paired differences [range]:

| Work | Old | New |
|---|---|---|
| split-c, 10 s; 7 rounds | +1.49% [1.35-1.60] | +1.76% [1.73-1.90] |
| Compiler, cold, 167 s of CPU; 6 rounds | +5.6% [4.6-6.1] | +5.6% [5.2-6.6] |
| the same, 9 rounds, an hour or more earlier, before the last change to page faults | +5.2% [4.2-7.5] | +4.8% [4.3-6.0] |
| Compiler, edit, 2.0 s of CPU; 10 rounds | +14.0% [11.7-14.8] | **+22.1%** [18.2-26.0] |

The cold build is at the limit of 5% (P4), old and new alike. **The edit build misses it by far, and stage F added about 8 points.** Most of the cost there
is the kernel's work for traced calls and for events inherited by each new thread, and the recorder's reading. No simple saving was found.

**Agents**, blind, graded by three votes; both versions recorded and asked in the same session:

| | New cases, old | New cases, new | Large, old | Large, new | Small, old | Small, new |
|---|---|---|---|---|---|---|
| Right | 17 of 21 | 20 of 21 | 15 of 15 | 15 of 15 | 20 of 22 | 22 of 22 |
| Commands, median | 4 | 3 | 3 | 3 | 2.5 | 3 |
| Tokens read, median | 4,301 | 3,910 | 3,587 | 3,514 | 2,204 | 2,510 |

- No false alarm in 7 trials of cases without a change, old or new. **Tokens still miss the target of 2,000.**
- New cases (`fixtures/agents-waits`): 7 cases, 3 trials each. The gain is in `marten` (allocations: 1 of 3, now 3 of 3) and `sorrel` (memory growth: 1 of 3, now
  2 of 3). The cases about locks and chains were answered by the old version as well, 12 of 12; `tansy` now takes half the tokens, `lupin` nearly twice.
- `marten` was recorded with `--allocs`, which the old version does not have. The wrong answer named the right function and one more.
- The trials used the version before the last change to page faults.

**Tried and left out: following `epoll` waits into a child process.** The recorder can see how many descriptors were ready, not which. The kernel stamps a
process's exit before it closes its files. In a program made for it, the prototype named the wrong child, so none is named.
Known share of the chain, median: cold 32% (the unproved prototype 76%), edit 68% (68%).

**Gaps in the tracing of `futex`** took 13% of one cold chain and 0 to 36% of an edit's. Ending a gap when most threads sleep would win back at most about
30% of that in the cold build, and on an edit would trace nearly always (+1.4 to 3.7% CPU). Not built.

**Known defects:** up to about 220,000 records of traced calls lost in a burst of a cold build (none in other runs; the summary says so); the recorder's memory there was 166 to 176 MB
when last measured; the estimate of the recording cost shows about 60% of the real cost on an edit build; `--allocs` costs 2.5 to 6.5% CPU against an aim of 3%, stops at a later `exec`
and does not see `memalign`, `valloc` or `mmap`; `diff` marks very small differences "ranges apart" when a number hardly varies; `diff --runs` keeps a program's
whole stderr in memory. The nine tests of `pkg/demangle` were empty until this stage.

## After stage F: a cheaper default

Stage D is 8465733, stage F 6f2f966. "Default" and `--full` are the tool after this round. `BLOOD_JOBS=8`, Blood 0.0.26, quiet machine, ways
taken in turn. Added CPU, median of the paired differences [range]; for `true` the whole CPU and wall time.

| Program | Rounds | Stage D | Stage F | Default | `--full` |
|---|---|---|---|---|---|
| `true`, CPU | 15 | 24 ms | 34 ms | **16 ms** [15-17] | 26 ms |
| `true`, wall | 15 | 78 ms | 93 ms | **16 ms** [14-17] | 73 ms |
| Threads passing a lock (`fixtures/measure/gil.py`, 0.25 s) | 9 | +40% [34-56] | +114% [106-139] | **+18%** [13-31] | +50% [43-61] |
| Compiler, edit, 2.05 s of CPU | 11 | +12.6% [11.9-15.2] | +21.5% [18.7-27.1] | **+9.9%** [8.5-11.9] | +18.6% [16.3-21.3] |
| split-c, 10 s | 7 | +1.5% [1.0-2.0] | +1.4% [1.2-1.9] | +1.4% [1.1-2.1] | +1.7% [1.3-3.0] |
| Compiler, cold, 179 s of CPU | 6 | +3.7% | +3.8% | +3.9% | +2.9% |

**The aim of 5% on the edit build is missed**, by half. About 10% has since been accepted for runs of about a second (P4 in the spec). In the cold build one plain run took 24% longer than the others, so the ranges reach
from -17 to +9% and the four ways cannot be told apart; 5 rounds of nearly the same tool in another session gave +4.2% [4.0-4.5].

**Where it goes.** Parts switched off one after another on the edit build (11 rounds, medians, noise about 15 ms):

| Left on | Added CPU |
|---|---|
| Everything in the default | 184 ms |
| without CPU samples and page faults by place (alone they save 17 and 23 ms: they share the looking up of callers) | 101 ms |
| and without the four hardware counters | 84 ms |
| and without totals and summary | 71 ms |
| and without memory readings and the reading of waits from outside | 54 ms |
| and without the event for program names: what is left is threads, processes and exact waits | 31 ms |

- By kind: about 14 ms once for each run (`true`). For each thread about 15 us for an ordinary event and 110 us for a tracepoint; at stage F
  all events of a thread took 0.69 ms, which is why the default opens only two tracepoints, and late.
- About 105 ms of the edit build's cost is the recorder's own CPU time. The rest is taken to be the kernel's work in the program (inferred).
- Tried, and saved nothing that could be measured: recording one page fault in 149 or 251 in place of 37; leaving out cache and branch misses. Without
  page faults by place at all it would still be 9%.

**What the default leaves out.** Locks and wake-ups are recorded from about 1 s into a cold build and not at all in a short run, which then says so;
page faults by function are sampled from the start; a child or thread that ended a wait is known from its end and not from the call.
`--full` brings the rest back. In the agent trials this cost one answer (below).

**The chain of waits**, share of its length, same recordings as the cost:

| Build | Proved | Not proved | Not known |
|---|---|---|---|
| Edit, default (11 runs) | 67% [65-69] | 12% [11-16] | 20% [15-24] |
| Edit, `--full` (11) | 68% [53-71] | 17% [12-20] | 17% [11-32] |
| Cold, default (6) | 34% [30-45] | 0 to 1% in 3 runs, 47 to 51% in 3 | 55 to 66% in 3 runs, 13 to 21% in 3 |
| Cold, `--full` (6) | 34% [27-37] | 56% [52-58] | 10% [8-18] |

"Not proved" goes on into a child whose pipe closed during a wait in `epoll`. It adds nothing to the proved share. **In half of the cold builds
the default does not get that far:** its tracing of locks has fewer and longer windows than `--full` (5 to 13 against 22 to 30), and where a gap
covers the moment the idle job threads are woken, the chain stays on such a thread for the 14 to 18 s in which `clang` ran.

**Agents**, the 34 cases of stage F recorded again with the default (`marten` with `--allocs`), blind, three votes:

| 58 trials | Stage D | Stage F | Default |
|---|---|---|---|
| Right | 52 | 57 | 56 |
| Commands, median | 3 | 3 | 3 |
| Tokens read, median | 3,579 | 3,313 | 2,924 |
| Within 2,000 tokens | 14 | 15 | 14 |

- By set, stage F to default: waits 3,910 to 3,816, large 3,514 to 2,935, small 2,510 to 2,526. **The target of 2,000 is missed.** The commands of the
  stage F trials replayed gave 2,835: agents used part of what was saved to ask more.
- Wrong: `courier` (1.2 s; it polls in naps of 2 ms. Locks are not recorded in so short a run and waits under 5 ms are not read from outside, so the
  call was not known; right at stage F) and one of three of `lupin` (lock and function right, not what is done while it is held).

**Fixed:** the call of a long wait was dropped when its stack could not be walked whole, mostly on CPython's threads; the chain of such a program was 74%
not known, now 3% with `--full`. Recorded with the default, `held` and `held.py` (0.85 s: one thread sleeps holding a lock, three wait) are still 76% and 74% not known:
locks are opened after the main thread has begun to wait for the others, and the output points to `--full`. Waits just over 5 ms are often missed by the reading from outside (90 of 100 at 5.2 ms, none at 7).

**Known defects:** 5 of 6 cold builds lost about 240,000 records of traced calls in a burst (3 of 6 at stage F, 2 of 6 with `--full`); the summary says so.
With other work on the machine, locks were not opened in 5 of 10 runs of a program made to race with it; those runs said so.
Joins rely on where glibc keeps the joined thread's stack (2.44; musl not tested).

## One hour

The compiler building this repository cold, again and again, for 3,603 s: 20,915 threads, 7,981 processes, 14,891 s of CPU.

- Estimated cost 3.2%. The report took 3.3 s and 238 MB of memory.
- **97 million records of `futex` calls were lost, about a quarter**: 137 million calls were counted, with two records each. They are
  lost in bursts. The summary says so. No other record was lost, so thread times are exact, but `futex` counts on such a program are too low.
- The order of events was dropped 45 times, all before 1,614 s, to keep to the disk allowance. Totals kept everything.
- Another recording ran when it started, so its buffers were smaller than usual; the summary says that too.
- Memory was flat at 39 MB from 200 to 1,530 s, then 48 MB to the end. What is buffers and what is stored data cannot be told
  from outside. A made-up load of 300,000 threads held 8.6 MB of stored data. An ordinary
  program stays at 10 to 26 MB in all, flat over the run.
- The program was built one commit before the last change to the recorder, which concerns the caller of rare samples.

## Allocations (`run --allocs`)

**What was measured** on the desktop (16 CPUs, AMD), at commit 7b2f233, 9 interleaved rounds of plain, `run` and
`run --allocs`. "Added" is the CPU of all processes (program and profiler) with the flag less without, in percent of the
plain run: median [lowest .. highest].

| Program | C library allocations a CPU second | Added CPU | Added wall |
|---|---|---|---|
| five places, 1 thread | 5.4 M | +3.6 [+3.2 .. +4.3] | +2.6 [-2.0 .. +5.0] |
| the same, 8 threads | 5.3 M each | +3.6 [+3.3 .. +4.3] | +1.3 [-0.9 .. +3.1] |
| the same, more work between | 0.2 M | +2.5 [+2.1 .. +2.5] | +0.9 [-2.1 .. +4.0] |
| the same, no work between | 31 M | +5.4 [-4.8 .. +6.5] | +2.6 [-7.1 .. +4.2] |
| `sqlite3`, one large query | not counted apart | +3.7 [+2.9 .. +5.4] | +0.6 [-4.4 .. +2.0] |
| `clang -O2`, 2,000 functions, 4.6 s | about 1.7 M | +6.5 [+6.0 .. +6.8] | +5.0 [+4.3 .. +5.8] |

The aim of about 3 % at 5 M a second is **missed by about half a point**, and clearly on `clang`. In two earlier split
measurements most of the extra CPU was the profiler's own, not the program's: switching windows, reading counters, and
for `clang` naming the addresses in its large libraries (not measured apart).

**Truth in the stated 95 % range**, 20 runs of each (`scripts/known/allocs_runs.py`); truth is the program's own counters.

| Program | count | bytes | share of count | share of bytes | median range of count |
|---|---|---|---|---|---|
| 1 thread, 3 s | 100 % | 96.7 % | 100 % | 97 % | ±2.5 % |
| 8 threads, 3 s | 100 % | 99.2 % | 100 % | 100 % | ±1.3 % |
| phases of different rates, 4 s | 99.2 % | 100 % | 100 % | 100 % | ±4.5 % |
| Rust, 3 s | 97.5 % | 100 % | 98.3 % | 100 % | ±1.8 % |
| 0.2 s (40 % of quantities have no range) | 98.6 % | 100 % | 98.3 % | 98.3 % | ±6.5 % |
| nested calls, 2 s | 100 % | 100 % | 100 % | 100 % | ±1.0 % |

The quantities of one run are not independent, so these are not 120 trials each. An exec of the program itself, children
that exec, both aligned functions, and a stripped static program gave no number in 20 runs of 20.

## Dropped

- **Call counts from recent branches**: median error 100% at a few thousand calls, for 0.5 to 0.9% more CPU.
- **A shorter `diff`** was kept as far as it went (rows without a change left out), which did not bring agents under 2,000 tokens.

## Running it again

In `nix develop`, on a quiet machine:

```text
just build && scripts/known/build
BLOODHOUND=out/bin/bloodhound scripts/known/check.py all                               # P1, P2, P3, P7, P8
blood build bh_record_tool.main --release -o out/bin/record_tool
scripts/measure/cost.py --bloodhound out/bin/bloodhound --tool out/bin/record_tool \
    "split-c 1 480" memory "shorts threads" "shorts procs" pingpong io                 # P4, P6
scripts/measure/cost.py --bloodhound out/bin/bloodhound -- PROGRAM ARGS                # P4, P6 for your own
scripts/measure/hour.py --bloodhound out/bin/bloodhound --home DIR -- 'COMMAND'        # P5
time out/bin/bloodhound show                                                           # P10
```

P9 is `scripts/test.d/tool.sh`. P11 is [scripts/agent-test/README.md](../scripts/agent-test/README.md). `just test` runs every check that does not need a quiet machine, and ends with the
known misses and what it left out.
