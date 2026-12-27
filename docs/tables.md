# bloodhound tables

A sealed run is a directory of Arrow IPC **file** tables (`tables/*.arrow`) and a `manifest.json`. The
writer is Blood's `arrow` package: zstd-compressed bodies, record batches of at most 65,536 rows, and
dictionary-encoded string columns (int32 keys into a per-table value list, repeated in every batch of that
table). Any Arrow reader reads them: pyarrow, polars, DuckDB, the Arrow C++ tools.

Schema version: `bloodhound.tables.v1` (in `manifest.json`).

## Where a run lives

```
runs/<run_id>/                 run_id = <label>-<UTC yyyymmddThhmmss>-<4 hex>; --out DIR replaces runs/
  manifest.json                table row counts and per-batch min/max ts (time-range skips)
  summary.json                 headline metrics, hot functions, findings (bloodhound.summary.v1)
  tables/*.arrow               the sealed facts and dimensions (this file)
  sketches/                    KLL latency sketches per span name (`sketches` below)
  capture/                     raw logs; deleted after a successful seal unless run --keep-raw
```

runs/last holds the id of the newest run (the query commands accept `last` for it). The capture is removed by
`bh_sys.remove_file` / `remove_dir` (unlink and rmdir), after the tables are written and checked. The eBPF tier currently
leaves `capture/bpf-*.bin` behind (about 10 MB per run), so delete that directory after a run you do not keep.

## Tables

Fact tables are sorted by `(tid, ts)` (samples, spans) or `(counter_id, ts)` (counters). Dimension tables
(`functions`, `frames`, `stacks`) have no time column. Ids are per run: join across runs on `functions.key`
(the cross-build function identity, below), never on the numeric ids.

### events

Instants, one row each, sorted by (tid, ts). Built at seal from the perf tier's records and the page-fault samples.

| column | type | meaning |
|---|---|---|
| `ts_ns` | uint64 | CLOCK_MONOTONIC ns (raw, as in samples) |
| `tid` | uint32 | thread |
| `kind` | dictionary<utf8> | `switch_out`, `fork`, `exit`, `exec` or `page_fault` |
| `stack_id` | uint64 | the trie node of the faulting stack (`page_fault` with `--fault-stacks`); 0 otherwise |
| `a0` | uint64 | `switch_out`: 1 when the thread was preempted (still runnable), 0 when it blocked; `fork` and `exit`: the pid; else 0 |
| `a1`..`a3` | uint64 | zero (reserved for the eBPF events) |

- `switch_out` is perf's context-switch record for a thread leaving a CPU (the preempt flag is the kernel's MISC bit). Off-CPU
  time is in samples (`off_cpu`); this table says when and why a thread left.
- `fork` and `exit` are thread or process starts and ends (perf FORK and EXIT records; a clone that makes a thread is a fork).
- `exec` is a COMM record with the exec flag: the thread's program was replaced.
- `page_fault` rows are the fault samples, present only when the run kept them (`run --fault-stacks`).
- Signals are not in this table: bloodhound forwards the signals it receives to the target but keeps no record of them.
- The eBPF tier's syscalls are spans, not events; its sched_switch is in samples (`off_cpu_bpf`).

Checked by `scripts/test.d/trace.sh` (sorted by (tid, ts), kinds, the thread count against forks).

### samples

On-CPU samples (perf cpu-clock), one row per sample. Off-CPU and fault samples are rows too, with their own `event`.

| column | type | meaning |
|---|---|---|
| `ts_ns` | uint64 | CLOCK_MONOTONIC ns (the perf clock); not yet relative to run start |
| `tid` | uint32 | thread id |
| `stack_id` | uint64 | node of the stack trie (`stacks`); 0 is the empty stack |
| `weight` | uint64 | ns for on-CPU samples (the sample period), ns off CPU, 1 per fault |
| `event` | dictionary<utf8> | `on_cpu`, `off_cpu` (`off_cpu_bpf` with the eBPF tier), `page_fault` (with `--fault-stacks`) |

