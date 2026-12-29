# Using the profiler on the Blood compiler

Stage C of [profiler-spec.md](profiler-spec.md): record the Blood compiler while it builds this repository, find something worth improving,
change it, and measure. December 2026, AMD Zen 4, 8 cores, 16 threads, Linux 7.4.

**Result:** after a one-line change to a function, `blood build` analysed every function of the program again for about most of the
edits tried (35 of 40). With the change, 15 of those 35 take the short way. They build 0.40 s faster (about 21% of the wall time, 34% of the CPU time). Over 40
random edits that is 6% on average. Cold builds and builds without a change are as before. Every program built was the same, byte for byte.

Upstream Blood has since made a related change of its own, so this patch is retired. The two compilers remain useful as a before and after pair for tests.

## Method

- **Compiler:** Blood 0.0.25 from its tag, built with `--release --symbols` by the released 0.0.25. The patched one is built the same way.
- **Work:** `blood build bloodhound.main --release --symbols` on a fixed copy of this repository: with empty caches (cold), after a one-line
  edit of a function body, and with no change. Downloaded packages were kept.
- **Finding it:** `bloodhound` and the compiler's source only. `perf` was used once, after the change, as a check.
- **Timing:** both compilers in turn, the order swapped each round, quiet machine, nothing recorded. Instructions are user code, from `perf stat`.

## What the recordings showed

| Build | Wall | CPU | Where the wall time went |
|---|---|---|---|
| Cold | 43.8 s | 182 s | 120 s of CPU is `clang` in 566 processes; the main thread waits for it for 31 s |
| One-line edit | 2.85 s | 6.9 s | 1.76 s in the compiler, 0.69 s waiting for one `clang`, 0.17 s for the linker |
| No change | 76 ms | 75 ms | hashing (`std.hash.g8` 39%) |

Recorded times, so a little above the timings below. Candidates:

| Candidate | Recorded facts | Most it can give | Risk |
|---|---|---|---|
| **Buffer facts of the whole program, on an edit** | The main thread is in `emit_direct_global_buf_facts_cached_in` from 0.97 to 1.43 s. `buf_clean_param_mask_with` 499 ms and `emit_buf_decode_all` 457 ms over all threads, for one changed function | 16% of the wall time | A wrong shortcut would give wrong code |
| `clang` for the changed part, on an edit | 0.69 s in one process while all else waits | under 25% | Smaller parts change what LLVM inlines, so the programs change |
| `clang`, cold | two thirds of all CPU time | large | The same, and it is LLVM's work |
| Asking the toolchain who it is | two rounds of `clang` and `ld` processes, about 50 ms | 2% | A replaced toolchain might go unnoticed |
| `mark_readers` and writing the manifest | about 80 and 50 ms of the main thread | 3 to 5% | The manifest is there for crash safety |

The first was chosen: it serves everyone who edits and builds a release program, and the source showed that a short way was meant to exist.

## The cause and the change

The compiler works out, for every function, which buffer parameters it leaves alone (its *mask*), as the greatest answer that fits all
functions together. The facts are kept on disk. After an edit of up to 64 functions, each new body is checked against them, and if nothing
moves they are used again. Two recordings side by side showed that a changed constant took this way (31 ms) and a changed text did not (211 ms on
the main thread). The source gave the reason: any function whose mask is less than perfect was refused before it was looked at.

That refusal was not idle. A mask below the best may have been held down only by the old body, through functions that call each other. The old
answer then still fits, but is no longer the greatest. The patch keeps such edits on the short way under two conditions:

1. The new body gives the old mask with the kept facts.
2. It also gives the old mask when every function that can reach an edited one is given the best mask possible.

Masks only grow when the masks they use grow, so together they leave the greatest answer where it was. If either fails, the whole program is
analysed as before. No check, cache format or message was changed. About 85 added lines in the compiler, a third of them comments, and a test
with five cases. One is the trap: two functions that call each other, where condition 1 holds and the answer is wrong. With condition 2 taken out,
that test fails.

## Timings

Medians, with the range, and the median of the paired differences.

| Build | Pairs | Wall before | Wall after | Difference | CPU | Instructions |
|---|---|---|---|---|---|---|
| Cold | 10 | 37.39 s [37.20-37.63] | 37.59 s [37.24-38.21] | +0.4% | +0.3% | 0.0% |
| No change | 20 | 89 ms [84-92] | 88 ms [85-90] | -1.5% | -1.4% | 0.0% |
| Edit: a text in `diff.blood` | 12 | 2.37 s [2.32-3.37] | 1.99 s [1.94-3.02] | **-15.8%**, all 12 | -31.8% | -32.0% |
| Edit: a constant in `diff.blood` | 12 | 1.94 s [1.90-2.98] | 1.96 s [1.92-3.02] | +1.6% | +0.7% | 0.0% |
| Edit: a condition in `text.blood`, chosen before the change | 12 | 2.57 s [2.54-3.54] | 2.61 s [2.55-3.63] | +1.8% | +0.8% | 0.0% |
| 40 random edits, two rounds | 80 | 1.95 s [1.34-3.21] | 1.92 s [1.34-3.30] | -0.2% (mean **-6.0%**) | mean -12.6% | |
| of these, 15 edits that take the short way now | 30 | 1.93 s [1.77-3.03] | 1.54 s [1.35-2.69] | **-20.6%**, all 30 | -34.2% | -36.8% |
| of these, the other 25 | 50 | 1.95 s [1.34-3.21] | 1.94 s [1.34-3.30] | +0.7% | +0.3% | 0.0% |

