# bloodhound (pkg/cli)

The `bloodhound` program: `run`, `top`, `report`, `diff` and `doctor`. Build with `just build` (writes
`out/bin/bloodhound`, release with symbols); `just bloodhound run -- out/fixtures/rfx hot` builds and runs.
Package `bloodhound`, entry `bloodhound.main`. Depends on `bh_sys`, `bh_model`, `bh_capture`, `bh_perf`,
`bh_symbolize` and `bh_analyze`. No SQLite: the run directory is the output.

## Commands

```
bloodhound run [--out DIR] [--label NAME] [--baseline SUMMARY.json] [--hz N] [--counter-ms N]
               [--no-offcpu] [--fault-stacks] [--keep-raw] [--quiet] -- CMD ARGS...
bloodhound top RUN [--kind function|off_cpu|syscall] [--by self|total|count|time] [-n N]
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

Compact JSON: `{run, kind, by, rows: [{rank, name, value, metric, user_location}]}`.

- `function` (default) and `off_cpu` read the run's `functions` table (self and total counts per function, computed
  at seal). `--by self|total` gives percent of on-CPU samples (`self_pct`, `total_pct`), or for off_cpu the
  blocked time in ms (`self_off_cpu_ms`, `total_off_cpu_ms`).
- `syscall` reads the summary's syscall rows (`--by count` is calls, `--by time` is total ms). There are no syscall
  rows on the perf tier.
- `user_location` comes from the summary's hot rows (the function's line in the program's own code), and is empty
  for rows the summary does not list.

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

- No events table, no latency sketches, no `explain`, `hist` or `hot-path` yet: the design's query set is partly
  built (`top`, `report`, `diff`, `doctor`).
- The summary is about 11 KB on a typical run; the 4.5 KB target needs the analysis rewrite (findings and the hot
  rows moved behind drill-down).
- `bh_analyze` still builds the legacy `bh_model.Report` for the summary; the in-memory aggregates are the source.
