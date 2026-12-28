# Comparing bloodhound with perf, samply and strace

The rules of the comparison, written before any of its runs. Results go in another file. Earlier work had already measured
bloodhound on several of these programs ([profiler-results.md](profiler-results.md)), and used `perf` and `strace` to check the
programs' own answers.

## 1. Programs

The known answer comes from the program's own clock and counters, in the line it writes to `$KNOWN_TRUTH`
([scripts/known/README.md](../scripts/known/README.md)). Built by `scripts/known/build`. "fp" means frame pointers.

| Program and arguments | Language, fp | Known answer | Scored on |
|---|---|---|---|
| `split-c` 1 and 8 threads; `split-rs` 1 and 8; `known-blood split` 1 and 8 | C, Rust: yes. Blood: not in leaf functions | CPU time of four functions (nominal 50/30/15/5) and of each thread | shares |
| `tiny` (10^8 iterations) | C and assembly, yes | Time by latency: `tiny_a` 25 %, `tiny_b` 75 %, each of 16 multiply lines 6.25 %. Exact instruction counts | shares, lines, instructions |
| `leaf-c`, `leaf-rs` | C: none in the leaf. Rust: yes | CPU time under each of two callers | caller shares |
| `recurse`, `known-blood recurse` | C: yes. Blood: as above | CPU time of each leaf and under each recursion | self and total shares |
| `memory` | C, yes | CPU time of the same loop over sequential and random slots | shares |
| `nofp`, `noline`, `stripped` | C, no | As `split`, with two levels of callers. No line information; no symbols | shares; what is said without lines or symbols |
| `calls-base`, `-often`, `-slow` | C, yes | CPU time of two functions; calls made | shares, call counts |
| `waits` | C, yes | Each sleep and lock wait: thread, function, start, length | blocked time, place, order |
| `crowd` (3 threads a CPU) | C, yes | CPU time and lifetime of each thread | running and waiting time |
| `pingpong 20000` | C, yes | 40,000 messages; voluntary switches of each thread | counts, switches, cost |
| `shorts threads 2000`, `shorts procs 1000` | C, yes | CPU time of threads under 10 ms; 70/30 split; number of processes | shares, CPU time, completeness |
| `io 100000` | C, yes | 100,000 each of read, write, openat, stat, getpid | call counts, cost |
| `tree` | C, yes | 7 processes: parent and CPU time of each | process tree |
| `deaths` | C, yes | Output and exit status without any tool | target unchanged |
| 22 programs of `fixtures/agents`, build A | 8 C, 8 Rust (yes, leaves too); 6 Blood | No numeric answer | cost, disk, memory, time to answer only |
| The Blood compiler (release, symbols) building this repository: cold, and after a one-line edit | Blood | Processes started (`strace -f -c` of exec and clone calls), CPU time and wall time of the plain build | completeness, cost, disk, memory, time to answer. Function shares are shown side by side, not scored |

Sizes are the defaults of the sources and of `check.py`; cost runs use `split-c 1 480` (about 10 s). "Cold" is an empty
`BLOOD_CACHE_DIR`; downloaded packages are kept. The repository copy that is built is fixed at one commit.

Where bloodhound is expected to lose, and why (a loss counts whether or not it was expected):

| Program | Why |
|---|---|
| `shorts threads`, `shorts procs` | Threads under 10 ms get too few samples, and the first comes late in a thread's life |
| `tiny` | Its sampler counts cycles on one tight dependent chain, where IBS does not follow instruction latency. It has no operation-count mode for executions |
| `pingpong` | Every switch is recorded and stops are never given up, so cost grows with switch rate |
| `io` | Cost per call when traced. `getpid` is outside the traced set, so its count is "cannot" |
| Programs of about 1 s or less, many short processes | A fixed cost for each run and for each process |
| Disk and memory, against `perf stat` and `strace -c` | Those keep counts only; bloodhound keeps every event |

## 2. Tools and settings

