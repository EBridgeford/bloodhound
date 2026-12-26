---
name: bloodhound
description: Use when asked why a program is slow, what syscalls or functions dominate a run, whether a change made it faster, or to profile a test suite such as cargo test or blood test. Runs the program under bloodhound (perf tier, unprivileged) and reads the summary and the SQLite DB it writes.
---

# bloodhound

bloodhound observes a compiled program from outside (no ptrace, nothing injected) and writes one SQLite DB per
run plus a JSON summary. Use it to find hot functions and off-CPU time, then change the code, rerun, and
compare.

## Run a program

```sh
bloodhound run --json - -- ./target/release/app --input big.csv     # summary on stdout
bloodhound run --label parse --db out/bloodhound/parse.db -- cargo test -q parser
```

- `--` separates bloodhound's options from the command. The program's stdout and stderr pass through.
- The exit status is the program's (128 + signal when it was killed).
- Default DB: `out/bloodhound/<label>-<n>.db`; the summary is also written as `<db>.summary.json`.
- For a test suite, observe the test binary, or `blood build` a test program and observe that. Observing
  `cargo test` observes the harness and its children (inherit), so it is one run.

## Read the summary

`bloodhound run` prints `bloodhound.summary.v1`. Read these keys in order:

1. `headline`: wall, CPU, faults, context switches, off-CPU time, samples.
2. `findings`: each has a stable `code` (for example `cpu.hot_function`, `syscall.small_io`,
   `offcpu.blocking`, `mem.page_faults`). `docs/findings.md` says what each code means and how to fix it.
3. `hot_functions`: self and total share of on-CPU samples. `top_syscalls` when syscall data exists.

A `data.collector_missing` finding is informational: it says which counters did not open on this host, and why.

## Drill into the DB

`sqlite3 out/bloodhound/<label>-<n>.db`, then:

```sql
-- hottest functions, with file:line (on-CPU)
SELECT function, location, self_pct, total_pct FROM hot_functions LIMIT 10;
-- syscalls by count, then by time
SELECT name, calls, errors, avg_ns, bytes FROM top_syscalls ORDER BY calls_rank LIMIT 10;
SELECT name, total_ns FROM top_syscalls ORDER BY time_rank LIMIT 10;
-- flamegraph input: folded stacks, hottest first (feed folded and count to flamegraph.pl)
SELECT folded, count FROM folded_stacks WHERE kind = 'on_cpu' ORDER BY count DESC LIMIT 20;
-- time blocked, by function
SELECT function, self_weight FROM off_cpu_functions LIMIT 10;
```

`docs/schema.md` has the full table list and more queries. Each block there runs against a real run.

## Improve, rerun, compare

```sh
bloodhound run --label base --json base.json -- ./app ...         # before
# ...change the code...
bloodhound run --label cur --baseline base.json --json cur.json -- ./app ...
bloodhound diff base.json cur.json                                # verdicts per metric
```

- `diff` gives `better`, `worse` or `same` per metric, worst regression first. A change within
  `max(5 % of the base, a floor)` is `same`. Wall and CPU time are noisy: compare on an idle machine, run
  each side two or more times, and trust a change only when it repeats.
- Counts (syscalls, faults) are stable; trust them first.

## Privilege tiers

- **perf** (unprivileged, `perf_event_paranoid` <= 2): on-CPU sampling with user stacks, counters, off-CPU
  spans. This is what `bloodhound` does today. `bloodhound doctor` says whether it works here.
- **eBPF** (CAP_BPF + CAP_PERFMON): per-syscall counts, latencies and bytes, off-CPU stacks by function.
  **Not integrated yet.** Without it, syscall sections are empty and `off_cpu` is approximate: the blocked
  stack is the thread's last on-CPU stack. A `collector_missing` finding for `ebpf` is expected.
- Symbols need debug info (`-g` or `--symbols`). Without it, functions show as `module+0xOFFSET`.

## Known limits

- The leaf of a hot loop is attributed by DWARF line, so a function whose hot code is inlined from a library can
  show the library's file:line. Use `user_file`/`user_line` (the user-code site) to open the source; `location`
  is the pc's line. `inlined_into` names the function that contains the inlined one.
- An inlined callee is the self function; its caller shows in `total_pct` (not in `self_pct`).
- Ctrl-C or SIGTERM to bloodhound is forwarded to the program; bloodhound waits for it and still writes the DB and
  the summary (`signalled` = 1). Its exit is 130 or 143.
