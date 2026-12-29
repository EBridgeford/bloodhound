# Comparing bloodhound with other tools

The plan of stage E, written before any of its runs. Results go in another file. Earlier stages measured bloodhound on many of
the programs below and used `perf` and `strace` to check the programs' own answers ([profiler-results.md](profiler-results.md)).
Sections 3 and 6 are fixed now; section 8 says how they may change.

**Status, 29 December 2026: not run.** Work stopped before any tool was measured. Still to do: a review of these rules by someone who has
not worked on bloodhound, unseen cases, and the harness of section 7.

## 1. Areas and questions

One area is one kind of question. Each is scored apart. There is no overall score.

| Area | The user's question | Specialist tools | General tools |
|---|---|---|---|
| CPU | Which functions, lines and callers take the time? | perf record, samply | |
| Threads | How long did each thread run, wait for a CPU, block; what ran? | perf record, samply | strace |
| Calls and processes | How many calls, what processes? | strace, perf stat | perf record |
| Locks and wake-ups | Where did threads wait, on which lock, who ended each wait, who held it too long? | strace, drd, ltrace, uftrace; perf lock, perf trace, perf sched, bcc, bpftrace (refused) | perf record |
| Chain of waits | What did the end of the run wait for, step by step? | perf sched, offwaketime (refused) | strace, perf record |
| Memory over time | How much memory, when, from which function? | massif, heaptrack, GNU time, a loop over `smaps_rollup`, perf on page faults | |
| Allocations | Which places allocate how often and how much? | heaptrack, dhat, ltrace, jemalloc's profiler, bpftrace (refused) | perf record |
| Repeated runs | Is B slower than A, by how much, and where? | hyperfine, perf stat -r, poop, perf diff | |
| Cost | What does it take to find out? | all of the above | |

`coz` answers another question (what would a speed-up of this line gain?). It is not scored, and it was refused here.
No critical-path tool for Linux was found in nixpkgs, and neither was mutrace.

## 2. Programs

The known answer comes from the program's own clock and counters, in the line it writes to `$KNOWN_TRUTH`
([scripts/known/README.md](../scripts/known/README.md)). Built by `scripts/known/build`. C and Rust have frame pointers unless said.

| Area | Program and arguments | Known answer | Scored on |
|---|---|---|---|
| CPU | `split-c`, `split-rs`, `known-blood split`, each 1 and 8 threads | CPU time of four functions (50/30/15/5) and of each thread | shares |
| CPU | `tiny` | Time by latency (25/75; 16 lines of 6.25 %), exact instruction counts | shares, lines, instructions |
| CPU | `leaf-c`, `leaf-rs`; `recurse`, `known-blood recurse` | CPU time under each caller and recursion | caller, self, total shares |
| CPU | `memory` | CPU time of one loop over sequential and random slots | shares; memory delay |
| CPU | `nofp`, `noline`, `stripped` (no frame pointers) | As `split`, two levels of callers | shares; what is said without lines, symbols |
| Threads | `waits`, `crowd`, `pingpong 20000` | Every sleep and lock wait; CPU and lifetime per thread; switches | blocked time, place, order |
| Calls | `calls-base`, `-often`, `-slow`; `io 100000`; `tree`; `shorts threads 2000`, `shorts procs 1000` | Calls made; processes, parents, CPU time | counts, shares, completeness |
| Locks | `wakers`, `wakers-rs`, `wakers-blood` | For each wait: who ended it, how, from which function, on which word | wake-ups, locks |
| Locks | `contend` (8 threads, about 12,000 sleeps each) | The same, with many wakers in flight | the same |
| Chain | `chain`, `chain-rs` | The threads, the time of each handing on, a child, a sleep, a gap nothing records (C) | the chain |
| Memory | `mem` (`phases`, `large`, `beat 2`, `beat 8`, `tree`, `procs`), `mem-rs` | Pages touched by each function, resident memory after each step | peak, steps, shares |
| Allocations | `alloc heap` (1 and 8 threads, `phases`), `alloc nest`, `alloc-rs` | Calls and bytes of each place, by the program's counters | counts, bytes, shares |
| Runs | `repeat work 50` against `work 60`, and against itself; `repeat cached`, `drift`, `block` | Ratio of work 1.2, or 1; where the extra is | ratio, place, false calls |
| General | 22 programs of `fixtures/agents` (build A); the Blood compiler building this repository, cold and after a one-line edit | No numeric answer (compiler: processes started, CPU and wall of the plain build) | cost, disk, memory, time to answer, completeness |
| All | `deaths`; `true` | Output and exit status; nothing to find | target unchanged; fixed cost |