Versions: perf 7.4.0 (`nixpkgs#perf`), samply 0.13.1 (`nixpkgs#samply`), strace 7.3 (devshell), GNU time 1.10, bloodhound at
one commit named in the results, built with `--release`. Each tool has two settings: **ordinary** (what its manual leads a user
to type) and **best** (for the question, chosen as below). `P` is the program with its arguments.

| Question | Tool | Ordinary | Best | Report command |
|---|---|---|---|---|
| Totals | perf stat | `perf stat P` | `perf stat -x, -o F -e task-clock,cycles:u,instructions:u,page-faults,context-switches -- P` | its output |
| Function shares | perf record | `perf record P` | `perf record -e E -F R --user-callchains --call-graph G -- P` | `perf report -i F --stdio --no-children -g none -F overhead,dso,sym --sort dso,sym` |
| Total and caller shares | perf record | `perf record -g P`; refused here, then `-g --user-callchains` (one more step) | as above | `perf report -i F --stdio --children -F overhead_children,overhead,dso,sym --sort dso,sym`; callers: `--no-children -g caller,function` |
| Line and instruction shares | perf record | `perf record P` | `-e ibs_op/swfilt=1/u` for time; `-e ibs_op/swfilt=1,cnt_ctl=1/u` for executions | `perf annotate -i F --stdio -s FN --percent-type=global-period` |
| Processes, threads | perf record | `perf record P` | as for shares | `perf report -i F --tasks --stdio`; `--sort comm,pid -F overhead,comm,pid` |
| Blocked time and place, order | perf record | none: the manual's way is `perf sched`, refused | `perf record --switch-events -e task-clock:u --user-callchains --call-graph G -- P` | `perf script -i F --show-switch-events -F tid,time,event,ip,sym,dso`, then a script of ours: out (not preempt) to in; place is the last sample's stack of that thread |
| Function shares, threads | samply | `samply record P` | `samply record --save-only --unstable-presymbolicate --cswitch-markers -r R -o F -- P` | parser below |
| Call counts | strace | `strace -c P`; with threads or children `strace -f -c P` | `strace -f --seccomp-bpf -e trace=C -c -o F P` | its table |
| Order, length | strace | `strace -f -T -ttt -o F P` | `strace -f --seccomp-bpf -e trace=nanosleep,clock_nanosleep,futex -T -ttt -o F P` | the file, parsed per thread; unfinished and resumed lines joined |
| Place of a call | strace | `strace -f -k -o F P` | best order command plus `-kk` | the first frame in the program's own file |
| Everything | bloodhound | `bloodhound run P`, read from the summary | `bloodhound run P`; `run --calls P` for calls outside `futex` | `bloodhound query --json` on `cpu` with `functions`, `lines`, `wait_times` with `waits`, `calls`, `runs`, `threads`, `processes`, `events`; `show fN --code` for instructions |

`C` is the list of calls the question is about. `--seccomp-bpf` has no effect without `-f` and `-e trace=`.

**samply parser.** Read the profile's JSON. A sample's function is the leaf of its stack, its weight the `threadCPUDelta` (samples
with none are not CPU time). Total share counts a function once per stack. Addresses are named with `llvm-symbolizer` from the
library's path in the profile. Samply is refused here (section 4), so this parser is untested.

**Parsing** of perf output follows `oracle_shares` in `check.py`: `[.]` rows, the function matched by name. A share "among the
named" divides by the sum of the program's known functions; a share "of program code" is the printed one.

**Choosing "best".** By pilot on programs that are not scored, 5 runs each: `split-rs-nofp` (shares of four functions) for `E`
and `R`; it and `frameless deep` (a deep stack without frame pointers) for `N`.
- `E` and `R` for time shares: of `cycles:u`, `ibs_op/swfilt=1/u`, `ibs_op/swfilt=1,cnt_ctl=1/u`, each at 999 and 4999, the lowest
  mean error. Within 0.5 points, the one with less CPU.