- **The edit chosen beforehand is not helped.** It is refused for a second reason (below).
- **The small losses are not the change.** They come with the same number of instructions. In 16 more rounds the two compilers were
  1 ms apart, while an exact copy of the patched one, in another folder, was 37 ms slower in all 16.
- **Edits on the short way:** 5 of 40 before, 20 of 40 after, seen with a copy of the compiler that prints the reason. The other 20 are all refused
  because the function is on a list of those that hand buffers to others in certain ways ("never static"). Doing the same there needs more facts in the
  file for each function. It was not tried.

The recordings after the change, three runs a side, agree. `emit_buf_clean_range` went from 444 ms (380-557) to none and `emit_buf_decode_all` from
453 ms (399-593) to none; the new check takes 5 to 9 ms. The main thread's 131 ms of waiting in the analysis is gone. `perf` has the
analysis's own functions at 9% of the cycles before and not at all after.

## Tests

- **The compiler's own tests** for `emit`, `link` and `codegen`: 1,633 of 1,729 passed before, 1,634 of 1,730 after (the one new test). The 96 that
  fail are the same by name, with and without the change; those looked at need LLVM's shared library, which was not there.
- **The same program:** the baseline gives the same bytes when run twice. Both compilers gave the same bytes for the first build, for all 40 edits and
  for this repository as it is now. For 5 of the edits a cold build was compared too, and was the same.
- **This repository with the patched compiler:** `blood check` and `blood test` (268 of 268) pass, and so does `just test`, with the program it built. It
  lists 3 known misses and 39 checks it does not judge.
- Not run: the rest of the compiler's tests, its release checks, other targets, and edits of the compiler or standard library themselves.

## Where the profiler helped and where it fell short

| Question | Answered by | How it went |
|---|---|---|
| Where does a build spend its time? | `run` | **Poor.** The list held one function at 3% and "14,947 more functions, 97%". With time spread so thin, the summary says next to nothing. It should fill the space with the largest functions by time with callees |
| Which programs, when, for how long? | `query` on `processes` | Good, 3 lines of SQL. The summary names only the largest process |
| What is large, with callees? | `query` on `cpu` | Good. This is where the candidate was first seen, in one query |
| What holds up the whole? | a script over `events` and `stacks` | **Missing.** What the main thread did, slice by slice, was the fact that decided it, and no command gives it. It took 30 lines of Python |
| Why is one edit slow and another not? | two runs and `query` | Good: the names of the functions that ran told the two ways apart |
| Which condition refused the short way? | the source, and a compiler that prints it | Not a profiler's question; line samples were too few to tell |
| Did the change work? | `diff`, three runs a side | Good on totals and waits. **Poor on functions:** the five rows went to `blood_rt_run_job`, `par_map` and other wrappers around everything, not to the functions that vanished. A query by name showed those |

Smaller things:

- Rows past the default limit are left out of `query` output. It says so, but a script that does not look for `left_out` gets a wrong answer.
- Names made by the compiler (`qfnthunk_3f9d...`, `__blood_drop_t_...`) fill places in the lists and mean nothing to a reader.
- Between 19 and 91% of the time had `futex` calls counted, and up to 100,000 records were lost in the cold build. It was said each time and did not matter here.
- Nothing it said about this was found to be wrong. `perf` could not record call chains here as an ordinary user; bloodhound did.
- Recording was never in the way: 2.4% of a cold build and 4% of an edit, by its own estimate.

One fault was fixed on the way, outside this work: about 1 sample in 40,000 had a wrong caller, because the sampled address and the registers
were of different moments. A caller is now kept only if the call in it can have led to the sampled function.

## Stage F on Blood 0.0.26: waits, memory, repeated runs

December 2026, same machine. The compiler is 0.0.26 from its tag, built with `--release --symbols`. Work: a fixed copy of this repository, cold
(`--release --symbols`, empty cache) and after a one-line edit (`--dev`, warm cache). **`BLOOD_JOBS=8` everywhere**, but for the 2 in question 4.
Only the profiler and its output were used. Nothing was changed in the compiler. "Before" is the tool as it was after stage D.

| Question | Before | Now |
|---|---|---|
| 1. What does the build's length depend on? | not answerable: waits were listed, not who ended them | in part: `show chain` |
| 2. Who keeps the worker pool waiting? | not answerable | `show w1` |
| 3. When is memory highest, and who touches it? | the number of page faults only | `show memory` |
| 4. Do more jobs help an edit? | a loop by hand and `diff` | one command |
| 5. Where does the compiler allocate? | not answerable | **still not**: Blood's runtime hands out memory itself |

**1. `show r1 chain` and `show r7 chain`.** From the end of the main thread back through whoever ended each wait.