To be written, with their truth, before the first scored run:

| Program | What it does | Truth |
|---|---|---|
| `spin` | Threads spin on a user-space lock that a known function holds for known times; no system call | Each hold and each wait, by the program's clock |
| `epollw` | Threads wait in `epoll_wait` and pipe reads; a known thread ends each wait through an eventfd or pipe | For each wait: waker, function, times |
| `spike` | Memory rises and falls by known sizes within 5 ms, several times, in one and in three processes | Size and time of each spike, and the peak of the sum |
| `ownalloc` | Rust with jemalloc; C with its own arena and with `memalign` and `mmap` | Calls and bytes per place, by its counters |

Sizes are the defaults of the sources and of `check.py`. Cost runs use `split-c 1 480` (about 10 s). "Cold" is an empty
`BLOOD_CACHE_DIR`; downloaded packages are kept. The compiled repository copy is fixed at one commit. The held-out cases of
`fixtures/agents-waits` were already used once on bloodhound; new ones for this round are written by someone who does not know the tool.

### Where bloodhound is expected to lose

These count as much as the others. A loss is a loss whether or not it was expected.

| Kind | Program | What we expect |
|---|---|---|
| Tight loop | `tiny` | Cycle sampling misjudges one dependent chain; no execution counts. perf in IBS operation mode may do better |
| Very short threads and processes | `shorts threads`, `shorts procs` | Too few samples under 10 ms; shares off by 3 and 17 points so far |
| Mostly switching threads | `pingpong`, `thermal` | about +200 % CPU on `pingpong` so far. perf and samply should be cheaper, strace with a filter maybe not |
| Short programs, fixed cost | `true`, the compiler's edit build | About 14 ms once, and per thread and process: edit build about +10 %, with `--full` +19 % |
| Short programs, locks | `wakers`, `pingpong` in the ordinary setting | Locks are not recorded in short runs without `--full`; polling in naps under 5 ms has no call |
| Own allocator | `ownalloc`, `alloc arena`, the Blood programs | No numbers, or only arena blocks. heaptrack and jemalloc see more |
| Exec and static | `alloc exec`, `alloc fork`, stripped static | `--allocs` gives nothing. heaptrack follows children; neither does static |
| Waits in `epoll` and reads | `epollw`, the gap of `chain` | Waker not recorded. A child whose pipe closed is shown as not proved; for anything else the chain stops. Cold compiler build: without `--full` it stopped early in 3 of 6 runs. strace can show the write; perf as ordinary user cannot |
| Heavy in calls | `io`, `contend` | Cost per traced call; `getpid` not recorded ("cannot"). Record loss in bursts |
| Waits without a call | `spin` | No lock seen at all; drd and uftrace may see it |
| Peaks between readings | `spike` | Memory is read every 50 ms or more; massif and heaptrack see every allocation |
| Memory delay | `memory` | Only totals of cache misses. `perf mem` gives samples where it gets them |
| Lock held, nobody waiting | `wakers` mutexes | Holder is known only when it wakes someone. drd reports long holds |
| Disk and memory | all | perf stat and strace -c keep counts; bloodhound keeps every event |

## 3. Scoring, decided now

### What counts as right