- `G`: `fp` for programs built with frame pointers. Otherwise `dwarf,N`, N of 8192, 16384, 32768: the smallest that names the callers
  and loses nothing. `-m 256` (the largest that opens here).
- samply `R`: 1000 (ordinary), and of 999 and 4999 by the same rule.
- Kind of question decides between IBS cycle and operation mode (time or executions), not the result.

The pilot's choices are committed, with the scripts, before the first scored run.

## 3. What is compared

Accuracy: 9 runs of each program and setting, after one discarded. Each run is judged against its own truth line. Reported: median
and range.

| Quantity | Computed as | Right when |
|---|---|---|
| Function, caller, total shares | Points off the known share: worst and mean over the known functions | worst within 2 points |
| Line and instruction shares | Same, over the lines or instructions listed in the answer | worst within 2 points |
| Running and waiting time of a thread | Difference from the thread's clock, as part of its life | within 1 % |
| Blocked time at a place | Each known stop matched to one reported wait; place is the program function that made it | matched within 0.2 ms in start (after one common offset) and length, place equal. Reported: fraction matched, error of the total per place |
| Order of events | Known stops of each thread appear once, in order | all of them |
| Call counts | Reported less known | exact; loader's calls allowed as in `check.py` (0 to +50) |
| Processes, threads | Found less known | exact |
| Target unchanged | Output and exit status | equal |
| Added CPU time | `usage_usec` of a fresh `systemd-run --user --scope` around the whole command, report included, less the plain run's | lower is better |
| Added wall time | Command start to exit, less the plain run's | lower is better |
| Peak memory | `memory.peak` of the scope, less the plain run's (includes page cache of files written); also the largest process (GNU time) | lower is better |
| Disk | Bytes of all files the tool wrote, including perf's build-id cache | lower is better |
| Time to answer | (Recording command's wall less the plain median) plus the report commands' wall | lower is better |
| Steps | Commands typed, a refused one included | fewer is better |
| Many processes | On `shorts procs`, `tree`, the compiler: processes found, records lost, CPU time covered, per-process listing | stated |

Cost runs: `plain` and every setting, taken in turn, each round starting with the next; 9 rounds after one discarded; median,
minimum and maximum. CPU and wall are reported apart.

**Missing answers.** Each cell is one of: a number; **cannot** (the tool has no way, by its documentation); **refused** (needs
rights we lack); **not said** (the output leaves it out and says so). Only a number can be wrong. A number printed is scored even
if the documentation explains why it is off (for example `context-switches:u` reads 0 here). Cannot and refused are counted in
their own columns and are neither wins nor losses on accuracy.

**Ties and noise.** Accuracy: a tie when both are right, and both are also reported in points; if one is right and one wrong, that
is the result. Costs: a tie when the ranges overlap. A round is thrown away only if the load was over 1 before it or another
recording was running; thrown-away rounds are logged. A result that changes side on a repeat of the whole set is reported as both.

**Rules.**
- Settings are those of this file and the pilot. Someone who did not work on bloodhound reviews them before the first scored run.
- No setting, program, tolerance or bloodhound source changes after a scored number is seen. A later bloodhound is a new round,
  with the first round's results kept.
- Every loss is published, expected or not, with the run counts and ranges.
- An error in the comparison itself (parser, script, wrong command) may be fixed. It is logged with what was wrong, the commit and
  which tools it touches, and every tool's affected cells are run again. A fix for one tool's parser is checked on the others'.

## 4. What cannot be done

Checked on this machine as an ordinary user: `perf_event_paranoid` 2, `ptrace_scope` 1, `ulimit -l` 8192 KiB,
`perf_event_mlock_kb` 516, tracefs mode 0700, Linux 7.4.0, perf built without BPF skeletons.

| Command | Result | Why |
|---|---|---|
| `perf stat` (`-x`, `-r`, `-e ...:u`) | works | user code only; `context-switches:u` prints 0 |
| `perf record` default | works | the event has `precise_ip` 0 |
| `-e cycles:u`, `cycles:uP`, `instructions:u`, `task-clock:u`; `-F 999`, `4999` | works | |
| `-e ibs_op/swfilt=1/u`, also with `cnt_ctl=1` | works | |
| `-e cycles:up`, `cycles:upp`, `instructions:up` | refused | invalid argument; not supported |
| `-e ibs_op//u`, `ibs_op//` | refused | only system-wide without `swfilt` |
| `-g`, `--call-graph fp` or `dwarf` without `--user-callchains` | refused | paranoid 2 (kernel call chains) |
| the same with `--user-callchains`; `dwarf` up to 65528 | works | large sizes and small `-m` lose chunks |
| `--call-graph lbr` | refused | with `--user-callchains`: no branch stack on this event |
| `-m` of 512 pages or more | refused | locked-memory limit. 256 opens on an idle machine |
| any recording while the same user records something else | may be refused | "Permission error mapping pages" at default `-m` |
| `perf record --switch-events` | works | |
| `perf record -a` | refused | paranoid 2 |
| `perf record --off-cpu`, `perf lock contention -b` | cannot | this build has no BPF skeletons (and BPF is off for users) |
| `perf trace`, `perf sched record`, `perf lock record`, tracepoint events | refused | tracefs is root only |
| `samply record` (any options) | refused | it requires `perf_event_paranoid` 1 or lower |
| `strace -c`, `-f`, `-T`, `-ttt`, `-w`, `-k`, `-kk`, `--seccomp-bpf` | works | programs it starts itself |
| `systemd-run --user --scope`, `cpu.stat`, `memory.peak` | works | |

By their own documentation: `perf stat` gives totals only, no places. `perf record` samples; it counts no calls. `strace` sees
system calls and signals, not CPU use by function, and nothing of a wait that is not a call (page fault, preemption). samply
is a sampling profiler; it counts no calls. bloodhound has no kernel code, wake-ups, per-wait CPU queue time, or calls
outside its set without the admin helper.

**samply and refused perf commands.** Running them needs an administrator. The first round runs as above and reports them
refused. A second arm, only if the user sets `kernel.perf_event_paranoid=1` for it, runs samply, perf and bloodhound together and is
reported apart. No script changes system settings. `perf trace`, `sched` and `lock` would need more still and are not run.

## 5. Threats

- One machine: AMD Zen 4, one kernel, no Intel, no virtual machine. perf's precise sampling differs on Intel.
- The authors of bloodhound wrote the programs, the tolerances and the comparison. Several programs were used to develop it, and
  some were written around what it records. Its results on them were already known; the other tools' were not.
- The tolerances are bloodhound's own targets.
- `tiny`'s time answer comes from instruction latency, not from measurement.
- A tool's best setting is chosen by people who know bloodhound better than that tool.
- Ordinary-user limits shape the result: with more rights perf does much that is refused here.
- Cgroup memory includes page cache, which favours tools that write little.

## 6. How it is run

To be written in `scripts/compare/`:

| Script | Does |
|---|---|
| `commands.py` | The table of section 2, the only place a command line is written |
| `parse.py` | One parser for each report command; `--self-test` on saved samples of output |
| `pilot.py` | The choices of section 2, written to `settings.json`, committed |
| `accuracy.py` | Section 3's accuracy runs |
| `cost.py` | Cost, disk, memory and time to answer |
| `table.py` | Results to Markdown, with losses first |

Order: build all; `parse.py --self-test`; pilot; commit settings; review; accuracy; cost; table. Recordings stay outside the
repository; results carry no paths, process IDs or machine names.

The machine is quiet: load under 1, one recording at a time (a second one is refused memory), fixed power supply and CPU governor,
noted in the results. Programs are not run in parallel.

Estimated machine time, from the run counts: cost is 10 rounds of about 8 ways over 6 known programs, 22 agent programs and the
compiler twice, about 3 to 4 hours. Accuracy is 10 runs of about 30 program cases by up to 6 settings, about 1 to 2 hours. Pilot
about 15 minutes. In all 5 to 6 hours; the samply arm about 2 more.
