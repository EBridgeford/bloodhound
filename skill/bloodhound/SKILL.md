---
name: bloodhound
description: Use when asked why a program is slow, what syscalls or functions dominate a run, whether a change made it faster, or to profile a test suite such as cargo test or blood test. Runs the program under bloodhound (perf tier, unprivileged), then reads the run directory it writes with bloodhound's query commands.
---

# bloodhound

bloodhound observes a compiled program from outside (no ptrace, nothing injected) and writes one run directory per
run: Arrow tables, a manifest and a JSON summary. Use it to find hot functions and off-CPU time, change the code,
rerun, and compare.

## Run a program

```sh
bloodhound run -- ./target/release/app --input big.csv     # summary on stdout; exit status is the program's
bloodhound run --label parse --out runs -- cargo test -q parser
```

- The run directory is `runs/<run_id>/`, with `run_id = <label>-<UTC>-<4 hex>` (`--out DIR` changes the root).
  `runs/last` names the newest run, so `last` works in every query command.
- Layout: `summary.json` (headline, hot functions, findings), `manifest.json` (table row counts), `tables/*.arrow`
  (facts and dimensions, readable by pyarrow and polars), `sketches/`. The raw capture is deleted after sealing;
  `--keep-raw` keeps it.
- Flags: `--label NAME`, `--hz N` (sampling rate, default 999), `--counter-ms N` (counter period, default 100),
  `--baseline SUMMARY.json` (adds a diff section), `--no-offcpu`, `--fault-stacks`, `--quiet`.

## Query a run (compact JSON, each well under a second)

- `bloodhound report RUN`: the run's `summary.json`.
- `bloodhound top RUN [--kind function|off_cpu|syscall] [--by self|total|count|time] [-n N] [--from-ms MS] [--to-ms MS]`: the
  hottest rows. Each row has `function_id` and `stack_id` (its heaviest stack: `explain` takes it). `--from-ms`/`--to-ms`
  rank only that window (ms from the run's start). `--kind syscall` needs the eBPF tier.
- `bloodhound explain RUN STACK_ID [--kind on_cpu|off_cpu]`: one stack as frames, root first, with `file:line`, the
  `user_file`/`user_line` (the program's own code) and each node's own and subtree shares.
- `bloodhound hot-path RUN [--min-pct P] [-n N]`: where the time goes in one call. It follows the heaviest function while it
  keeps P % (default 80) of its parent, then lists the N heaviest functions where it stops (`fanout`).
- `bloodhound hist RUN NAME [--kind syscall|function|phase]`: count, min, p50, p90, p99, p999, max and total (ns) of one
  span name's latencies, from the run's sketch.
- `bloodhound diff RUN_A RUN_B`: metric deltas joined on metric names, with verdicts (same, better, worse).
- `bloodhound doctor`: which observation tiers work on this host.

RUN is a run directory path, or `last`.

## Drill-down workflow

1. `bloodhound report last`: read the headline and the `findings` (each has a `code`, a `subject` and a title with
   the file and line).
2. `bloodhound hot-path last`: the time goes here. Read `stop` and `fanout`: the function where the walk stops and the
   functions that split its time.
3. `bloodhound top last -n 10`: the self share (leaf time) per function. Each row carries the `user_location` (the line in
   the program's own code) and a `stack_id`.
4. `bloodhound explain last STACK_ID` for a row's stack: the frames, root first, and where the function is in the user's code.
5. `bloodhound top last --by total -n 10`: the total share (time with the function on the stack). Compare the two:
   a high total with a low self means the time is in its callees.
6. Change the code at the `user_location`, then rerun with `--baseline` pointing at the previous summary.

## Improve, rerun, compare

```sh
bloodhound run --label base -- ./app ...                          # before
# ... change the code ...
bloodhound run --label cur --baseline runs/base-.../summary.json -- ./app ...   # after
bloodhound diff runs/base-... runs/cur-...                         # deltas, worst first
```

Read `verdict` on each delta: `same` is within the noise (about 2 to 3 points of run-to-run variation on the
reference host); only `worse` and `better` beyond that matter.

## Privilege tiers

- **perf** (default, unprivileged, `perf_event_paranoid` <= 2): on-CPU stack samples, counters, context switches,
  faults, off-CPU durations. Off-CPU stacks are approximate here (the last on-CPU stack).
- **eBPF** (CAP_BPF + CAP_PERFMON): syscall spans and true off-CPU stacks. Not integrated yet; `bloodhound doctor`
  reports it.

`runs/<id>/tables/events.arrow` holds the context switches, forks, exits, execs and (with `--fault-stacks`) page faults,
sorted by (tid, ts). `docs/tables.md` says what each table holds.