The same limit for every tool. "Median error" and "worst" are over the known quantities of one program, median over runs.

| Area | Right when |
|---|---|
| Function, caller, total, line and instruction shares | Worst within 2 points. Also reported: mean |
| Running and waiting time of a thread | Within 1 % of its life |
| Blocked time at a place | 95 % of known stops matched: start (after one common offset) and length within 0.2 ms, place equal |
| Order of events | Every known stop of each thread once, in order |
| Call and process counts | Exact (loader's calls 0 to +50 as in `check.py`) |
| Who ended a wait | Waker thread and way right for at least 95 % of known waits and wrong for none. `contend`: wrong under 0.1 % |
| Waker's function, time of its call | Function equal; time within 0.1 ms |
| Lock: waits and total time per lock | Count exact, total within 1 %. Holds (`wakers`, `spin`): each within 10 % or 1 ms, function equal |
| Chain, steps marked "not proved" | Never counted as right; reported apart, with how many were right and wrong. The unmarked part is judged by the next row |
| Chain | Threads in order, none added; each boundary inside the program's two clock reads (0.1 ms slack); states add to the length within 1 %; sleep, gap and step functions within 25 ms or 20 % |
| Peak resident memory, each step, each spike | Within 1 MB (`check.py`'s limit); of the sum over processes where there are several. Time of a step within 100 ms |
| Page faults by function | Exact counts within 3 pages; sampled shares within 2 points |
| Allocation count, bytes | Within 3 % of truth; shares within 2 points. For estimates also: is truth inside the stated range? |
| Repeated runs | Ratio B/A within 0.01 of truth; the changed function named first. A/A: a "B differs" call is a false call |
| Target unchanged | Output and exit status equal |

A different quantity is not an answer: mapped memory is not resident memory, time inside `pthread_mutex_lock` is not hold time.

### How a cell is written

| Written | Means | Counts as |
|---|---|---|
| a number, then right or wrong | the tool printed it | right or wrong, even if its documentation says why it is off |
| not said | it leaves it out and says so | not answered |
| cannot | by its documentation it has no way | not answered |
| refused | needs rights we lack (text recorded) | not answered; never a win or loss on accuracy |
| failed | crashed, hung past 10 times the plain run, or changed the program's result | wrong |

None of these is ever written as 0. Both right: a tie on accuracy, points shown. Costs: a tie when the range of the paired
differences between the two includes zero.

### Cost

| Quantity | How |
|---|---|
| Added CPU | `usage_usec` of a fresh `systemd-run --user --scope` around the whole command, report included, less the plain run of the same round |
| Added wall | Command start to exit, less the plain run of the same round |
| Peak memory | `memory.peak` of the scope less the plain run's (includes page cache of files written); also the largest process (GNU time) |
| Disk | Bytes of all files the tool wrote, its caches too |
| Time to answer | Added wall of recording plus the wall of the report commands |

Plain and every way are taken in turn, each round starting with the next; 9 rounds after one discarded; median and range of
CPU and wall apart. All ways start warm: the discarded round fills file caches and each tool's own caches, which are kept.

### Steps and tokens to a fact

For each tool and question one recipe, written and reviewed before the first scored run: the record command, then report
commands using only the tool's own options to select and shorten. Where a tool has no text report of its own (samply, dhat's file) a
parser of ours is one step, and the cell says "needs a script". bloodhound gets a fixed recipe too (`run`'s summary, then a named page).

- **Steps:** commands typed, refused ones included.
- **Tokens:** characters / 3 of all the tool's output of those commands (the program's own not counted). Two numbers: all of
  it, and up to the end of the line that holds the fact. No `head` or `grep` that a user could not write without knowing the answer.
- Fewer steps, or at most 2/3 of the tokens, is a difference; less is a tie.
- Agent trials (`scripts/agent-test`, specialist arms added) are a second, separate measure: does a fresh agent name the
  planted cause, in how many commands and tokens. 3 trials a case; the skill and each tool's one-page help text of equal length.

### Who grades, blind to what, how often

- Numbers are graded by `table.py` from the limits above. It knows the tool; the rules leave it no choice.
- Facts read from text and agent answers: another model than the one tried, 3 votes, with tool and file names removed.
  Wording can still hint at the tool, and the report says so.
- Someone who did not work on bloodhound reviews settings, recipes, parsers and new programs before the first scored run.
- Accuracy: 9 runs per program and setting after one discarded, judged against each run's own truth. Allocation ranges: 20 runs.
  False calls of repeated runs: 20 A/A comparisons of 5 runs a side.

### When we say "bloodhound is worse here"

For an area and a program, any one of these, against any tool in either setting:

1. Another tool is right and bloodhound is wrong, not said, cannot, or failed.
2. Both right, and the other's median error is under half of bloodhound's and at least 0.5 points (or 1 %) less.
3. Another tool's added CPU, wall, memory or disk is lower, not a tie. The table says what that tool answers for that price.
4. The other needs fewer steps or at most 2/3 of the tokens for a fact both got right.

The report starts with the table of all such losses. A loss on one program is not offset by a win on another.

## 4. Tools and fair settings

Each tool has an **ordinary** setting (what its manual leads a user to type) and a **best** one for the question. `P` is the
program with arguments, `F` a file. Options come from the packaged version's help or the earlier round; not every line here has been run, so the pilot
first runs each on an unscored program. Section 5 says which tools start here.

| Tool, version | Ordinary | Best | Report |
|---|---|---|---|
| perf 7.4, totals | `perf stat P` | `perf stat -x, -o F -e task-clock,cycles:u,instructions:u,page-faults,context-switches -- P` | its output |
| perf record, shares | `perf record P`; callers `-g`, refused, then `--user-callchains` | `perf record -e E -F R --user-callchains --call-graph G -- P` | `perf report -i F --stdio --no-children -g none --sort dso,sym`; `--children`; `-g caller,function` |
| perf, lines | `perf record P` | `-e ibs_op/swfilt=1/u` (time), `ibs_op/swfilt=1,cnt_ctl=1/u` (executions) | `perf annotate -i F --stdio -s FN --percent-type=global-period` |
| perf, blocked time | none: the manual's way is `perf sched` | `perf record --switch-events -e task-clock:u --user-callchains --call-graph G -- P` | `perf script -i F --show-switch-events -F tid,time,event,ip,sym,dso`, then our script (out to in, place from the last sample) |
| perf, processes | `perf record P` | as for shares | `perf report -i F --tasks --stdio`; `--sort comm,pid` |
| perf, page faults | `perf stat -e page-faults,major-faults P` | `perf record -e page-faults:u -c 1 --user-callchains --call-graph fp -- P` | `perf report -i F --stdio --no-children --sort sym` |
| perf, memory delay | `perf mem record P` | the same | `perf mem report -i F --stdio` |
| samply 0.13.1 | `samply record P` | `samply record --save-only --unstable-presymbolicate --cswitch-markers -r R -o F -- P` | our parser of the JSON |
| strace 7.3, counts | `strace -c P`; `-f -c` with threads | `strace -f --seccomp-bpf -e trace=C -c -o F P` | its table |
| strace, waits | `strace -f -T -ttt -o F P` | `strace -f --seccomp-bpf -e trace=futex,wait4,nanosleep,clock_nanosleep,epoll_wait,epoll_pwait,read,write -T -ttt -k -o F P` | our script: lines joined; wakers by the rule of `check.py --truth` |
| valgrind drd 3.27.1 | `valgrind --tool=drd P` | `valgrind --tool=drd --exclusive-threshold=N --shared-threshold=N P`, N = 1 ms | its messages: lock, length, stacks |
| uftrace 0.20 | `uftrace record P` (needs a `-pg` build), then `-P .` | `uftrace record -P . -d F P` | `uftrace report -d F`; `uftrace graph`, `replay` |
| ltrace 0.8.1 | `ltrace -c P` | `ltrace -f -c -e malloc+calloc+realloc+free -o F P` (locks: `-e pthread_mutex_*`) | its table |
| massif 3.27.1 | `valgrind --tool=massif P` | heap: `--time-unit=ms --max-snapshots=200 --detailed-freq=1 --trace-children=yes --massif-out-file=F.%p`; all mapped pages: add `--pages-as-heap=yes` | `ms_print F.pid` |
| heaptrack 1.5.0 (2025-07-21) | `heaptrack P` | `heaptrack -o F P` | `heaptrack_print -f F.zst -a 1 -p 1 -T 0 -n 10 -s 3`; `-d` to compare two |
| dhat 3.27.1 | `valgrind --tool=dhat P` | add `--dhat-out-file=F --num-callers=24` | totals in text; places need our parser of F |
| jemalloc 5.4.0 | `MALLOC_CONF=prof:true,prof_final:true` with the library preloaded | add `lg_prof_sample:19` (512 KiB), `prof_accum:true` | `jeprof --text P F` |
| GNU time 1.10 | `time -v P` | the same | largest process only |
| smaps loop (ours) | none | every 10 ms, `smaps_rollup` of every process of the tree | Rss and Pss over time, the sum |
| hyperfine 2.0.0 | `hyperfine 'A' 'B'` | `hyperfine -N --warmup 1 --runs 10 --metrics time --export-json F 'A' 'B'` | its table |
| perf stat -r | `perf stat -r 10 A`, then B | the same with `-e task-clock,cycles:u,instructions:u` | its output |
| poop 0.5.0 (2026-05-04) | `poop A B` | `poop -d 20000 A B` | its table |
| perf diff | two `perf record` | as for shares, 9 runs a side taken in turn, one pair shown | `perf diff a b` |
| bloodhound (one commit, `--release`) | `bloodhound run P` | `run --full` for locks, chain and page faults; `--calls` for other calls; `--allocs`; `diff --runs 10 'A' 'B'` | `show` pages, `show chain`, `show memory`, `query --json` |

`C` above is the list of calls the question is about; `--seccomp-bpf` works only with `-f` and `-e trace=`. hyperfine, poop and
perf stat -r are used as they work: one command's runs, then the other's (hyperfine did so here; we found no option to take them
in turn). A drift is then theirs to bear. The cost rounds around them are interleaved like all others.

### What each does to the program, and what it cannot do

| Tool | To the program | Cannot |
|---|---|---|
| perf record, stat | Kernel counters and interrupts; nothing inside it | Count calls; see who woke whom without tracefs; wait places except by last sample |
| perf lock | Tracepoints | User-space locks at all: it reports kernel locks |
| samply | Sampling from outside | Count calls; say who woke |
| strace | ptrace: stops it at each traced call | CPU use; waits without a call (spin, page fault, preemption) |
| ltrace | ptrace, breakpoints at library calls; slow | Calls inside a library; bytes asked for with `-c`; static programs |
| drd, massif, dhat | Runs it on a simulated CPU, one thread at a time; many times slower | Timing as it would be; static allocators of the program (heap tools); drd finds no waker |
| heaptrack, jemalloc | Preloads a library; jemalloc replaces the allocator, so another program is measured | Static programs, raw `mmap`, own arenas |
| uftrace | Patches function entries in the running program and preloads a library | Waker; functions it cannot patch |
| hyperfine, poop, time, smaps loop | Nothing inside it | hyperfine and poop name no function or wait |
| bloodhound | Kernel events; breakpoints only with `--allocs`; no ptrace, nothing loaded into it | Kernel code; wakers outside `futex` and `wait4`; uncontended locks; unrecorded calls |

A tool that changes the program is compared as it is: its numbers are judged against that run's own truth, its slow-down is its cost.

**Choosing "best".** By pilot on programs that are not scored, 5 runs each: `split-rs-nofp` for `E` and `R`, with `frameless
deep` for `G`. `E`, `R`: of `cycles:u`, `ibs_op/swfilt=1/u`, `ibs_op/swfilt=1,cnt_ctl=1/u` at 999 and 4999, the lowest mean
error (within 0.5 points, the cheaper). `G`: `fp` with frame pointers, else `dwarf,N` with the smallest of 8192, 16384, 32768
that names the callers and loses nothing; `-m 256`, the largest that opens here. samply `R`: 1000, or 999/4999 by the same
rule. Whether to sample time or executions follows from the question, not the result.

**Parsing.** perf output as `oracle_shares` in `check.py`: `[.]` rows, function by name; a share "among the named" divides by the
sum of the program's known functions. samply: a sample's function is the leaf of its stack, its weight `threadCPUDelta`; addresses
named with `llvm-symbolizer`. Parsers have self-tests on saved output; the samply one stays untested while samply is refused.

## 5. What works here without admin rights

Ordinary user: `perf_event_paranoid` 2, `ptrace_scope` 1, unprivileged BPF off, tracefs mode 0700, `ulimit -l` 8192 KiB, Linux
7.4.0, perf built without BPF skeletons. Each tool was started once on a trivial program. This checks access, not the tool.

| Tried | Result |
|---|---|
| `perf stat`, `-r` | works; user code only; `context-switches:u` reads 0 |
| `perf record` (default, `task-clock:u`, `page-faults:u`, `--switch-events`, `--user-callchains`), `perf diff` | works |
| `perf record -e ibs_op/swfilt=1/u`, `cycles:uP` | works (earlier round) |
| `-e cycles:up`/`upp`, `ibs_op//u`; call graphs without `--user-callchains`; `lbr`; `-a`; `-m` of 512 pages or more | refused (earlier round) |
| `perf mem record` | opens; no samples from the trivial program. Check on `memory` before scoring |
| `perf c2c record` | refused: "Failure to open event 'ibs_op/swfilt=1/u' ... Access to performance monitoring and observability operations is limited" |
| `perf lock record` | refused: "tracepoint lock:contention_begin is not enabled." |
| `perf lock contention -b` | cannot: "switch `b' is not available because no BUILD_BPF_SKEL=1" |
| `perf trace`, `-s` | refused: "No permissions to read /sys/kernel/tracing//events/raw_syscalls/sys_(enter\|exit)" |
| `perf trace -F` | refused: "For your workloads it needs to be <= 1 ... The current value is 2." |
| `perf sched record`; a tracepoint in `perf record` | refused: "No permissions to read /sys/kernel/tracing//events/sched/sched_switch" |
| `perf sched timehist` on a `--switch-events` file | cannot: "No sched_switch events found." |
| `samply record` | refused: "'/proc/sys/kernel/perf_event_paranoid' is currently set to 2 ... needs to be set to 1 or lower." |
| `bpftrace` (a uprobe on the program) | refused: "Missing CAP_DAC_READ_SEARCH capability, please run bpftrace as the root user." |
| bcc `offcputime`, `offwaketime`, `wakeuptime` | refused: "could not insert 'kheaders': Operation not permitted", then "Failed to compile BPF module" |
| `sysprof-cli` | refused: "Action org.gnome.sysprof3.profile is not registered" |
| `coz run` | refused: "Failed to open perf event ... (current value is 2)", aborted |
| `strace -c`, `-f`, `-T`, `-k`, `--seccomp-bpf`; `ltrace -c -f` | works (programs it starts) |
| valgrind `drd`, `helgrind`, `massif`, `dhat` | works |
| `heaptrack`, jemalloc profiling, `uftrace record -P .` | works |
| GNU time, reading own `smaps_rollup`, `hyperfine`, `poop`, `systemd-run --user --scope` | works |

helgrind finds races and lock-order errors, not waits or holds, so it is not compared. memray is for Python; it is not compared.

**What is lost by the refusals.** perf sched, offwaketime and bpftrace are the usual answers to "who woke this thread"; with
them refused, only strace (by inference) and bloodhound can name who ended a wait in the locks and chain areas, so a win there is a win for an
ordinary user only, and the report says so in those words. bcc's off-CPU tools also cover `epoll` and reads, where bloodhound has
only the unproved mark for a child whose pipe closed. We expect samply would be a strong rival on cost and short threads. Numbers with more rights need the owner
(section 9); no script changes a system setting or uses `sudo`.

## 6. Conditions, versions, what is published

- One machine (AMD Zen 4, 16 CPUs, Linux 7.4). Runs take a lock and wait until under 8 % of the CPUs are busy. One recording at a
  time (a second is refused memory). Fixed power supply; CPU governor read and written down, not changed. No parallel builds.
- A round is dropped only if the machine was busy before it or another recording ran; dropped rounds are logged and counted.
- Versions as in section 4, from one nixpkgs revision that the results name (`nix shell github:NixOS/nixpkgs/REV#TOOL`);
  bloodhound at one commit with the Blood version of `flake.lock`; the programs' source commit.
- Published: every run's values, every command and recipe, the pilot's choices, refusal texts, parsers, the drop log, the
  grades, and the table of losses first. No paths, process IDs, personal or machine names. Recordings stay outside the repository.

## 7. How it is run

To be written in `scripts/compare/`:

| Script | Does |
|---|---|
| `commands.py` | The table of section 4 and the recipes, the only place a command line is written |
| `parse.py` | One parser per report; `--self-test` on saved output |
| `pilot.py` | The choices, written to `settings.json`, committed |
| `accuracy.py`, `cost.py` | Sections 2 and 3 (`scripts/measure/versions.py` is the model for turns and paired differences) |
| `table.py` | Results to Markdown, losses first |

Order: build all; write the new programs and check their truth without any compared tool where possible; `--self-test`; pilot;
commit settings and recipes; review; one area at a time, accuracy then cost; table. Estimated machine time, from the run counts
and not measured: 8 to 12 hours, in blocks of at most 10 minutes per hold of the machine. Valgrind ways take longest.

## 8. Changes after the first run

- None to settings, programs, limits, recipes, the loss rules or bloodhound's source once a scored number is seen.
- A later bloodhound is a new round; the first round's results stay.
- An error in the comparison itself (parser, script, wrong command) may be fixed. It is logged with what was wrong, the commit
  and the tools it touches, and every affected cell of every tool is run again. A parser fix is checked on the others'.
- Anything added later (a tool, a program) is marked as added after the first results.

## 9. Threats and open questions

- The authors of bloodhound wrote the programs, limits and plan; several programs were used to develop it, and its results on them
  are known. The limits are its own targets. A tool's best setting is chosen by people who know bloodhound better.
- One CPU, one kernel, no Intel, no virtual machine. perf's precise sampling differs on Intel.
- `tiny`'s answer comes from instruction latency, not from measurement. Cgroup memory counts page cache.
- Ordinary-user limits shape the result: with more rights the Linux tools do much that is refused here.

For the owner, before the first scored run:

1. Run a second arm with `kernel.perf_event_paranoid=1`, set by you for it (samply, `perf trace -F`, perf kernel stacks, maybe
   coz, beside bloodhound)? It is reported apart.
2. Run a third arm with root (perf sched, perf trace, offwaketime, bpftrace; `perf lock` for kernel locks only), against
   bloodhound as it is? Without it the locks and chain areas compare with strace alone.
3. Who reviews the recipes and writes the new held-out cases?
4. Is a simulated or preloading tool (drd, massif, uftrace, jemalloc) a fair rival for a tool meant to be cheap? The plan
   includes them and prints their cost beside their answers.
