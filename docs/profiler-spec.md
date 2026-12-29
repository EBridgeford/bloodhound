# Profiler spec

A general profiler for Linux programs, written in Blood. This is a new design. It does not follow `docs/design.md`, and
nothing here had been built when it was written. Numbers marked **measured** come from throwaway tests on one machine (Ryzen 7 8745HS, Linux
7.4.0, `perf_event_paranoid` 2). Numbers marked **target** are goals.

## 1. Goal

Three parts, in the user's words: the best binary profiler there is, lightweight and accurate, and easy for agents to use.

> `bloodhound run ./app` records where a program's time went and makes every part of it easy to look up. It is cheap and
> simple enough to run as often as the tests.

**It measures; it does not interpret.** It may count, add, sort, subtract and state how precise a number is. It never says what a
number means, whether it is good or bad, what caused it, or what to do. That is the agent's or the person's job.

Underneath, for any Linux x86-64 program with symbols: account for every thread's time, name the code responsible, and keep
events in order, using as little extra CPU as possible and never more than 5% normally, 16 MB of memory and 250 MB of disk an hour.

**"Best" means measurable.** On every program in section 8, it must be at least as correct as `perf`, samply and `strace`
used as their manuals advise, at no higher cost, and it must take fewer steps to reach the same fact.

## 2. Scope

- **In:** programs we start and running programs we attach to; all their threads and child processes; Blood, Rust, C and C++.
- **Out for now:** macOS, Windows, ARM, GPUs, code generated at run time (JIT), and Blood-specific facts (tasks, channels,
  ownership). The format must leave room for the Blood facts.
- **Pure Blood:** no C files and no outside programs at run time. Calls to the system C library are allowed. Tests may use
  `perf`, `strace` and LLVM's tools to check results.

## 3. Pass conditions (targets)

| # | Property | Pass condition |
|---|---|---|
| P1 | Complete | For each thread, running + waiting for a CPU + blocked equals its lifetime within 1% |
| P2 | Accurate | Each function's share is within 2 points of the known answer on the programs in section 8 |
| P3 | Ordered | Every recorded stop, start and wait appears once, in order, with nanosecond times |
| P4 | Cheap | On ordinary programs, counting the profiler's own CPU: at most 1% for CPU samples and counts, and at most 5% with waits traced. For runs of about a second (reference: the compiler's edit build, 1.0 s of wall and 2.05 s of CPU time) about 10% is accepted: the user's decision of 29 December 2026, since most of that cost is samples, names and fixed work, and the savings left are small. It does not cover programs that pass 5% for other reasons, such as constant thread switches. Lower is always better. Above 5%, reduce detail and say so |
| P5 | Small | At most 16 MB of memory for stored data. Disk averages at most 250 MB an hour, with the first 250 MB available at once |
| P6 | Fast | Report ready within 100 ms of exit for a 10-second run |
| P7 | Honest | Every number is marked exact or sampled, with its precision. Nothing is inferred. Every loss or reduction is recorded and shown |
| P8 | Safe | The target's output, exit code and signals are unchanged. A profiler failure never stops the target |
| P9 | Simple | No setup, flags or config for a useful first answer. Everything after the program's name belongs to the program |
| P10 | Queryable | Any saved run answers a question in under 100 ms without rerunning, and accepts read-only SQL |
| P11 | Sufficient for agents | An agent that has seen only the skill works out the planted cause in at least 9 of 10 cases, in at most 3 commands and 2,000 tokens of output |

"Ordinary" excludes programs that mostly switch threads. Those are reported separately and may exceed 5%.

## 4. What is recorded

