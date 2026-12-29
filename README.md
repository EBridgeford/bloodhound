# bloodhound

One tool that shows as much as possible about where a compiled program spends its time.

This is an experiment I've been meaning to run:

1. Performance profiling is spread out across a series of standard tools (perf, strace, heaptrack, etc.).
2. Which makes it annoying, not difficult, just "not trivial", to get a full picture of what's going on.
3. The full picture changes how you optimize code.
   - fn A taking 10% of the time could be a symptom of 1) A being slow, 2) A being called more often than you expect, or 3) A waiting on something.

By making it trivial I hope to unlock the ability for agents to have a much easier time hill climbing performance problems.

bloodhound is a profiler for Linux x86-64 programs, written in [Blood](https://github.com/anomalyco/blood). It records a
program once, as an ordinary user, and answers questions about that run and others. It measures; it does not say what a
number means.

## Install

With Nix:

```text
nix develop -c just build        # out/bin/bloodhound
```

It needs `perf_event_paranoid` at 2 or lower (the usual default). Names and lines need a program built with symbols.
Frame pointers are not needed: without them the stack is copied and decoded with the program's unwind tables.

## First use

```text
$ bloodhound run out/fixtures/rfx mixed 2
r1  2.08 s wall  13 threads  11 processes  exit 0  out/fixtures/rfx mixed 2
thread time, exact: running 1.96 s, pushed off CPU 5.7 ms, blocked 152.5 ms
running, by the kernel's clock tick: 1.91 s in program code, 46.4 ms in the kernel
counted, exact: 17,280,803,290 instructions, 8,624,458,809 cycles, 177,911 cache misses, 369,403 branch misses, 10,895 page faults
read calls 132 (96.9 KB), write calls 64,883 (40.1 MB), whole process tree, exact
running time by program, exact:
  p1  1.94 s  99.2%  rfx mixed 2  3 threads
  p2  15.2 ms  0.8%  true: 10 processes, the longest 2.1 ms
program code by function, sampled (1,732 samples, precise (AMD IBS)): own code, with callees
  f1  68.5% ±2.2  68.5%  rfx::hot_spin  ./src/main.rs:110
  f2  19.7% ±1.9  19.7%  rfx::warm_spin  ./src/main.rs:115
  f3  10.0% ±1.4  10.0%  rfx::cold_spin  ./src/main.rs:120
  f4  1.6% ±0.6  1.6%  rfx::buffered_writes  ./src/main.rs:88
  32 more functions, 0.2%
blocked by place, exact times:
  w1  100.9 ms  10 times  longest 10.1 ms  clock_nanosleep  rfx::sleepy < rfx::mixed < rfx::main
  w2  25.6 ms  21 times  longest 7.8 ms  (call not known)  rfx::faults < rfx::mixed < rfx::main (last sample before)
...
not recorded: counts and places of other system calls that did not block, wake-ups, kernel code, disk and network delays
```

The summary goes to stderr; the program's own streams, exit code and signals pass through. Then look things up:

```text
bloodhound show w1            # the stack of a wait, its lengths, the threads
bloodhound show f1            # a function's lines and call sites: file, line, whether in a loop
bloodhound show t1            # the main thread over time; --from 1 --to 2 --slices 40 for a part
bloodhound show r1 r2 f1 --code   # its instructions with the samples on each
bloodhound around w1 r1       # what every thread did around the longest wait
bloodhound diff r1,r3 r2,r4   # several runs a side: medians and spread
bloodhound diff --runs 5 'prog old' 'prog new'   # record 5 of each, in turns, and compare
bloodhound query "SELECT * FROM threads"       # read-only SQL
bloodhound query --schema     # or --schema TABLE for one table
```

`--json` gives the same facts as JSON. The agent skill is [skill/bloodhound/SKILL.md](skill/bloodhound/SKILL.md). Runs are
saved under `$BLOODHOUND_HOME` (default `~/.local/state/bloodhound`).

## What it records

- Per thread: time running, blocked and pushed off the CPU (exact), and CPU samples of the program's own code by
  function, line and stack.
- Blocked time by place. The stack is exact for traced `futex` calls and for long waits read from outside; otherwise it is
  the last sample before the wait, and says so.
- Instructions, cycles, cache and branch misses, page faults, and read and write totals for the process tree.
- With `--calls`, a wider set of system calls by place.

It does not record kernel code by function, wake-ups, disk or network delays, or allocation calls. The summary of a run
lists what that run did not record.

## Limits

- Linux x86-64 only. No ptrace, no code injected into the target.
- Threads that run for under about 10 ms get few or no samples. Their CPU time is exact and reported.
- A program that mostly switches threads, starts very many short threads or processes, or makes very many small calls
  costs more than 5% to record. Detail is reduced and the run says so, but thread stops and starts are always kept.
- A storm of `futex` calls can lose some of their records. The summary gives the number; thread times stay exact.
- Only tried on AMD Zen 4 with Linux 7.4.

## Cost

The recorder estimates its cost as it goes and reduces detail to hold it under 5% of the program's CPU time. What it
really cost, how accurate it was and which targets it missed is in [docs/profiler-results.md](docs/profiler-results.md).

## Development

```text
nix develop -c just test       # blood check, blood test, then scripts/test.d/*.sh
```

Some scripts need `/dev/kvm` (they test the eBPF package in a VM, [docs/vm.md](docs/vm.md)) and skip without it. The
design is in [docs/design.md](docs/design.md), the profiler's contract in [docs/profiler-design.md](docs/profiler-design.md).
