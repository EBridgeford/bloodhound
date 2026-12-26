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
- `bloodhound top RUN [--kind function|off_cpu|syscall] [--by self|total|count|time] [-n N]`: the hottest rows.
  Function shares come from the `functions` table, so they are not limited to the summary's top rows.
  `--kind syscall` needs the eBPF tier (the perf tier has no syscall counts).
- `bloodhound diff RUN_A RUN_B`: metric deltas joined on metric names, with verdicts (same, better, worse).
- `bloodhound doctor`: which observation tiers work on this host.

RUN is a run directory path, or `last`.

## Drill-down workflow

1. `bloodhound report last`: read the headline and the `findings` (each has a `code`, a `subject` and a title with
   the file and line).
2. `bloodhound top last -n 10`: the self share (leaf time) per function. Each row carries the `user_location`
   (the line in the program's own code) when the summary has one.
3. `bloodhound top last --by total -n 10`: the total share (time with the function on the stack). Compare the two:
   a high total with a low self means the time is in its callees.
4. Change the code at the `user_location`, then rerun with `--baseline` pointing at the previous summary.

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

Not written yet: the events table, the latency sketches and `explain`, `hist` and `hot-path` (the design lists
them; `docs/tables.md` says what exists).
