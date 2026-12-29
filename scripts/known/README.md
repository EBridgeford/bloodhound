# Programs with known answers

The programs of docs/profiler-spec.md section 8 (sources in `fixtures/known/`) and the checker that compares what
bloodhound reports with what each program says about itself.

    nix develop -c scripts/known/build                 # into out/known/
    export BLOODHOUND=path/to/bloodhound
    scripts/known/check.py all                         # or names: scripts/known/check.py --list
    scripts/known/check.py --truth all                 # the programs' own numbers against perf, strace and time
    scripts/known/check.py --self-test                 # the checker against a hand-made stand-in and made-up tables

Run them in the devshell. `--truth` gets `perf` and GNU `time` with `nix shell` when they are not on PATH.
The tables are read with `bloodhound query --json`, in `parse_rows` and `query`: a JSON list of objects,
`{"columns", "rows"}` or CSV.

## Truth

Each program appends one JSON line to `$KNOWN_TRUTH` (else stderr). Times are ns: `CLOCK_MONOTONIC` for stops
and lifetimes, the thread or process CPU clock for work.

| Program | Truth | How exact |
|---|---|---|
| `split-c`, `split-rs`, `known-blood split` `[8]` | CPU time in each of four functions (50/30/15/5), and of each thread | Clock read around each call of 1 ms or more. A thread's start and exit are not in it |
| `tiny` | `tiny_a` 25 %, `tiny_b` 75 %; each of 16 multiply lines 6.25 %; instruction counts | Counts exact. Shares follow from instruction latency; they are not measured. perf agrees within 1.2 points |
| `waits` | Every sleep and mutex wait: thread, place, start, length | A bracket around the block, so longer than it by the call and the wake-up (under 0.1 ms on an idle machine). Sleeps also checked against strace |
| `crowd` | CPU time and lifetime (from `pthread_create`) of 3 threads a CPU | Life minus CPU is the time waiting for a CPU, plus the thread's start |
| `pingpong` | 2 × 20000 messages; voluntary switches of each thread | Counts exact. The CPU clock includes part of each switch, which switch records and perf's task clock do not (20 % here), so running time is not judged against it |
| `memory` | CPU time of the same loop over sequential and random slots | The clock. The sequential share varies from run to run |
| `recurse`, `known-blood recurse` | CPU time of each leaf, and under each recursion | The clock |
| `shorts threads` | Threads under 10 ms and their CPU time; total CPU | Process clock minus first thread gives all others. Start and exit are shared evenly among threads to get those under 10 ms |
| `shorts procs` | Process count; `wait4` CPU time of the children | Counts exact. The children's 70/30 split is by construction |
| `io` | 100000 each of read, write, openat, stat, getpid; `/proc/self/io` | Exact. `/proc/PID/io` also counts 5 reads the kernel makes in `execve`, so strace shows fewer |
| `nofp`, `noline`, `stripped` | As split, two levels of callers; no frame pointers | The clock |
| `tree` | 7 processes: parent and CPU time of each | The clock, up to the truth line; a process's exit is not in it |
| `calls-base`, `-often`, `-slow` | CPU time of `target` and `other`, calls made | The clock. No table holds a call count |
| `phases` | futex calls in each of four 2 s phases, at a set rate, so many that tracing runs in windows | Counts exact. The program's clock starts a moment after the run's |
| `deaths` | Output and exit status without the profiler | Exact |

## The chain of waits

`chain` (C) and `chain-rs` check `show chain`: programs whose chain from the end of the main thread is known by
construction (`fixtures/known/chain.c`, `chain.rs`): threads handing on by semaphore, lock and join, a child process, a
sleep, a pipe read (the gap, C only), and threads that run all the time and are on no chain. Checked: the threads in
order; each boundary between the program's two clock reads around the call or exit that hands on (0.1 ms slack, one
clock offset for all, so it holds on a busy machine); the states adding up to the length; the sleep and the gap inside
their calls and, like each step's function against its thread CPU time, within 25 ms or a fifth.

`pipes` checks the one step that is not proved (`fixtures/known/pipes.c`): children in rounds of an epoll wait, some
through a shell, ending early, closing their output and living on, leaving a grandchild on the pipe, two at once, too
short to be read, and a case made so that the wrong child is named (data from one child as another ends). Each round
records which children's pipes it found closed. Checked: no observation in a waker column; no wrong child outside the
made case; most ends observed; the three shares adding up; no piece of another thread than the parent's counted proved.

## Who ended a wait

`wakers` (cases also `wakers-rs`, `wakers-blood`) and `contend` check the tables `wakes` and `locks` and the columns `how`,
`woken_by`, `woken_at`, `waker_function` and `lock` of `events` (docs/profiler-design.md, "Who ended a wait"). They wait for
that feature: `WAKES = True` in `check.py` keeps them out of `gate` and `all` (the gate says "not checked"); naming them
runs them. Set it to `True` when the recorder has it. `--truth wakers contend` needs no profiler.

| Program | Truth: for each wait, who ended it, how, from which function, on which word | Why it is right |
|---|---|---|
| `wakers` | Three mutexes (static, in a static struct, heap), condition variable signal and broadcast, barrier, semaphore ring, join, timeouts, process-shared semaphores, `wait4(pid)` and `wait4(-1)`, EINTR | One thread can end each wait, and acts only after the kernel shows the waiter asleep in it (`/proc/PID/task/TID`: state S, `futex` or `wait4`; the word is its first argument) |
| `wakers-rs` | `Mutex`, `Condvar`, `mpsc`, join of a scoped thread, the end of a scope | The same |
| `wakers-blood` | A `Mutex`, a `Channel`, a task joined | The same |
| `contend` | 8 threads, about 12,000 sleeps each on a lock with one place and with three | Each sleeper has its own bit of one futex word: only the call that returns 1 for that bit can have ended its sleep |

A lock taken back after a condition variable is not in the truth: its holder before is not sure.

`--truth` runs each program twice: once to check that the times and wakers can be (and the counts by phase), once under
`strace -f`, where the kernel's side must agree: each wait is one call of that thread with that return value, and the only
wake calls on the word that woke anyone while it slept (with its bit) are the waker's.

The checks match each wait to its thread's first `futex` or `wait4` event inside the wait's two clock reads, after finding the
one offset between the two clocks. A wrong thread fails wherever it appears. "not traced", "one of several" and "not seen"
are unanswered: none are allowed with one waker in flight; in `contend`'s hot phases the share answered is printed. Margins:
`woken_at` within 0.1 ms of the waker's call. Read into the contract, and checked: a timeout or an interrupted call has no
`woken_by`; a child's wait has no `lock`; `locks.waits` and `total_ns` are those of the events that refer to the lock. Not
checked: the lock of a join, and `waker_function` where a thread's or process's end woke.

The full disk is `ulimit -f` (RLIMIT_FSIZE) on the profiler: an ordinary user cannot make a small filesystem.