| Data | Ordinary user | With the admin helper | Kind |
|---|---|---|---|
| CPU time by function, line, instruction | Program code. Kernel time is given as one separate number | Also kernel code | Sampled |
| Call stacks | Program side | Also kernel side | Sampled |
| Recent branches (last 16 on this CPU) | Yes | Yes | Sampled |
| Cache and branch misses, memory delay | Yes | Yes | Counted or sampled |
| Thread stops and starts, pushed off or blocked | Yes | Yes | Exact |
| Time waiting for a CPU | Thread total | Per wait | Exact |
| Code at a wait | Exact stack for traced calls, else last sample before it | Exact stack | Exact / sampled |
| Which thread woke which | Waits in `futex` and `wait4` (and `waitid` with `--calls`), and only when proved | Yes | Exact |
| Syscalls | `futex` and `wait4` by place, with timing; read/write totals for the whole program. With `--calls`, a wider set by place. Any other call is listed as not recorded | Every call, with timing, at lower cost | Exact |
| Page faults, with address and code | Yes | Yes | Exact |
| Disk and network delay per request | No | Yes | Exact |
| Allocation calls | No | Opt-in (`run --allocs`): the C library's allocator, hardware breakpoints in windows | Estimated, with ranges |
| Energy | No | Whole chip only, never split by program | Exact |

The ordinary mode must be useful alone. Its report lists what it could not see and why.

## 5. How it is collected

1. **CPU samples.** Use the CPU's precise sampling where it exists. On AMD this is IBS with its user-only filter. Use its
   cycle mode for time and its operation mode for how often code ran. Fall back to ordinary cycle sampling, then to a timer,
   and name the method in the report. Default rate: 1,000 a second for each busy CPU.
   - Measured on a loop whose instructions run equally often: ordinary sampling put 76% of samples on one instruction.
     IBS operation mode gave most instructions about 8%, which is right.
2. **Thread stops and starts.** Kernel switch records, about 0.6 µs each (measured).
3. **Exact code at a wait, without admin.** Two ways, joined to the switch records:
   - `futex` is traced with its call stack, on by default. Most blocked time in threaded programs is there.
   - A thread that has been blocked for 5 ms has its stack read from outside, without stopping it. A stack that cannot be proved
     to belong to that wait is not used.
   `--calls` traces a wider set of calls with exact counts, times and places. It costs more, and its output says how much. The kernel's
   ID for a call is listed only for root, so it is worked out from the kernel's own symbol order, verified by counting a known number
   of calls, and kept for the current boot. Without it the run still works and says what is missing.
4. **Admin helper, optional and later.** A small separate program holding `CAP_PERFMON`, `CAP_BPF` and `CAP_SYSLOG`, limited to
   one group. It checks that the caller owns the target, because these capabilities skip the kernel's own check. It opens a fixed
   set of events and probes for that target, hands them to the profiler and exits. It accepts no code, reads no binaries and
   writes no files. The profiler itself has no privileges.
5. **Stacks without frame pointers.** Copy part of the stack and decode it with the program's unwind tables. This costs
   more, so it is used only for code that needs it.

## 6. How it is stored

One directory per run: an append-only log, and a SQLite file with the totals. Three parts share the same stack numbers.

- **Stack table.** A tree of call sites. The exact instruction is stored beside the tree. Recursion is folded, with a mark.
  At its size limit the whole table is written out and a new one starts, so no stack is folded into its caller.
- **Totals.** Counters on tree nodes, histograms of wait times, and the 100 slowest events in full. They cover the whole run.
- **Ordered log.** Half-second blocks, each compressed and readable alone. An event is a stack number, the time since that
  thread's last event, and a duration for waits. Measured: about 5 bytes an event.

Each block has a checksum. The block being filled lives in a shared memory-mapped area, so it survives the profiler being
killed. Names and lines are added at the end, only for code that appeared, so a profile stays readable after the program is
rebuilt. If the profiler is killed first, names are added when the run is opened, provided the same binary still exists.

### Budget

250 MB an hour is about 69 KB a second, or roughly 14,000 events a second. **There is no limit per run**: a day at the full
rate is 6 GB. When a run is over the average, detail is given up in this order:

1. Take fewer CPU samples.
2. Turn ordinary blocks into totals. Keep the start, the latest part, and the blocks around the slowest events.

Stops and waits are therefore the last thing reduced. If the disk is nearly full or a write fails, the log stops, the
totals continue in memory, and the report says so.

Saved runs are kept up to 10 GB in total, then the oldest are deleted. The latest run is never deleted. Environment variables are
never recorded; program arguments are.

