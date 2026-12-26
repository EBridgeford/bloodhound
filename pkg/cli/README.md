# bloodhound (pkg/cli)

The `bloodhound` program: `run`, `top`, `explain`, `hot-path`, `hist`, `report`, `diff` and `doctor`. Build with `just build` (writes
`out/bin/bloodhound`, release with symbols); `just bloodhound run -- out/fixtures/rfx hot` builds and runs.
Package `bloodhound`, entry `bloodhound.main`. Depends on `bh_sys`, `bh_model`, `bh_capture`, `bh_perf`,
`bh_symbolize` and `bh_analyze`. No SQLite: the run directory is the output.

## Commands

```
bloodhound run [--out DIR] [--label NAME] [--baseline SUMMARY.json] [--hz N] [--counter-ms N]
               [--no-offcpu] [--fault-stacks] [--keep-raw] [--quiet] -- CMD ARGS...
bloodhound top RUN [--kind function|off_cpu|syscall] [--by self|total|count|time] [-n N] [--from-ms MS] [--to-ms MS]
bloodhound explain RUN STACK_ID [--kind on_cpu|off_cpu]
bloodhound hot-path RUN [--kind on_cpu|off_cpu] [--min-pct P] [-n N] [--from-ms MS] [--to-ms MS]
bloodhound hist RUN NAME [--kind syscall|function|phase] [--from-ms MS] [--to-ms MS]
bloodhound report RUN
bloodhound diff RUN_A RUN_B
bloodhound doctor
```

RUN is a run directory, or `last` (the newest one, from `runs/last` under the default root `runs/`).

## `run`

- Observes CMD (its stdout and stderr pass through) and exits with CMD's status (128 + signal for a signal).
- Writes `DIR/<run_id>/` (DIR defaults to `runs/`; `run_id = <label>-<UTC yyyymmddThhmmss>-<4 hex>`): `manifest.json`,
  `summary.json`, `tables/*.arrow`, `sketches/`. `capture/` (the raw logs) is removed after a successful seal,
  unless `--keep-raw`. `DIR/last` is updated to the new id.
- Prints the summary on stdout unless `--quiet`. `--label` defaults to CMD's basename.
- The program is resolved once (PATH search in bloodhound, not in the child), and the child issues one `execve`.
  A program that is not found exits 127 without a child.
- Signals sent to bloodhound are forwarded to the target while it runs; bloodhound then seals the run and exits
  with the target's status.

## `top`

Compact JSON: `{run, kind, by, rows: [{rank, name, value, metric, user_location, function_id, stack_id}]}`.
`stack_id` is the trie node of the row's heaviest stack (the node labelled with the function that carries the most
samples of the kind); `explain` takes it. A syscall row names no function (`function_id` is u64::MAX).

- `function` (default) and `off_cpu` read the run's `functions` table (self and total counts per function, computed
  at seal). `--by self|total` gives percent of on-CPU samples (`self_pct`, `total_pct`), or for off_cpu the
  blocked time in ms (`self_off_cpu_ms`, `total_off_cpu_ms`).
- `syscall` reads the summary's syscall rows (`--by count` is calls, `--by time` is total ms). There are no syscall
  rows on the perf tier.
- `user_location` is the nearest frame in the program's own sources from the row's heaviest stack.
- `--from-ms`/`--to-ms` rank only the samples (and spans) in the window, milliseconds from the run's origin; the
  windowed rows are computed from the stack tree, so the whole run as a window gives the same rows as no window.

## `explain`, `hot-path`, `hist`

- `explain RUN STACK_ID`: one trie node as JSON. `frames` run root first: `function`, `module`, `file`, `line`,
  `inline_depth`, `inlined_into` (the function this inline level sits in), `user_file`/`user_line` (the nearest frame
  in the program's own sources, at the frame or outward). `self_count`/`total_count` are the node's own and subtree
  counts, with `self_pct`/`total_pct` of the kind's total (samples for on_cpu, blocked ns for off_cpu).
- `hot-path RUN`: from the root, follow the heaviest function while it keeps at least `--min-pct` (default 80) of the
  count it is under. The call sites of one function are one step (`nodes` counts them). `path` lists the steps
  (`stack_id` of the step's heaviest node, `function`, `location`, `user_location`, `pct_of_parent`, `pct_of_total`);
  `fanout` lists the `-n` heaviest functions below the node where the walk stops (default 5).
- `hist RUN NAME`: count, min, p50, p90, p99, p999, max and total, in ns, from the run's KLL sketch of NAME
  (`docs/tables.md` "sketches"). Without `--kind` the kinds are tried in the order syscall, function, phase.

## `report`, `diff`, `doctor`

- `report RUN` prints `summary.json`.
- `diff RUN_A RUN_B` joins the two summaries on metric names (never on run-local ids) and prints one JSON object
  with the deltas, each with a verdict.
- `doctor` probes perf sampling on a held child and reports the kernel and `perf_event_paranoid`.

## Tests

`scripts/test.d/cli.sh` (run by `just test-scripts`) builds the fixtures and bloodhound, then checks: the rfx and bfx
hot order and shares (through `top` and the summary), user locations, by_physical, sleepy's blocked time and
switches, faults, threads (manifest row count), the run layout (no `capture/`, `--keep-raw` keeps it), `last`,
report, doctor, the baseline diff, `small-writes` against `buffered-writes` (sys_ns, the perf tier's stand-in for
write count: less system time on the buffered run), signals 130 and 143, one execve, exit 127 and exit passthrough,
query latency under 1 s, and the overhead gate (under 5 %, re-measured once).

`blood test` covers the argument parsers, the UTC stamp and run ids, and the summary round trip.

## Limits

- Signals are not in the events table (no record of the forwarded signals).
- `hot-path` stops at the first step below the threshold: where one function splits 70/20/10 it stops above the split and
  lists the three in `fanout`. It does not descend into a function's callees when they are below the threshold.
- The summary is about 11 KB on a typical run; the 4.5 KB target needs the analysis rewrite (findings and the hot
  rows moved behind drill-down).
- `bh_analyze` still builds the legacy `bh_model.Report` for the summary; the in-memory aggregates are the source.
