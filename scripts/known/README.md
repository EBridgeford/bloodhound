# Programs with known answers

The programs of docs/profiler-spec.md section 8 (sources in `fixtures/known/`) and the checker that compares what
bloodhound reports with what each program says about itself.

    nix develop -c scripts/known/build                 # into out/known/
    export BLOODHOUND=path/to/bloodhound
    scripts/known/check.py all                         # or names: scripts/known/check.py --list
    scripts/known/check.py --truth all                 # the programs' own numbers against perf, strace and time
    scripts/known/check.py --self-test                 # the checker against a hand-made stand-in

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

The full disk is `ulimit -f` (RLIMIT_FSIZE) on the profiler: an ordinary user cannot make a small filesystem.