## 7. How it is used

The recorded facts and the ways to look them up are the product. Collection and storage exist to serve them.

### Five commands

| Command | Gives |
|---|---|
| `bloodhound run PROGRAM ARGS...` | Runs the program, saves the profile and prints a short summary of it |
| `bloodhound show [RUN] [ID]` | The summary again, or everything recorded about one function, wait or thread. A wait's page says how its waits ended and on which locks |
| `bloodhound around ID` | What every thread was doing just before and after one event, how its wait ended, and what the thread that woke it had been doing |
| `bloodhound diff A B` | The same numbers from two runs, side by side, with the difference |
| `bloodhound diff --runs N 'A' 'B'` | N recorded runs of each command, in turns after a warm-up, then their `diff` |
| `bloodhound query "SQL"` | Anything else |

Rows have short IDs, such as `f1` (function) and `w1` (wait), that every command accepts.

### The summary

It goes to stderr after the program ends, in at most 2 KB. An invented example:

    r42  2.14 s wall  4 threads  exit 0
    thread time: running 5.02 s, waiting for a CPU 0.11 s, blocked 3.43 s
    running, sampled (4,980 samples)
      f1  58.1% ±1.4  parse_row  src/csv.rs:210
      f2  12.0% ±0.9  hash_key   src/map.rs:77
    blocked, exact times
      w1  2.05 s  311 times  last sample before: flush  src/log.rs:41
      w2  0.90 s    4 times  last sample before: main   src/main.rs:19
    not recorded: syscalls, wake-ups in other calls, uncontended locks, kernel code

- Rows are sorted by time. The order is not a judgement, and rows left out are counted.
- Every number carries its precision: exact, or sampled with a range. The range covers sampling only. How much the program
  varies from run to run is a separate number, given only when there are several runs of it, and otherwise "one run".
- Where something was not seen, the summary gives the nearest recorded fact and calls it that ("last sample before"). It does
  not infer.
- It says what was not recorded and why, because a missing fact is easily read as a zero.
- There are no findings, verdicts, causes, severities, advice or suggested next commands, and no comparison unless asked for.

`diff` prints both values, the difference, the number of runs behind each and their spread. It does not say faster, slower or
significant.

### Queries

Agents already know SQL, so it is the general query language instead of a new one. The tables are few and documented by
`bloodhound query --schema`: `runs`, `functions`, `lines`, `stacks`, `waits`, `threads`, `events`. Each value has a column saying
exact or sampled. Queries cannot write. Output is capped, and says how many rows were left out.

Storage: the ordered log stays in its own compressed files, and the totals are ordinary tables in a SQLite file that any SQLite tool
can open. `events` and `stacks` are read from the log when a query names them, for the time range asked for. How each number is made, the tables
and the command line are in [profiler-design.md](profiler-design.md).

### Agents

- **Command line plus a short skill is the main route.** It works for any agent that has a shell, and people use the same commands.
  The skill is at most 2 KB: the commands, what each number means, and how each is measured, including its known limits. It
  does not teach diagnosis.
- **MCP is a thin wrapper** over the same commands, for agents without a shell. It adds no features.
- All commands have `--json`. Names, text and paths taken from the target are data, never instructions.

### Part of the development cycle

`bloodhound run cargo test` profiles a test run with nothing else to learn. The program's exit code is passed through. Pass or fail
limits are not built in: a project that wants one writes it as a query in its own tests.

## 8. Programs with known answers

Built in Blood, Rust and C where the language allows. The known answer comes from the program's own counters and clock.

| Program | Checks |
|---|---|
| Loop calling a tiny function | P2, per instruction. Ordinary sampling fails this |
| Fixed split of work between functions | P2 |
| Sleeps and lock waits of known length | P1, P3 |
| More busy threads than CPUs | P1: queued time is not reported as blocked |
| Two threads passing numbered messages | P3, and the worst-case cost |
| Random memory reads against sequential ones | Memory delay |
| A known number of each syscall | Syscall counts with the helper |
| Deep recursion | Folding, without losing totals |
| Thousands of short threads and processes | Nothing missed silently |
| Abort, segfault, SIGKILL of target and of profiler | P8, crash safety |
| No frame pointers; no line information; no symbols | Fallbacks are named |
| One-hour busy run; full disk | P5, P7 |