```
cold: running 7.14 s 27%, pushed off CPU 35.0 ms 0%, waking up 29.3 ms 0%, timer 0, not known who ended the wait 19.16 s 73%
  14.49 s, 503 times, t1 blood: w3 epoll_pwait2 blood.emit.emit_run_batch_leased ..  [not recorded for this call]
      meanwhile ran: blood's other threads 1.8 ms, clang x532 113.91 s, mktemp x245 319.9 ms, rm x190 219.0 ms
  3.37 s, 226 times, t11 blood and 6 more threads: w1 futex blood_rt_run_job  [not traced]
edit: running 711.0 ms 70%, pushed off CPU 1.5 ms 0%, waking up 963.9 us 0%, timer 0, not known who ended the wait 298.6 ms 30%
  151.2 ms, 15 times, t1 blood: w11 epoll_pwait2 blood.drive_core.link_run_process ..  [not recorded for this call]
```

- Cold: from 10.6 s to 26.0 s of 26.4 s the main thread waits while `clang` runs and the compiler's other threads do next to nothing.
- Edit: 70% of the length is the compiler running on one thread at a time, 15% passes while the linker runs.
- **Where it stops:** the main thread waits for its children in `epoll_pwait2`. Which child ended such a wait cannot be proved from outside, so
  the chain does not go on inside `clang` (see [profiler-results.md](profiler-results.md), stage F).

| Share of the chain that is known | Before | Now |
|---|---|---|
| Cold, 1 build here; 3 builds in another session | no chain | 27%; median 32% [26-35] |
| Edit, 6 builds here; 10 in another session | no chain | median 69% [54-70]; median 68% [50-69] |
| Lost to gaps in the tracing of `futex`, cold | | 13% here |
| the same, edit | | 0% in 4 builds of 6, 13% and 36% in the others |

**2. `show r1 w1`**, the pool's idle wait in the cold build, 403.51 s over all threads:

```
  woken by a call from f8803  blood_rt_run_job: 3,291 waits, 138.05 s
  woken by a call from f14383  blood.emit.emit_receipt_release_ir < blood.emit.emit_receipt_cold < ..: 10 waits, 47.75 s; threads t1
  woken by a call from f8813  blood.query.frontier_share < blood.query.frontier_batch < ..: 2,800 waits, 22.57 s; threads t1
  not known for 7,303 waits, 13.95 s: 4,351 one of several threads, 2,952 not traced
```

The waits without a known waker are many but short: 3.5% of the time.

**3. `show r4 memory`**, an edit:

```
  0.36-0.41 s  381.1 MB  +142.5 MB  40,922, 38% f6546 blood.bind_Pack_for_Unit
  0.41-0.46 s  505.3 MB  +124.1 MB  21,053, 38% f6546 blood.bind_Pack_for_Unit
  0.83-0.88 s  583.5 MB  +162.3 MB  7,844, 25% f15200 ..elf::SymbolTable::insert(..)
highest sum read: 617.9 MB at 909.4 ms: p1 blood 416.5 MB, p18 ld.lld 131.1 MB, p17 clang 65.4 MB, 1 more
```

The cold build is highest at 1,894 MB at 10.3 s, all of it in the compiler, just before the `clang` phase.

**4. `diff --runs 5 'edit-build 8' 'edit-build 2'`** (a small script that changes one line and builds with that many jobs):

```
A r7,r10,r11,r14,r15 (5 runs), B r8,r9,r12,r13,r16 (5 runs): A -> B (B-A), medians; [lowest-highest]
  wall: 1.05 s [1.04-1.08] -> 1.12 s [1.11-1.16] (+75.0 ms; ranges apart)
  running: 2.18 s [2.16-2.28] -> 2.10 s [2.05-2.13] (-79.9 ms; ranges apart)
```

Six more jobs shorten an edit by 75 ms, 7%, which agrees with the chain: most of it runs on one thread at a time.

**What an experiment could be chosen from now.** For the edit: the functions on the chain (in r4, another edit, `QuerySession.check` is the largest in two stretches)
rather than those with most CPU time over all threads. For the cold build: what happens between 10.6 s and 26.0 s. These are places to look, not causes.

**Limits seen.** Recording an edit build cost about a fifth more CPU (about a tenth since, without `--full`), so its absolute times are too high. A cold build loses about 187,000 records of
`futex` calls in a burst. A single edit recording can lose a third of its chain to a gap: record several and compare.

## Running it again

The patch is not in this repository. With the two compilers in folders `base` and `new`, each with its own `std-store` (made by
`blood build --std-store DIR` in the compiler's source):

```text
export BLOOD_CACHE_DIR=CACHE BLOOD_STD_STORE=base/std-store     # one cache for each compiler
bloodhound run base/blood build bloodhound.main --release --symbols -o OUT     # with an empty CACHE, then after an edit
bloodhound query "SELECT f.name, total_ns/1e6 AS ms FROM cpu c JOIN functions f ON f.id=c.function ORDER BY total_ns DESC LIMIT 100"
bloodhound diff r1,r3,r5 r2,r4,r6
```
