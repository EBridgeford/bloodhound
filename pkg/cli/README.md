# bloodhound (pkg/cli)

The `bloodhound` program: `run`, `bench`, `top`, `explain`, `hot-path`, `hist`, `report`, `diff` and `doctor`. Build with `just build` (writes
`out/bin/bloodhound`, release with symbols); `just bloodhound run -- out/fixtures/rfx hot` builds and runs.
Package `bloodhound`, entry `bloodhound.main`. Depends on `bh_sys`, `bh_model`, `bh_capture`, `bh_perf`,
`bh_symbolize`, `bh_analyze` and `bh_elf` (the build-id of the target and of bloodhound). No SQLite: the run directory
is the output.

## Commands

```
bloodhound run [--out DIR] [--label NAME] [--baseline SUMMARY.json] [--hz N] [--counter-ms N]
               [--no-offcpu] [--fault-stacks] [--keep-raw] [--quiet] -- CMD ARGS...
bloodhound bench [--runs N] [--warmup K] [--plain] [--abba] [--out DIR] [--label NAME] [run options]
               -- CMD ARGS... [--vs CMD2 ARGS...]
bloodhound top RUN [--kind function|off_cpu|syscall|fault] [--stacks FUNCTION] [--by self|total|count|time] [-n N] [--from-ms MS] [--to-ms MS]
bloodhound explain RUN STACK_ID [--kind on_cpu|off_cpu]
bloodhound hot-path RUN [--kind on_cpu|off_cpu] [--min-pct P] [-n N] [--from-ms MS] [--to-ms MS]
bloodhound hist RUN [NAME] [--kind syscall|function|phase] [--from-ms MS] [--to-ms MS]
bloodhound report RUN
bloodhound diff BASE CURRENT [--metric NAME] [--force]
bloodhound doctor
```

RUN is a run directory, or `last` (the newest one, from `runs/last` under the default root `runs/`). BASE and
CURRENT of `diff` are run directories or set directories (a run is a set of one).

## `run`

- Observes CMD (its stdout and stderr pass through) and exits with CMD's status (128 + signal for a signal).
- Writes `DIR/<run_id>/` (DIR defaults to `runs/`; `run_id = <label>-<UTC yyyymmddThhmmss>-<4 hex>`): `manifest.json`,
  `summary.json`, `tables/*.arrow`, `sketches/`. `capture/` (the raw logs) is removed after a successful seal,
  unless `--keep-raw`. `DIR/last` is updated to the new id.
- Prints the summary on stdout unless `--quiet`. `--label` defaults to CMD's basename.
- The manifest's `meta` block (bh_capture.RunMeta, docs/tables.md "Run metadata") is collected after the target
  exits, from `provenance.blood`: the tier and collectors, the settings, bloodhound's build-id, the target's path,
  build-id and size, argv, and the host (CPU, count, kernel, `perf_event_paranoid`, governor).
- The program is resolved once (PATH search in bloodhound, not in the child), and the child issues one `execve`.
  A program that is not found exits 127 without a child.
- Signals sent to bloodhound are forwarded to the target while it runs; bloodhound then seals the run and exits
  with the target's status.

## `bench` (sets.blood)

- Measures CMD `--runs` times (default 10) after `--warmup` runs (default 1, kept under `warmup/`, not in the set).
  Each run is observed as `run` does (the run options apply), or unobserved with `--plain` (rusage only: `wall_ns`
  from before the spawn to the exit, `user_ns`, `sys_ns`, `maxrss_kb`, page faults, switches).