### counters

The counter time series: hardware counters read at each `--counter-ms` tick (not yet a flag: 100 ms), and the
target's RSS from `/proc/PID/statm` (read by bloodhound, not the target), named `rss_kb`.

| column | type | meaning |
|---|---|---|
| `ts_ns` | uint64 | read time |
| `counter_id` | uint64 | id of the counter name in this run |
| `name` | dictionary<utf8> | counter name (`rss_kb`, perf counters by their names) |
| `value` | uint64 | value; perf counters scaled by enabled/running time (`raw` in the run's metrics is the kernel's count) |
| `time_enabled_ns` | uint64 | the counter's cumulative enabled time at this read (0 for `rss_kb`) |
| `time_running_ns` | uint64 | its cumulative time on a PMU slot at this read (0 for `rss_kb`); `time_running_ns / time_enabled_ns` is the mux ratio of the window (a difference of two reads gives the window's own ratio) |

The hardware pair `cycles` and `instructions` is one counter group, so both have the same times and the same ratio. The software counters are not grouped and do not use a PMU slot.

### spans

Run phases (`kind` = `phase`, tid 0: `setup`, `target`), one span per thread lifetime (`kind` = `thread`, first to
last event, named by the thread's comm), and the eBPF tier's spans: `syscall` (one per call, named by the syscall;
`a0`..`a3` and `ret` are its arguments and return value) and `function` (uprobe-timed calls, named by the probed
function). `stack_id` is the call's trie node (0 without a stack). `parent_span_id` and `depth` nest the spans per thread.

| column | type | meaning |
|---|---|---|
| `span_id` | uint64 | dense from 1 |
| `tid` | uint32 | thread (0 for phases) |
| `start_ns` | uint64 | start |
| `dur_ns` | uint64 | duration |
| `kind` | dictionary<utf8> | `phase` or `thread` |
| `name` | dictionary<utf8> | phase name or comm |
| `parent_span_id` | uint64 | 0 (no nesting yet) |
| `depth` | uint64 | 0 |
| `stack_id` | uint64 | 0 |
| `a0`..`a3` | uint64 | syscall args (zero for now) |
| `ret` | int64 | return value (zero for now) |

### threads

| column | type | meaning |
|---|---|---|
| `tid` | uint32 | thread |
| `pid` | uint32 | process |
| `comm` | dictionary<utf8> | thread name |
| `first_ns` | uint64 | first event (fork or first sample) |
| `last_ns` | uint64 | last event (exit, or last seen) |

### functions

| column | type | meaning |
|---|---|---|
| `function_id` | uint64 | dense, per run |
| `name` | dictionary<utf8> | demangled name (`rfx::hot_spin`) |
| `key` | dictionary<utf8> | cross-build identity, `<module base name>!<stable name>` (`rfx!rfx::hot_spin`); what `diff` joins on |
| `self_on_cpu` | uint64 | on-CPU samples with this function as the leaf (sum over all rows is the on-CPU sample count) |
| `total_on_cpu` | uint64 | on-CPU samples with this function anywhere on the stack, counted once per sample |
| `self_off_cpu_ns` | uint64 | blocked time (off-CPU sample weights, ns) with this function as the leaf |
| `total_off_cpu_ns` | uint64 | blocked time with this function anywhere on the stack |

`bloodhound top` reads these four columns: shares are `self_on_cpu / sum(self_on_cpu)` and so on. A perf-tier
off-CPU sample has no stack of its own (it carries the last on-CPU stack, which is empty for a program that never
ran on CPU), so off-CPU attribution is empty there; the eBPF tier adds true off-CPU stacks.

`key` is the function's identity across builds. It is `<module>!<name>`: the module's base name (`rfx`, not the
path or build-id of the file) and the stable name, the demangled name with LLVM's clone suffixes (`.llvm.N`, `.cold`,
`.part.N`) removed (`bh_demangle.stable_name`). Left out, on purpose: the Rust legacy hash (`::h<16 hex>`) and the v0
crate disambiguator (both move with the build's dependency graph); Blood's `$<32 hex>` hash (it is stable across edits
to other functions and to the function's own body, measured on bfx, but it only moves with the declaration, and a
signature change would then split the function, so the path is the key). The same function has the same key under
legacy and v0 mangling. Two functions of one run with the same key (a function and its `.cold` part, say) are reported
by `bloodhound diff` as a collision and are not paired. A run sealed before this column existed has no key: `diff`
says so instead of pairing.

`bloodhound diff RUN_A RUN_B` pairs the functions on `key` under `functions`: `functions.functions[]` has `status`
(`paired`, `added` or `removed`; a function on one side only is never paired), the shares of both runs, the self-share ranges
and `ranges_overlap` (see "Facts" below), and `functions.collisions`.

### frames

One row per symbolized location. An address inside inlined code gives one frame per inline level
(`inline_depth` 0 is the innermost).

| column | type | meaning |
|---|---|---|
| `frame_id` | uint64 | the id the trie's `frame_id` refers to |
| `function_id` | uint64 | into `functions` |
| `module` | dictionary<utf8> | module path (the binary or a shared object) |
| `file` | dictionary<utf8> | source file ("" when unknown) |
| `line` | uint64 | source line |
| `inline_depth` | uint64 | 0 = innermost |
| `addr` | uint64 | runtime address |
| `offset` | uint64 | offset in the module file |

### stacks: the prefix trie

A stack is one integer. `stacks` holds the trie: one row per node, node 0 is the empty stack (root, depth 0), and
every other node is one frame called from its parent.

| column | type | meaning |
|---|---|---|
| `stack_id` | uint64 | the node id (dense from 0); samples' `stack_id` is this |
| `parent_id` | uint64 | the caller's node; 0 for the outermost frame |
| `frame_id` | uint64 | the frame this node adds (`frames.frame_id`); 0 for the root |
| `depth` | uint64 | number of frames from the root; `depth(child) = depth(parent) + 1` |
| `hash` | uint64 | same-build stack identity, cross-run: each frame contributes its module base name, its stable function name (`functions.key` without the module) and its module-relative offset (a file offset, so ASLR does not move it). Equal stacks in two runs of one binary hash equal, with or without ASLR. Never a run-local id or an address. The root is 0. |
| `path_hash` | uint64 | cross-build stack identity: the same hash over the function keys only (`functions.key`), so it survives code moving inside a module. Several nodes can share one `path_hash` (one function path reached through call sites at different offsets): aggregate them, and count them as the multiplicity. |

The hashes are a Merkle-style hash down the trie: `hash(node) = mix(hash(parent), frame identity)`, with `hash(root) = 0`, so one forward pass computes them. The frame identity is FNV-1a 64 of the parts; `mix` is a splitmix64 finalizer. `bh_model.hash_str` and `bh_model.mix` are the arithmetic.

**Which one to use.** `hash` joins stacks of the same build: two runs whose `target_build_id` (manifest meta) is equal. `path_hash` joins stacks across builds: a rebuild with an unrelated change moves offsets, so `hash` changes, but the function path does not. `diff` picks the method by the build-id and names it in `stacks.method` (`bloodhound diff` `stacks` section).

Invariants (checked by `scripts/test.d/trace.sh`): ids are dense from 0; every parent id is smaller than the node's
id, so one forward pass sees parents first; depth follows the parent; `hash` and `path_hash` follow the parent's. A stack's frames are its path to the root:
"samples under function F" is "the frame of F is on that path", computed in one forward pass over `stacks`.

Runs sealed before `hash` and `path_hash` existed have the first four columns only; `bloodhound diff` says so ("seal it again") rather than pairing stacks it cannot.

### Derived by readers

- Self samples of F: samples whose leaf frame (the frame of their `stack_id` node) belongs to F.
- Total samples of F: samples whose path contains a frame of F (once per sample, like the summary).

## manifest.json

```json
{
  "schema_version": "bloodhound.manifest.v1",
  "schema": "bloodhound.tables.v1",
  "tables": {
    "samples": {"rows": 1034, "batches": [{"rows": 1034, "min_ts_ns": 10089295206860, "max_ts_ns": 10090323255472}]},
    "functions": {"rows": 21, "batches": [{"rows": 21, "min_ts_ns": 0, "max_ts_ns": 0}]}
  },
  "lost": 0,
  "throttled": 0,
  "empty_stacks": 0,
  "origin_ns": 10089295206000,
  "spool": {"files": 10, "bytes": 159496, "write_errors": 0},
  "probes": [],
  "meta": {"schema": "bloodhound.meta.v2", "tier": "perf", "ebpf": false, "...": "see Run metadata"},
  "sketches": {"files": 2, "failed": 0},
  "failed_tables": 0
}
```

- `tables.<name>.rows`: rows in the file; equals the sum of the batch rows.
- `tables.<name>.batches[i]`: rows of record batch i and the min and max of its time column (`ts_ns`, or
  `start_ns` for spans, `first_ns` for threads). Dimension tables have zero bounds. A time-range query skips
  batches whose range does not overlap it: the Arrow file footer has no statistics.
- `schema_version`: the manifest's schema (`bloodhound.manifest.v1`, top level; the tables' schema is `schema`).
- `lost`: perf records the kernel dropped (ring full); `throttled`: perf throttle events (PERF_RECORD_THROTTLE: the kernel
  stopped a sampling event for a while, because the rate was too high; samples in those spans are missing, so counts
  are lower bounds, as with `lost`); `empty_stacks`: samples whose callchain was empty.
- `origin_ns`: the run's time origin, the start of the `target` phase (else the first phase, else 0). The query commands'
  `--from-ms` and `--to-ms` count milliseconds from it.
- `sketches`: sketch files written, and groups that failed to write (see `sketches` below).
- `spool`: capture files, bytes, and failed writes during capture (a failed write means the run is incomplete).
- `failed_tables`: tables that did not write (their entry is absent); the run is not complete if this is not 0.
- `probes` (eBPF uprobes: calls, total and max ns) and `meta` (what the run's numbers depend on, below).

## sketches

KLL latency sketches (the `sketch` package, Blood) of the span durations, one per `(kind, name)`: kind `phase`
(run phases), `syscall` (eBPF syscall spans) and `function` (uprobe-timed calls). On the perf tier only the two phases have sketches (`phase.setup`, `phase.target`). Written at seal, with no
sums (the sketch package keeps none), so each file carries its exact total in a header:

```
sketches/<kind>.<escaped name>.kll
  bytes 0..8    "BHKLL001"
  bytes 8..16   total duration ns, u64 little endian (exact)
  bytes 16..    the sketch package's Kll.to_bytes() (k and seed inside; count, min, max and quantiles from it)
```

The escaped name writes every byte outside `[A-Za-z0-9_-]` as `%XX`: `rfx::hot_spin` is `function.rfx%3A%3Ahot_spin.kll`.
Durations are ns, k = 200. Read them with `bloodhound hist RUN NAME [--kind K] [--from-ms MS] [--to-ms MS]`, which
prints count, min, p50, p90, p99, p999, max and total (ns) from the sketch (a window rebuilds the sketch from the
spans of that window; the total stays exact). `sketch` is Blood's own format, so pyarrow and polars do not read it.
The total is checked against the spans table by `scripts/test.d/trace.sh`; the quantiles are checked against exact
quantiles of the spans by `scripts/test.d/drill.sh` (host) and `scripts/test.d/e2e/check.py` (eBPF, 5000 writes).

## Run metadata (manifest.json `meta`)

`meta` says what the run's numbers depend on, so `bloodhound diff` can tell comparable runs from the rest, and what a
comparison of two runs is allowed to credit (schema `bloodhound.meta.v2`, the `RunMeta` struct of
`pkg/capture/meta.blood`; a v1 meta, sealed before the fingerprint block, decodes with the new fields empty):

- observation: `tier` (`ebpf` when the eBPF tier was active, `perf` when only the perf tier ran, `off` when neither
  did, `plain` for a bench `--plain` set), `ebpf` and `ebpf_reason` (why it is not active), `collectors`, `events`
  (eBPF events on: false with `--aggregate-only`), `syscall_stacks`, `probes`, `unwind` (`fp` or `cfi`), `stack_bytes`,
  `hz`, `counter_ms`, `offcpu`, `fault_stacks`;
- bloodhound: `bloodhound_version` and `bloodhound_build`, the GNU build-id of the bloodhound binary (Blood has no
  build-time constant for a commit, so the build-id is the identity of the program that observed the run);
- target: `target_exe` (absolute), `target_build_id` (its GNU build-id; a file with none, such as rustc's default
  binaries, gets `xxh64:` and the xxh64 of the file), `target_size` (bytes), `argv`;
- `binaries`: the target first (`role` `target`), then each `run --binary PATH` (role `binary`, for a wrapper's child).
  Each has `path`, `size`, `readable`, `build_id` (the GNU build-id, hex; `""` when none), `file_hash` (the whole file), `text_hash` (`.text`), `sections` (every
  SHF_ALLOC section: `name`, `size`, `hash`) and `build_fingerprint`: one xxh64 over the loadable sections' names,
  sizes and hashes, in order, with `.note.gnu.build-id` left out. Debug sections are not loadable, so they are not in
  it: a rebuild of identical code from another directory has the same fingerprint, unless the compiler wrote a path into
  a loadable section (a panic location, a `__FILE__` string). `same_code(a, b)` (bh_capture) is true when every
  binary's fingerprint is equal, in the same roles. All hashes are xxh64 with seed 0 (`std.hash.xxh64`), printed as
  `xxh64:` and 16 hex digits (`pkg/elf/hashes.blood`);
- `inputs`: each `run --input PATH` (repeatable): `path` (absolute), `kind` (`file` or `dir`), `size` (bytes), `files`
  and `hash`. A directory is hashed over its sorted file list: each file's path relative to it, size and hash;
- `tracepoints`: the kernel tracepoints the eBPF tier attaches to (`raw_syscalls/sys_enter`, `raw_syscalls/sys_exit`,
  `task/task_newtask`, `sched/sched_switch`), each with the hash of its tracefs `format` file. `unreadable` when
  tracefs cannot be read (the host, as a user; the VM, as root, reads it). Empty when the eBPF tier was not active;
- `env`: the host and this run's pinning. `cpu_model`, `online_cpus`, `governor` (the cpufreq governors of CPUs
  0..N-1, summarized: `performance x8`, or `mixed: …`; `unreadable`), `turbo` (`on`, `off` or `unknown`: intel_pstate's
  `no_turbo`, else cpufreq's `boost`), `smt` (`on`, `off` or `unknown`), `isolated` and `nohz_full` (the kernel lists,
  `""` when none), `affinity` (the target's `Cpus_allowed_list`, read from `/proc/<pid>/status` while the child is held,
  before it runs), `kernel` (the release) and `kernel_version`, `perf_event_paranoid`, `setarch_no_randomize` (the
  personality has ADDR_NO_RANDOMIZE, so the run was under `setarch -R`), `load_start` and `load_end` (the first three
  fields of `/proc/loadavg`), and `env_hash`: an xxh64 over the fields that must match for two runs to be compared
  (`cpu_model`, `online_cpus`, `governor`, `turbo`, `smt`, `isolated`, `nohz_full`, `affinity`, `kernel`). The load
  averages are reported and not hashed;
- host (top level, as before): `host_cpu`, `host_cpus`, `kernel`, `perf_event_paranoid`, `governor` (CPU 0's, `""` when not
  readable).

`diff` refuses a pair whose hard fields differ (`tier`, `ebpf`, `events`, `syscall_stacks`, `probes`, `unwind`,
`stack_bytes`, `hz`, `counter_ms`, `offcpu`, `fault_stacks`): they change the metrics. It warns for the rest. The
warnings name a differing `binaries` (build fingerprint), `inputs`, `tracepoints`, `target_exe`, `target_build_id`,
`argv` and bloodhound's build, and, when `env_hash` differs, one line listing each `env.*` field that differs
(`bh_analyze.env_warnings`). When one side has no environment (sealed before the block), the warning says it was not
compared. A run without `meta` (sealed before this block existed) is diffed with a warning that the settings were not
checked.

## Run sets (set.json)

`bloodhound bench` writes a set directory `DIR/<set_id>/` (`set_id` is `<label>-<UTC>-<4 hex>`, as a run id):

```
DIR/<set_id>/
  set.json                 the set (schema bloodhound.set.v1)
  runs/<run_id>/           the measured runs, each a run directory (manifest, summary, tables)
  warmup/<run_id>/         the warmup runs (not in set.json)
```

`set.json`:

- `kind`: `observed` (runs under observation) or `plain` (`--plain`: no observation, rusage only);
  `command`, `requested` (measured runs), `warmup`;
- `meta`: the first run's `meta` (plain sets: the target and host, with `tier` `plain`);
- `runs`: `[{run_id, dir, exit_code}]` in run order (`dir` is `""` for plain runs);
- `metrics`: `[{name, values}]`, one series per metric every run has, one value per run in run order. The names are
  the summary's metrics (`wall_ns`, `user_ns`, `sys_ns`, `counter.instructions`, `fn.<name>.self_pct`, ...); plain
  sets have `wall_ns`, `user_ns`, `sys_ns`, `maxrss_kb`, `minflt`, `majflt`, `nvcsw` and `nivcsw`;
- `functions`: `[{key, name, self_pct, total_pct}]`, one series per function key any run has (the shares of each
  run's on-CPU samples, 0 where a run did not see the function).

`bench --abba` writes two sets (`<label>-<stamp>-a` and `-b`) and `<label>-<stamp>-abba.diff.json`, the diff of the
two. A run directory is a set of one: `diff` reads either.

## Sessions (`bench --abba`: session.json, summary.json)

A session is one `bench --abba` invocation (`pkg/cli/sets.blood`; the statistics are in `pkg/analyze/protocol.blood` and
`facts.blood`). It writes `DIR/<session_id>/`:

- `a/`, `b/`: the two sides' sets (`set.json`, `runs/<run_id>/`), interleaved in ABBA rounds: round i runs A then B, or B then A.
- `aa/a/`, `aa/b/`: the A/A block, only with `--aa-rounds N` (N rounds per side, the same command on both sides).
- `session.json`: the settings and what was measured. It is written first with `complete: false` and again at the end with
  `complete: true`, so an unfinished session says so. Fields: `schema` (`bloodhound.session.v3`), `session_id`, `complete`,
  `interleaved` (true), `rounds`, `aa_rounds`, `command_a`, `command_b` (the argv with each side's own binary written as
  `<binary>`), `inputs`, `session_seq`, `lock_path`, `lock_wait_ms`, `loadavg`, `allow_fail`, `skip_identical`, the set
  directories `a_session`, `b_session`, `aa_a_session`, `aa_b_session`, `same_code`, `same_argv`, `same_inputs`,
  `identical`, and `prior_sessions_of_pair` (how many sessions on this host measured the same two binaries before).
- `diff.json`: the facts of `a/` against `b/` (the shape in "Facts" below).
- `summary.json`: `session_id`, `session` (its directory), `complete`, `rounds`, `aa_rounds`, `interleaved`, `same_code`,
  `same_argv`, `same_inputs`, `identical`, `prior_sessions_of_pair`, `session_seq`, `lock_wait_ms`, `loadavg`,
  `comparability` (see below), `metrics` (a map from metric name to its facts, judged on the paired rounds), and
  `noise_floor` (a map from metric name to its A/A floor; empty without `--aa-rounds`).

stdout carries `summary.json`'s content on one line. The round order is the ABBA schedule (`std.perf.stats.build_abba_schedule`):
the first pair measures the two sides once (and `same_code` is decided there), the A/A block follows it when asked for, and
the remaining rounds complete the session.

Each noise floor, `noise_floor.<metric>`:

- `pct`: the larger distance of the A/A interval's bounds from 1, in percent: how far a pair of the same code strays on this host.
- `time_ratio`, `ratio_ci` (`[lo, hi]`), `ci_excludes_one` (the interval lies wholly on one side of 1), `rounds` (the smaller side's
  count), `ratio_basis` and `ci_note`, as in "Facts".

Identity: `same_code` is `bh_capture.same_code` (the same binary fingerprints, in the same roles). `same_argv` compares the
arguments after the program, with each side's own binary (argv[0] and its `--binary` path, the first two `--binary` paths)
written as `<binary>`, so a copy of the same code run with the same arguments is the same argv. `same_inputs` compares the
pinned input hashes. `identical` is all three. Identical code is measured like any other pair: its rounds are kept and its
facts are reported. `--skip-identical` is the opt-in that stops after the probe pair.

Comparability (`comparability`): every field whose value differs between the two sides, with both values (`differing`), and
`missing` when a side has no metadata. The fields are the observation settings (tier, unwind, hz, counter period, off-CPU,
fault stacks, events, syscall stacks, probes, stack bytes), the host and environment (`env.*`, kernel, governor), the
binaries and the inputs. A difference is a fact, not a refusal.

## Facts (`bloodhound diff`, `bloodhound compare`)

`diff` and each session's `summary.json` carry the same per-metric facts (`pkg/analyze/facts.blood`, `MetricFacts`). `metrics`
is a map from metric name to one object:

- `base`, `current`: each side's spread over its runs: `n`, `median`, `iqr` (the interquartile range), `mad` (the median absolute
  deviation), `min`, `max`.
- `n_base`, `n_current`: the runs on each side. `delta`: current minus base, of the medians. `delta_pct`: that over the size of
  the base median, in percent.
- `median_ratio`: the current median over the base median (0 when the base is 0).
- `time_ratio`, `ratio_ci` (`[lo, hi]`): the bootstrap 95 % interval of the time ratio, current over base (below 1 is faster),
  from `std.perf.stats.analyze_ns` with no effect threshold of its own. `time_ratio` is std's ratio; `ratio_ci` its interval.
- `ratio_basis`: `paired-rounds` (a session's A/B rounds, round i against round i), `unpaired` (two sets: their drift is in the
  interval), `exact` (a count with the same value on every run: `ratio_ci` is the ratio twice), or `none` (too few values, or none
  on one side: `ratio_ci` is empty).
- `ci_note`: `""` when the interval was computed; otherwise the reason it was not decided, as std names it.
- `mux_min`: the smallest multiplexing ratio (`time_running / time_enabled`) of the metric's counter over the runs of both sides;
  1 for a metric that is not a counter, or when no run recorded one.

Deterministic counts (`syscall.*.calls`, `.errors`, `.bytes`) and counters are `exact` when every run on each side agrees on the
value. `diff` is a `DiffOut` object: `base_session`, `current_session`, `base_runs`, `current_runs`, `same_code`, `interleaved`
(true only when the two are the `a/` and `b/` of one session), `comparability`, `warnings` (environment, missing metadata,
dropped records), `metrics`, `functions` and `stacks`. `compare` puts sessions side by side (see `pkg/cli/README.md`).

Functions (`functions.functions[]`): `key`, `name`, `status` (`paired`, `added` or `removed`: a function on one side only is never
paired), `runs_base` and `runs_current` (the runs each side's shares were taken over), the self and total shares of each side
(`base_self_pct`, `cur_self_pct`, `delta_self_pct`, `base_total_pct`, `cur_total_pct`, `delta_total_pct`: medians over the runs),
each side's self-share range (`base_self_min`, `base_self_max`, `cur_self_min`, `cur_self_max`), `ranges_overlap` (whether the
two ranges share a value), and `base_self_off_ns`, `cur_self_off_ns`.

## Reading the tables

### pyarrow

Verified against a run of `rfx hot` (`scripts/test.d/trace.sh` runs this script):

```python
# /// script
# dependencies = ["pyarrow"]
# ///
# Self and total shares of one function on the on-CPU samples, through the stack trie (pyarrow only).
import sys
import pyarrow.ipc as ipc

run, func = sys.argv[1], sys.argv[2]
tables = f"{run}/tables"
stacks = ipc.open_file(f"{tables}/stacks.arrow").read_all()
frames = ipc.open_file(f"{tables}/frames.arrow").read_all()
functions = ipc.open_file(f"{tables}/functions.arrow").read_all()
samples = ipc.open_file(f"{tables}/samples.arrow").read_all()

# The function's id, then the frames that belong to it.
names = functions.column("name").to_pylist()
fid = functions.column("function_id").to_pylist()[names.index(func)]
hit = {f for f, g in zip(frames.column("frame_id").to_pylist(), frames.column("function_id").to_pylist()) if g == fid}

# Parents come before children in the trie, so one pass marks every node with the function somewhere above it.
frame_of = stacks.column("frame_id").to_pylist()
parent_of = stacks.column("parent_id").to_pylist()
under = [False] * stacks.num_rows
for i in range(1, stacks.num_rows):
    under[i] = frame_of[i] in hit or under[parent_of[i]]

on_cpu = [s for s, e in zip(samples.column("stack_id").to_pylist(), samples.column("event").to_pylist()) if e == "on_cpu"]
self_n = sum(1 for s in on_cpu if frame_of[s] in hit)
total_n = sum(1 for s in on_cpu if under[s])
print(f"{func}: self {100 * self_n / len(on_cpu):.1f} %, total {100 * total_n / len(on_cpu):.1f} %")
```

Run it as `uv run snip.py runs/<run_id> rfx::hot_spin`; it prints:

```text
rfx::hot_spin: self 70.1 %, total 70.1 %
```

### polars

Verified against the same run:

```python
# /// script
# dependencies = ["polars"]
# ///
# The same self share in polars: join the samples to their leaf frame's function, then count by name.
import sys
import polars as pl

run = sys.argv[1]
t = f"{run}/tables"
samples = pl.read_ipc(f"{t}/samples.arrow")
stacks = pl.read_ipc(f"{t}/stacks.arrow")
frames = pl.read_ipc(f"{t}/frames.arrow")
functions = pl.read_ipc(f"{t}/functions.arrow")

leaf = (samples.filter(pl.col("event") == "on_cpu")
        .join(stacks.select("stack_id", "frame_id"), on="stack_id", how="left")
        .join(frames.select("frame_id", "function_id"), on="frame_id", how="left")
        .join(functions.select("function_id", "name"), on="function_id", how="left"))
total = leaf.height
print(leaf.group_by("name").len().sort("len", descending=True).with_columns((pl.col("len") * 100 / total).round(1).alias("self_pct")).head(3))
```

```text
shape: (3, 3)
┌────────────────┬─────┬──────────┐
│ name           ┆ len ┆ self_pct │
╞════════════════╪═════╪══════════╡
│ rfx::hot_spin  ┆ 721 ┆ 70.1     │
│ rfx::warm_spin ┆ 207 ┆ 20.1     │
│ rfx::cold_spin ┆ 101 ┆ 9.8      │
└────────────────┴─────┴──────────┘
```

`bloodhound top` gives the same self and total numbers from the same tables.