### Agent tests

These check that the facts are sufficient and are read correctly. The tool is not expected to name a cause.

Take real programs and plant a known problem: a slower algorithm, a lock held too long, a small read repeated many times, a missed
cache, or no change at all. Give a fresh agent the skill and the question "why is this slower?". Score the cause the agent names, the
commands it used, the tokens it read, and whether it reports a problem when there is none. Run the same cases with `perf` for
comparison. When an agent fails, find out whether a fact was missing, hard to find or misread.

## 9. Evidence so far

From a 23.6-second run of `blood check` (19 threads, 230,003 events, 1,000 samples a second), computed after the run:

| Stored | Size | Per hour at that rate |
|---|---|---|
| Full stack with every event, uncompressed | 53.6 MB | 8 GB |
| Ordered log | 1.16 MB | 178 MB |
| Ordered log and folded stacks | 1.83 MB | 279 MB if new stacks keep appearing |

- Keeping 32,768 tree nodes, 92.9% of events kept their full folded stack.
- Two threads only passing messages: about 191,000 events a second, 1.4 GB an hour. Recording switches slowed a similar
  program by 25 to 29%.
- Sampling at 1,000 a second cost 0.2 to 0.4% CPU, not counting the reader.
- Precise sampling works for an ordinary user across threads and child processes: 1,599 samples over 8 threads, and 4,824 over 4
  processes, none lost.
- Tracing blocking calls as an ordinary user gave exact stacks for 97.9% of blocked time in a cold `blood check` (77.9 of 79.5
  thread-seconds). The throwaway Python reader was too slow and lost 313,982 records, which are part of the remainder.
- Counting syscalls as an ordinary user matched `strace` exactly where the count is fixed: 50,026 reads in one program, and 6,128 reads,
  6 waits and 1 sleep across a shell and its children. Counting cost about 0.3 µs a call; recording time and stack about 1.4 µs.

### Stage A

Full results and method: [profiler-stage-a.md](profiler-stage-a.md). They replace the figures above where they differ.

- Live cost on `blood check`, recorder included: +1.3% for CPU samples, +2.1% with stops and long waits read from outside, +4.3% with
  `futex` traced as well. The last gave exact stacks for 99.95% of blocked time and lost nothing.
- Tracing 14 blocking calls cost +12.1%, so the plan in section 5, step 3, is too expensive as a default.
- Programs that mostly switch threads cost +9.5% and +18.7% with `futex` traced.
- Queries on an hour of data took under 100 ms. Writing one SQLite file during the run was much slower than a log file with a
  separate totals file.
- Agents named the right cause in 33 of 36 trials with no false alarms. About a third of the trials read more than 2,000 tokens.

## 10. Not known yet

Ordered by how much each could change the design.

1. How to sample threads that live less than about 10 ms. With a fixed period they are mostly missed, and `perf`'s adaptive rate
   misjudges them. P2 cannot be met for such programs yet.
2. Whether the IDs for tracing can be found reliably on other kernels.
3. How to keep the cost down on programs that mostly switch threads. The cost limiter that was tried did not hold its limit.
4. How to show that a function is called more often, not that each call is slower. Agents failed the one case that needed this.
5. Whether memory, disk and the stack table hold over a real hour. Only a synthetic hour was tested.
6. The cost of decoding stacks without frame pointers during a run.
7. Whether agents do as well on larger programs, with other models, and without two builds to compare.
8. How precise sampling behaves on Intel and in virtual machines. Nothing was tested there.

## 11. Decisions

