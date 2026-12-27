# bloodhound (pkg/cli)

The `bloodhound` program: `run`, `bench`, `top`, `explain`, `hot-path`, `hist`, `report`, `diff`, `compare` and `doctor`. Build with `just build` (writes
`out/bin/bloodhound`, release with symbols); `just bloodhound run -- out/fixtures/rfx hot` builds and runs.
Package `bloodhound`, entry `bloodhound.main`. Depends on `bh_sys`, `bh_model`, `bh_capture`, `bh_perf`,
`bh_symbolize`, `bh_analyze` and `bh_elf` (the build-id of the target and of bloodhound). No SQLite: the run directory
is the output.

## Commands

```
bloodhound run [--out DIR] [--label NAME] [--baseline SUMMARY.json] [--hz N] [--counter-ms N]
               [--no-offcpu] [--fault-stacks] [--keep-raw] [--quiet] -- CMD ARGS...
bloodhound bench [--runs N] [--warmup K] [--plain] [--abba] [--aa-rounds N] [--out DIR] [--label NAME] [run options]
               -- CMD ARGS... [--vs CMD2 ARGS...]
bloodhound top RUN [--kind function|off_cpu|syscall|fault] [--stacks FUNCTION] [--by self|total|count|time] [-n N] [--from-ms MS] [--to-ms MS]
bloodhound explain RUN STACK_ID [--kind on_cpu|off_cpu] [--pid N] [--exe SUBSTR]
bloodhound hot-path RUN [--kind on_cpu|off_cpu] [--min-pct P] [-n N] [--from-ms MS] [--to-ms MS]
bloodhound hist RUN [NAME] [--kind syscall|function|phase] [--from-ms MS] [--to-ms MS]
bloodhound report RUN [--pid N] [--exe SUBSTR]
bloodhound diff BASE CURRENT
bloodhound compare SESSION [SESSION...]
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

`bench [--runs N] [--warmup K] [--plain] [--out DIR] [--label NAME] [run options] -- CMD ARGS...` measures CMD N times (default
10, after K warmup runs, default 1), each observed as in `run`, or with `--plain` unobserved (wall, user, sys, rusage). It
writes the set `DIR/<set_id>/` (`set.json` and `runs/<run_id>/`) and prints the set's JSON on stdout.

- Every bench holds the host's bench lock (`/tmp/bloodhound-UID/bench.lock`, an exclusive lock): a second bench waits and says so
  on stderr, or fails with `--no-wait`. The wait is recorded (`lock_wait_ms`).
- `--abba --vs CMD2` is a **session** (docs/tables.md, "Sessions"): the two commands interleaved in ABBA rounds. It writes
  `DIR/<session_id>/` with `a/`, `b/`, `session.json` (the settings and the identity facts) and `summary.json` (the facts of every
  metric). With `--aa-rounds N` an A/A block of N rounds per side (`aa/a/`, `aa/b/`) also runs and gives each metric's noise
  floor. The default is no A/A block (0). stdout carries `summary.json`.
- Identical code is measured like any other pair. `same_code`, `same_argv`, `same_inputs` and `identical` are recorded.
  `--skip-identical` is the opt-in that stops a session after its probe pair.
- The first two `--binary PATH` options are the sides' own builds: each side's binary, and its argv[0], are written as
  `<binary>` before the arguments are compared (`same_argv`), so a copy of the same code with the same arguments is identical.
  Further `--binary` paths are pinned inputs of the run.
- `--gate` and `--band-pct` are removed (exit 2): a session reports every metric's facts; read them, do not name one.
- `--cpus` is refused: pinning needs an affinity binding bh_sys does not have. Pin the whole bench with `taskset -c LIST`
  (the target inherits the affinity of the bench). `--baseline` is refused here (diff two sets instead). `--plain` ignores the
  observation options.
- An option name after `--` (`--input`, `--binary`, ...) is passed to the target as typed and named in a warning on stderr.
- A run that does not write its run directory fails the bench (exit 1). A target that exits non-zero is refused (exit 1)
  unless `--allow-fail`.

## `compare` and the removed `verdict`

`compare SESSION [SESSION...]` puts the facts of bench sessions (their directories, each with a `summary.json`) side by side,
as JSON, with no combined judgement:

- `sessions`: one row per session: `session_id`, `session`, `complete`, `rounds`, `aa_rounds`, `same_code`, `same_argv`,
  `same_inputs`, `identical`, `prior_sessions_of_pair`, `comparability`.
- `metrics`: a map from metric name to one cell per session, in the order given: `session_id`, `n_base`, `n_current`,
  `delta_pct`, `median_ratio`, `time_ratio`, `ratio_ci`, `ratio_basis`, `ci_note`, `mux_min`, `noise_floor_pct` and
  `noise_floor_ci_excludes_one` (zero and false for a session with no A/A block).

Exit 0; 1 when a session has no readable summary. `verdict SESSION...` is removed: it prints a deprecation note on stderr and
runs `compare` on its arguments. The keep rule, the held-out combination and `--rule` are gone.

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

## `lines` (`lines.blood`, `lines_cmd.blood`)

`bloodhound lines RUN FUNCTION [--kind on_cpu|off_cpu] [-n N] [--from-ms MS] [--to-ms MS] [--pid N] [--exe SUBSTR]`: one
function's self samples by source line (self, call_site, inlined_own) and by instruction address (pcs), as JSON. The
counting is `bh_analyze.function_lines` (pure, tested in `pkg/analyze/lines_tests.blood`); this file is the trie walk
that makes the leaf rows (`lines_cmd.blood`, `leaf_rows`) and reads the source text. Read only. Field meanings and
bases: docs/tables.md, "lines". Its gate is `scripts/test.d/lines.sh` (bfx's spin, with a perf + llvm-symbolizer oracle
and read-only W4 checks; `lines_oracle.py` is the oracle).

## `report`, `diff`, `doctor`

- `report RUN`: the run's `summary.json`.
- `diff BASE CURRENT`: the facts of two sets or runs (a run is a set of one), as one JSON object: `base_session`,
  `current_session`, `base_runs`, `current_runs`, `same_code`, `interleaved` (true only when the two are the `a/` and `b/` of
  one session), `comparability` (every setting and fingerprint field whose values differ, both values listed), `warnings`,
  `metrics` (the facts of every metric both sides have, docs/tables.md "Facts"), `functions` and `stacks`. It takes no
  options. Exit 0 whenever both sides can be read; 1 when one cannot (its path is named). A difference in settings is a
  fact in `comparability`, not a refusal.
- `doctor`: which observation tiers work here, and why, as JSON.

## Files

- `commands.blood`: `top`, `report`, `diff` (the facts JSON), `compare`, `doctor`, `USAGE`.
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

`scripts/test.d/bench.sh` checks the bench and diff behaviour: rfx hot against itself (no better, worse, up or down);
small-writes 5000 against buffered-writes 5000 over 40 runs each (counter.task_clock_ns better with its interval below
1, sys_ns not worse, `--metric` naming the primary); a refused diff across `--hz` (exit 2, the field named) and
`--force`; a warning for a different target build; `--abba` (two sets of four runs and their diff); `--plain`
(rusage-only, refused against an observed set without `--force`); single runs (noisy metrics never better or worse).

`blood test` covers the argument parsers (`args_tests.blood`), the UTC stamp and run ids, the summary round trip, and
the facts (`pkg/analyze/facts_tests.blood`, `protocol_tests.blood`, `diff_tests.blood`: spreads, exact counts, paired
intervals, too few samples, the A/A floor, comparability, function share ranges).

## Limits

- bloodhound's commit is not embedded: Blood has no build-time constant, so the build-id stands for the binary. A
  target with no build-id (rustc's default binaries) is identified by an xxh64 of its file.
- `wall_ns` includes bloodhound's setup (from before the spawn to after the seal's collector stops), not only the
  target's time: a short target's wall is dominated by setup. `user_ns` and `sys_ns` are rusage, which the kernel
  reports in coarse steps for short runs; a zero in a paired metric is `InvalidSamples` (no ratio).
- Counter reads in runs of tens of milliseconds are often zero (the counter period is 100 ms by default), so their
  intervals have no values to rest on (`ci_note` says so). Use `--counter-ms` or longer targets for instructions.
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