- Writes `DIR/<set_id>/`: `set.json` (per-run metric vectors for every metric all runs have, the per-function shares,
  the meta, the runs' exit statuses) and `runs/<run_id>/`. Prints `{set, set_id, kind, runs, warmup, command}`.
- Every bench holds the host's bench lock (`/tmp/bloodhound-UID/bench.lock`, an exclusive lock): a second bench waits and
  says so on stderr; `--no-wait` fails instead. The wait is recorded (`lock_wait_ms`).
- A run that exits non-zero is refused (exit 1) unless `--allow-fail` is given.
- `--abba --vs CMD2` is a **session** (docs/tables.md, "Sessions"): an identical-code probe (one A and one B), then an
  A/A block (`--aa-rounds`, default `--runs`: the noise floor, `measure.noise_floor`), then the ABBA rounds. It writes
  `DIR/<session_id>/` with `a/`, `b/`, `aa/a/`, `aa/b/`, `session.json` (the pre-registration: `--gate`, default
  `target_wall_ns`; the facts), `diff.json`, and `summary.json` (the verdict block). stdout carries only the summary.
- `--gate` takes `target_wall_ns` or `counter.cycles`. `counter.instructions` is refused with the reason: it counts work,
  not time, and it is a secondary metric (descriptive) in every session.
- An option name after `--` (`--input`, `--gate`, `--binary`, ...) is passed to the target as typed and named in a warning on
  stderr; it is not refused, because the target may take it.
- Identical code (same binaries by build fingerprint, same argv after the program, same inputs) is `no change (identical
  code)`: the A/B rounds are skipped; the A/A block still runs unless `--skip-identical`.
- The band is `max(3 x mde_pct, 0.5)` % from the A/A floor (`band_formula`, `band_pct` in the verdict); `--band-pct X`
  fixes it (`band_formula: fixed`). `threshold_pct` is a deprecated alias of `band_pct`.
- A session's runs must share one `env_hash` and their inputs; otherwise it is refused.
- `--cpus` is refused: pinning needs an affinity binding bh_sys does not have. Pin the whole bench with `taskset -c LIST`
  (the target inherits the affinity of the bench).
- `--baseline` is refused here (diff two sets instead). `--plain` ignores the observation options.
- A run that does not write its run directory fails the bench (exit 1).
- Not built yet: the workload's own stdout still reaches bench's stdout (item 8); per-run log files need a stdout
  redirect in the spawn (bh_sys).

## `verdict`

`bloodhound verdict MAIN HELDOUT [--rule noninferior|both-faster]`: the held-out combination of two sessions (their
`summary.json`) on one gate. The default `noninferior` keeps (`keep: true`) only when the main is `faster` and the held-out
session is not slower (its `ci_hi` under 1 + its band); `both-faster` is the earlier rule. The combined `verdict` is
`faster` when kept, `slower` when either is, otherwise inconclusive (`MainNotFaster`, `HeldOutInferior`). Exit 2 for
sessions on different gates or band formulas (refused); 1 when a session cannot be read.

## `top`

`top --set SET` (no RUN): each function's median, min, max and spread of its self share across a set's runs (the largest
median first; `-n` rows). The per-run shares are the set's functions table (docs/tables.md, "Run sets").

Compact JSON: `{run, kind, by, rows: [{rank, name, value, metric, user_location, user_location_kind, def_location, function_id, stack_id}]}`. Every field is in docs/tables.md, "Query output".
`stack_id` is the trie node of the row's heaviest stack (the node labelled with the function that carries the most
samples of the kind); `explain` takes it. A syscall row names no function (`function_id` is u64::MAX).

- `function` (default) and `off_cpu` read the run's `functions` table (self and total counts per function, computed
  at seal). `--by self|total` gives percent of on-CPU samples (`self_pct`, `total_pct`), or for off_cpu the
  blocked time in ms (`self_off_cpu_ms`, `total_off_cpu_ms`).
- `syscall` reads the summary's syscall rows (`--by count` is calls, `--by time` is total ms). There are no syscall
  rows on the perf tier.
- `user_location` is the nearest frame in the program's own sources from the row's heaviest stack. `user_location_kind` says whether it is the function's own line (`definition`) or the call site of a function outside the program's sources (`call_site`). `def_location` is the function's declaration (DWARF), so a runtime helper reads as its call site with its definition beside it.
- `--from-ms`/`--to-ms` rank only the samples (and spans) in the window, milliseconds from the run's origin; the
  windowed rows are computed from the stack tree, so the whole run as a window gives the same rows as no window.

- `--kind fault` ranks the page-faulting functions (the run needs `run --fault-stacks`). `--stacks FUNCTION` lists the
  function's heaviest stacks with their `hash` and `path_hash`, counts, share and names from the root (`faults.blood`).

## `explain`, `hot-path`, `hist`

- `explain RUN STACK_ID`: one trie node as JSON. `frames` run root first: `function`, `module`, `file`, `line`, `line_approx` (the line is the nearest non-zero row or the call site, not the row at the pc), `inline_depth`, `inlined_into` (the function this inline level sits in), `user_file`/`user_line` and `user_location_kind` (the nearest frame in the program's own sources, at the frame or outward), and `def_location` (the function's declaration). `self_count`/`total_count` are the node's own and subtree
  counts, with `self_pct`/`total_pct` of the kind's total (samples for on_cpu, blocked ns for off_cpu).