| Decision | State |
|---|---|
| General profiler first, Blood-specific analysis later | Made by the user |
| Exact order is kept, not opt-in | Made by the user |
| 250 MB an hour | Made by the user |
| No limit per run | Made by the user |
| Easy to query, and a routine part of development for agents | Made by the user |
| The profiler measures and does not interpret | Made by the user |
| Command line and skill first, MCP after that | Made by the user |
| SQL as the general query language | Accepted with stage A's design |
| Syscalls are tracked accurately | Made by the user |
| The admin helper is deferred; the first version works without it | Made by the user |
| Up to 5% extra CPU is acceptable, lower is always better | Made by the user |
| Keep the newest 10 GB of runs | Made by the user |
| Old code is deleted once its replacement passes | Made by the user |
| Linux x86-64 first, starting with AMD | Made by the user |
| 16 MB of memory | Made by the user |
| `futex` tracing is on by default, with outside stack reads for waits over 5 ms | Made by the main session, within what the user allowed |
| Default: `futex` calls exact by place and read/write totals for the whole program. Other calls are listed as not recorded, never as zero. `--calls` records a wider set and states its cost | Made by the main session, within what the user allowed |
| A log plus a SQLite totals file; a full stack table is written out, not folded; program code and kernel time kept apart; CPU time in threads too short to sample is stated | Accepted by the main session after stage A |
| Stage A accepted | Main session, after its own rerun: +1.4% for CPU samples, +4.2% with waits traced, nothing lost, 99.93% of blocked time exact |

## 12. What to reuse from Bloodhound

Line counts exclude tests. The tests of the packages marked "keep" and of `perf` and `symbolize` pass (138 of 138, Blood 0.0.23).

| Package | Lines | Plan |
|---|---|---|
| `elf`, `dwarf`, `unwind`, `demangle`, `disasm` | 6,242 | Keep. They read binaries and know nothing about reports. `demangle` must stop depending on `model` |
| `sys` | 1,010 | Keep: starting a program held before it runs, signals, ring buffers |
| `perf` | 1,723 | Adapt. Keep the event setup and record decoder. Add precise sampling, branches, memory delay, fault addresses and attaching |
| `symbolize` | 528 | Adapt to the new stack table |
| `model`, `capture` | 5,180 | Take the stack tree, the process tree and the unwinding step. Drop the raw logs, the sealing step and the Arrow tables |
| `bpf`, `bpfasm`, `bpf_tool` | 3,547 | Set aside for the admin helper |
| `analyze` | 2,948 | Drop: findings, verdicts and summaries |
| `cli` | 8,584 | Drop and rewrite as five commands. The MCP transport and pprof export may be worth copying |
| `binfacts` | 964 | Drop: it reports on binaries, not on runs |
| `skill/` | - | Drop and rewrite in at most 2 KB |

The old code stays until its replacement passes section 8. Git history keeps it after that.

## 13. Work plan

The first round ends after stage C, with a report. The rest of the first version follows only if the user asks for it.

**Stage A, risk tests.** Throwaway programs in Blood, outside the packages. Each gives a number and a yes or no.

1. Live cost: read the kernel's records, build the tree and write the compressed log during a run. Pass: P4 and P5 on `blood check`.
2. Wait tracing: exact stacks with nothing lost, on `blood check` and on the message-passing program, as cheaply as possible.
   Pass: at most 5% extra CPU on `blood check`.
3. Storage: whether one SQLite file written with `pkg/bsqlite` meets P10, and what it costs to write.
4. Agents: whether fresh agents read the summary in section 7 correctly, using mock-ups made from real recordings of programs with
   planted problems, including some with none.

**Stage B, the core.** `run`, `show`, `around`, `diff` and `query`, as far as stage C needs them, built on what stage A showed.

**Stage C, use it on the Blood compiler.**

1. Build the compiler from its v0.0.25 source, in release mode with symbols.
2. Record that compiler while it builds bloodhound: cold (empty cache), and warm (after a one-line edit).
3. Find one place to improve, from the recorded facts.
4. Change the compiler, rebuild it and measure again.

A change counts only if runs of the old and new compiler, taken in turn, show it beyond their own spread, the compiler's relevant
tests pass, and the program it builds still passes its tests. "No improvement found" is an acceptable result. The compiler change
stays local: Blood does not take outside pull requests.