- `hot-path RUN`: from the root, follow the heaviest function while it keeps at least `--min-pct` (default 80) of the
  count it is under. The call sites of one function are one step (`nodes` counts them). `path` lists the steps
  (`stack_id` of the step's heaviest node, `function`, `location`, `user_location`, `pct_of_parent`, `pct_of_total`);
  `fanout` lists the `-n` heaviest functions below the node where the walk stops (default 5).
- `hist RUN NAME`: count, min, p50, p90, p99, p999, max and total, in ns, from the run's KLL sketch of NAME
  (`docs/tables.md` "sketches"). Without `--kind` the kinds are tried in the order syscall, function, phase. NAME may be
  `kind.name` (`phase.target`); `hist RUN` with no NAME lists the run's sketches. Field names: docs/tables.md "Query output".

## `report`, `diff`, `doctor`

- `report RUN` prints `summary.json`.
- `diff BASE CURRENT` (see docs/tables.md "Verdicts") prints one JSON object: `comparable`
  (the warnings), `interleaved`, `verdict` (the gate's verdict, its interval and why), `deltas` (every metric's verdict,
  worst first), and `functions` (joined on the stable key, with per-run verdicts for sets). Timing metrics across sets
  are `NotInterleaved`. `--metric NAME` names another primary: it is post hoc (`PostHoc`, never a gate verdict);
  `--force` compares settings that differ.
- A refused diff exits 2 with `{error, base, current, fields, hint}`: the hard settings that differ (tier, unwind,
  hz, counter period, off-CPU, fault stacks, events, syscall stacks, probes). Different hosts, kernels, argv, target
  build-ids and bloodhound builds are warnings.
- `doctor` probes perf sampling on a held child and reports the kernel and `perf_event_paranoid`.

## Files

- `commands.blood`: `top`, `report`, `diff` (the verdict JSON), `doctor`, `USAGE`.
- `run.blood`: `observe` (one observed run, returns its status, run directory and id) and `run_target` over it.
- `provenance.blood`: the meta of a run (target and bloodhound build-ids, host facts).
- `sets.blood`: `bench` (observed, plain and ABBA), set files (`SetFile`), set views of runs and sets (`load_view`),
  the function series and the comparability fields (`meta_fields`).
- `args.blood`: `run`, `top`, `bench` and `diff` option parsers (`parse_bench` hands the run options to `parse_run`).

## Tests

`scripts/test.d/cli.sh` (run by `just test-scripts`) builds the fixtures and bloodhound, then checks: the rfx and bfx
hot order and shares (through `top` and the summary), user locations, by_physical, sleepy's blocked time and
switches, faults, threads (manifest row count), the run layout (no `capture/`, `--keep-raw` keeps it), `last`,
report, doctor, the baseline diff of two single runs (no noisy metric better or worse), small-writes against
buffered-writes as single runs (sys_ns inconclusive, InsufficientSamples), signals 130 and 143, one execve, exit 127
and exit passthrough, query latency under 1 s, and the overhead gate (under 5 %, re-measured once).

`scripts/test.d/verdict.sh` checks the bench and diff behaviour: rfx hot against itself (no better, worse, up or down);
small-writes 5000 against buffered-writes 5000 over 40 runs each (counter.task_clock_ns better with its interval below
1, sys_ns not worse, `--metric` naming the primary); a refused diff across `--hz` (exit 2, the field named) and
`--force`; a warning for a different target build; `--abba` (two sets of four runs and their diff); `--plain`
(rusage-only, refused against an observed set without `--force`); single runs (noisy metrics never better or worse).

`blood test` covers the argument parsers (`args_tests.blood`), the UTC stamp and run ids, the summary round trip, and
the verdict judge (`pkg/analyze/verdict_tests.blood`: clear improvement, overlap, bimodal, zero-variance counts, too few
samples, comparability, function shares).

## Limits

- bloodhound's commit is not embedded: Blood has no build-time constant, so the build-id stands for the binary. A
  target with no build-id (rustc's default binaries) is identified by an xxh64 of its file.
- `wall_ns` includes bloodhound's setup (from before the spawn to after the seal's collector stops), not only the
  target's time: a short target's wall is dominated by setup. `user_ns` and `sys_ns` are rusage, which the kernel
  reports in coarse steps for short runs; a zero in a paired metric is `InvalidSamples` (no ratio).
- Counter reads in runs of tens of milliseconds are often zero (the counter period is 100 ms by default), so their
  verdicts are `InvalidSamples`. Use `--counter-ms` or longer targets for instructions.
- The set's `last` is not updated by `bench` (`top last` names runs, not sets).
- Signals are not in the events table (no record of the forwarded signals).
- `hot-path` stops at the first step below the threshold: where one function splits 70/20/10 it stops above the split and
  lists the three in `fanout`. It does not descend into a function's callees when they are below the threshold.
- The summary is about 11 KB on a typical run; the 4.5 KB target needs the analysis rewrite (findings and the hot
  rows moved behind drill-down).
- `bh_analyze` still builds the legacy `bh_model.Report` for the summary; the in-memory aggregates are the source.

## seal

`bloodhound seal CAPTURE [--out DIR] [--label NAME] [--binaries DIR]` (seal.blood; CAPTURE may be a run directory whose
`capture/` was kept; `--binaries DIR` finds a mapped binary that moved, by its recorded build-id or content hash): re-seals a capture kept with `run --keep-raw` into
DIR/<run_id>/ (DIR defaults to runs/), prints its summary, and returns 0; a refusal is named on stderr, exit 1. The
shared tail of `run` is `write_run` (seal.blood): the report from the run facts, the aggregates and the symbolization,
then summary.json, metrics.json and findings.json. `run` and `seal` both end there, so a re-seal rebuilds the run's
summary. `build_report` and the run's facts are gone from run.blood; observe writes capture/run.json and calls write_run.

## Fingerprint (`fingerprint.blood`, `provenance.blood`)

`binary_id`, `input_id`, `tracepoint_ids` and `env_facts` collect the run's pins; `pin_run(pid)` reads the held child's affinity
and the load average before the target runs (plain sets: `pin_self`). `run --binary PATH` and `--input PATH` are repeatable and
also work under `bench`. The environment reads `/proc`, `/sys` and tracefs only; nothing here runs in the target's time except
the affinity read, which happens while the child is held.
