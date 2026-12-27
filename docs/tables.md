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
  capture/                     raw logs (and binaries.txt: each mapped binary's build-id and content hash); deleted after a successful seal unless run --keep-raw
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

Off-CPU rows split by why the thread left the CPU. `off_cpu_preempted` is runnable time (the kernel switched the thread out
while it could run: perf's `MISC_SWITCH_OUT_PREEMPT`); `off_cpu` is blocked time (the thread waited: a sleep, a lock, I/O).
The eBPF tier's `off_cpu_bpf` is not split yet (its sched_switch program does not read `prev_state`). A summary or `top` row
splits the same way: `preempted_ms` and `blocked_ms`, with `value` their sum for `--off all`.

The stack of an off-CPU row is, in the perf tier, the thread's last on-CPU stack before the switch-out: a `SWITCH` record
carries no registers, and the context-switches sample that would carry the blocking stack is not delivered to an
unprivileged session (`perf_event_paranoid=2` drops its kernel-mode samples, and `exclude_kernel=0` is refused with EACCES).
So the row names the code the thread last ran, not the blocking call (a sleep's row names the decode call before it, and a
`bash -c 'sleep 0.3'` row names the libc code malloc ran last). The eBPF tier's stack is taken at the switch-out. Off-CPU
spans with no stack at all are counted in the headline and not in the rows (`off_cpu_without_stack` in the decode stats).

| column | type | meaning |
|---|---|---|
| `ts_ns` | uint64 | CLOCK_MONOTONIC ns (the perf clock); not yet relative to run start |
| `tid` | uint32 | thread id |
| `stack_id` | uint64 | node of the stack trie (`stacks`); 0 is the empty stack |
| `weight` | uint64 | ns for on-CPU samples (the sample period), ns off CPU, 1 per fault |
| `event` | dictionary<utf8> | `on_cpu`, `off_cpu` (`off_cpu_bpf` with the eBPF tier), `off_cpu_preempted` (perf tier: the thread was switched out while still runnable), `page_fault` (with `--fault-stacks`) |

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

Run phases (`kind` = `phase`, tid 0: `setup`, `attach`, `target`; `attach` is the wait for the collector's sessions, from the collector's start to the release), one span per thread lifetime (`kind` = `thread`, first to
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
| `switches_voluntary` | uint64 | switch-outs where the thread was not runnable (it blocked or yielded): switches minus the preempted ones |
| `switches_involuntary` | uint64 | switch-outs where the thread was preempted while runnable (perf tier; the kernel's `MISC_SWITCH_OUT_PREEMPT`) |

### functions

| column | type | meaning |
|---|---|---|
| `function_id` | uint64 | dense, per run |
| `name` | dictionary<utf8> | demangled name (`rfx::hot_spin`) |
| `key` | dictionary<utf8> | cross-build identity, `<module base name>!<stable name>` (`rfx!rfx::hot_spin`); what `diff` joins on |
| `self_on_cpu` | uint64 | on-CPU samples with this function as the leaf (sum over all rows is the on-CPU sample count) |
| `total_on_cpu` | uint64 | on-CPU samples with this function anywhere on the stack, counted once per sample |
| `self_off_cpu_ns` | uint64 | off-CPU time (blocked and preempted; sample weights, ns) with this function as the leaf |
| `total_off_cpu_ns` | uint64 | off-CPU time (blocked and preempted) with this function anywhere on the stack |
| `self_preempted_ns` | uint64 | the part of `self_off_cpu_ns` that was preempted (runnable), with this function as the leaf; blocked is the rest |
| `total_preempted_ns` | uint64 | the part of `total_off_cpu_ns` that was preempted, with this function anywhere on the stack |
| `def_file` | dictionary<utf8> | the function's declaration file (DWARF `DW_AT_decl_file`, followed through its abstract origin or specification); "" when DWARF has none |
| `def_line` | uint64 | the declaration line (`DW_AT_decl_line`); 0 when DWARF has none |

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
(`paired`, `added` or `removed`; a function on one side only is never paired), `verdict` (for a paired function `same`,
`up` or `down`, the change in its self share of on-CPU samples past the noise band; `added` or `removed` otherwise), the
shares of both runs, and `functions.collisions`.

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
| `line_approx` | uint64 | 1 when `line` is approximate (0 or 1): the line table's row at the pc had line 0, so the line is the nearest non-zero row of the function, or the call site of the inlined callee. 0 otherwise, and for runs sealed before this column existed (see "Query output"). |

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

A session is one `bench --abba` invocation (`pkg/cli/sets.blood`, the protocol in `pkg/analyze/protocol.blood`). It
writes `DIR/<session_id>/`:

- `a/`, `b/`: the two commands' sets (set.json and runs/), interleaved in ABBA order. Round i pairs A_i with B_i.
- `aa/a/`, `aa/b/`: the A/A block, the same command twice, interleaved (`--aa-rounds`, default `--runs`). It is the
  noise floor: its pairs say how far a delta must be before it can be told from drift.
- `session.json`: the pre-registration and the facts. `schema`, `session_id`, `gate` (the gate metric, fixed before
  the first run), `planned_comparisons` (1: one gate verdict per session), `rounds`, `aa_rounds`, `command_a`,
  `command_b`, `inputs`, `session_seq` (the host's count of sessions), `lock_path`, `lock_wait_ms` (how long the bench lock
  took), `loadavg` (at the end), `identical`, `allow_fail`, `skip_identical`, `sets`, and the band (`schema` is
  `bloodhound.session.v2`): `band_formula` (`max(3 x mde_pct, 0.5)`, or `fixed` with `band_fixed_pct`), `band_mult` (3) and
  `band_min_pct` (0.5) are pre-registered; `band_pct` and `mde_pct` are measured and written at the end.
- `diff.json`: the diff of `a/` against `b/` (the same document as `bloodhound diff`, with `interleaved: true`).
- `summary.json`: the verdict (below), the noise floor, the secondaries, the findings and the warnings.

stdout carries only `summary.json`'s content on one line. The session's order is fixed before the first run: an identical-
code probe (one A run and one B run), then the A/A block, then the remaining rounds.

`summary.json` (schema of `SessionSummary`):

- `verdict`: the gate's verdict block: `gate` (`target_wall_ns`, the default, or `counter.cycles`), `primary_verdict`
  (`faster`, `slower`, `same` or `inconclusive`), `reason` (why it is inconclusive, `""` otherwise), `ratio` (the time
  ratio B/A: below 1, B is faster), `ci_lo`, `ci_hi` (its 95% interval), `mde_pct` (the noise floor), `band_pct` (the practical band,
  in percent: a `same` interval must lie inside it), `band_formula` (how it was made: `max(3 x mde_pct, 0.5)` or `fixed`),
  `threshold_pct` (a deprecated alias of `band_pct`, the same value, kept for one schema version), `rounds`, `basis` (`paired rounds`, or `identical
  code`), and `post_hoc` (always false here; a verdict named after the fact is a `diff`, see below).
- `noise_floor`: `{metric, mde_pct, rounds, verdict, reason, unstable}` from the A/A block (see measure.noise_floor in
  docs/findings.md).
- `identical`: true when the two sides are the same code on the same work; then `note` is `no change (identical code)`,
  the A/B rounds are skipped, and the verdict is `same` with no timing judgement.
- `secondary`: the other metrics (`counter.instructions`, `counter.task_clock_ns`, `counter.cycles`, `user_ns`, `sys_ns`,
  `minflt`, `majflt`, `maxrss_kb`), each with `verdict`, `reason`, `ratio`, `ci_lo`, `ci_hi` and `descriptive: true`:
  they describe the session and never decide it. `counter.instructions` is a secondary, never a gate: it counts work, not
  time, and multiplexing biases it.
- `findings`: `[{code: "measure.noise_floor", metric, mde_pct, rounds}]`.
- `warnings`: a pair measured before on this host (the same gate and binary fingerprints; the host's `pairs.txt` in the
  lock directory counts them).
- `session_seq`, `lock_wait_ms`, `loadavg`, `dir`, `session_id`.

Rules a session applies (`pkg/analyze/protocol.blood`):

- A verdict is decided from the interval only, never from the point estimate. `faster` or `slower` needs the whole interval
  on one side of 1 past the band (`band_pct`); `same` needs the whole interval inside the band.
- The band is `band_pct = max(3 x mde_pct, 0.5)`: three of the session's own A/A floors, and at least 0.5 %. A quiet host
  therefore decides a 0.5 % effect, and a noisy one needs three times its floor. `--band-pct X` fixes the band instead
  (`band_formula: fixed`). A delta closer to 1 than the floor (`mde_pct`) is still `BelowNoiseFloor`.
- The judge is std's `analyze_ns` on the per-round pairs: a percentile bootstrap of the **median of the per-round ratios**.
  Not a ratio of medians: a slow round stays one outlier in a median of ratios, where it moves numerator and denominator
  separately in a ratio of medians. The round pair also cancels the host's drift inside it.
- An interval with zero width is `ZeroWidthCi` (not decisive). A point estimate closer to 1 than the noise floor is
  `BelowNoiseFloor`. An A/A block that says faster or slower is `UnstableEnvironment`: the whole session is inconclusive.
- A counter whose run was multiplexed (`counters_multiplexed`, or a mux ratio below 0.95 in any run) is `Multiplexed`.
- Identical code (`bh_capture.same_code`: every binary's build fingerprint, in the same roles), the same argv after the
  program, and the same inputs. The same binary with other arguments is another workload: it is judged, not skipped.
- The session's runs must share one `env_hash` and one set of input hashes; otherwise the session is refused.
- Every run must exit zero unless `--allow-fail` is given.
- `instructions` is refused as a gate (`bench --gate counter.instructions` exits 2 with the reason).

`bloodhound verdict MAIN HELDOUT` combines two sessions' `summary.json` on one gate, with the rule `noninferior` (the
default, `--rule noninferior`): `keep` is true only when the main session is `faster` (past its band) and the held-out
session is **not slower**, meaning its time-ratio interval's upper end (`held_ci_hi`) is under its bound (`held_bound`:
1 + the held-out session's band). A `same` or `inconclusive` held-out session passes while its upper end is under the
bound; a `slower` one does not, and neither does a held-out session with no judged interval. The combined `verdict` is
`faster` when kept, `slower` when either session is `slower`, otherwise `inconclusive` with `MainNotFaster` (the main is not
`faster`) or `HeldOutInferior` (the held-out bound fails). `--rule both-faster` is the earlier rule: `faster` only when both
are faster, `HeldOutDisagrees` otherwise. Sessions on different gates, or with different `band_formula`s, are refused (exit
2, the reason named). It prints `{main, held, main_session, held_session, rule, keep, held_ci_hi, held_bound, verdict}`.

## Verdicts (`bloodhound diff`)

`diff BASE CURRENT` (sets or runs) prints one JSON object (`pkg/analyze/verdict.blood`, `pkg/cli/commands.blood`):

- `comparable`: `{ok, forced, refused, warnings}`. A refusal is exit 2 with `{error, base, current, fields, hint}`
  naming the hard fields that differ; `--force` compares anyway and lists them in `warnings`.
- `interleaved`: true when the two sides are `a/` and `b/` of one session (`session.json` in their parent directory).
- `verdict`: the primary verdict: `metric`, `why`, `verdict`, `primary_verdict` (the same value, under its protocol
  name), `reason`, `post_hoc`, `method`, the medians (`base`, `current`), `ratio`, `ci_lo`, `ci_hi`, and the run counts.
  The primary is the gate `target_wall_ns` by default. `--metric NAME` names another metric, which is **post hoc**: the
  verdict is `inconclusive` with reason `PostHoc` and `post_hoc: true`; the metric's row is still in `deltas`.
- `deltas`: every metric both sets have, worst first, each with `name`, `base`, `current` (medians), `delta`, `pct`,
  `ratio` (current over base), `ci_lo`/`ci_hi` (its 95% interval), `verdict`, `reason`, `method`, `n_base`,
  `n_current`.
- `functions`: the function diff (`functions.functions[]`, joined on `key`), with `verdict` `same`, `up`, `down`,
  `added`, `removed` or `inconclusive`, `reason`, and `basis`: `band` (two single runs: the noise band of
  the single-run diff) or `runs` (per-run shares: `InsufficientSamples` under six runs, `OverlappingRange` when the
  runs of the two sides overlap and the medians differ).

**Timing across sets.** A timing metric (`target_wall_ns`, `wall_ns`, `user_ns`, `sys_ns`, `counter.task_clock_ns`,
`counter.cycles`) gets no verdict unless both sides are one interleaved session: otherwise `inconclusive` with reason
`NotInterleaved`, its ratio and interval kept as description. Exact counts (syscalls, faults, switches) still compare exactly.

Each metric's `verdict` is one of:

- `better` or `worse`: the interval of current over base lies wholly outside the 2% band, on the metric's side
  (`analyze_ns`, the paired-ratio judge of `std.perf.stats`: a bootstrap interval of the median pair ratio, the MAD and
  IQR gates and the bimodality check). Values are scaled to whole numbers first: ratios, percentages and rates by a
  million, the rest as they are. Pairs are by index (the ABBA sets pair their own runs).
- `same`: the interval lies inside the 2% band (or an exact count is equal).
- `inconclusive` with `reason`: `InsufficientSamples` (fewer than six runs on a side; every noisy metric of a single
  run), `InvalidSamples` (a zero value in a paired metric: no ratio exists), `OverlappingCi`, `BelowThreshold`,
  `Noisy` (dispersed pairs), `Bimodal` (two clusters), `NoDirection` (the metric has no better side), `NotInterleaved`
  (a timing metric across sets), `PostHoc` (the primary named after the fact).
- `method`: `exact` for a count (`syscall.*.calls`, `.errors`, `.bytes`, the page faults, switches, and any count
  with no spread on either side when each side has two runs): equal is `same`, otherwise `better` or `worse` with a
  degenerate interval (`ci_lo` = `ci_hi` = `ratio`); `paired` for the analyze_ns judge; `none` when there is nothing
  to judge.

Single runs: a noisy metric is `inconclusive` with `InsufficientSamples` (and a timing metric `NotInterleaved`); a
deterministic count is still exact.

## Query output

The query commands print one JSON document on stdout (compact, one line), and their errors on stderr with exit status 1
(a refusal of the command line is 2). `RUN` is a run directory, or `last` (the id in runs/last). Times in `--from-ms`
and `--to-ms` count from the run's origin (the start of the `target` phase, manifest `origin_ns`). Field names below are
the JSON names; `u64::MAX` (18446744073709551615) stands for "none" where a row names no function.

### top

`top RUN [--kind function|on_cpu|off_cpu|syscall|fault] [--by self|total|count|time] [-n N] [--from-ms MS] [--to-ms MS]`
prints `TopOut`: `run` (the directory), `kind`, `by`, and `rows`, largest first. Each row:

| field | type | meaning |
|---|---|---|
| `rank` | u64 | 1 for the largest row, then 2, ... |
| `name` | str | the function's demangled name (`rfx::hot_spin`), or the syscall's name |
| `value` | f64 | the measure, in the unit of `metric` |
| `metric` | str | `self_pct` or `total_pct` (function, on_cpu: percent of the on-CPU samples), `self_off_cpu_ms` or `total_off_cpu_ms` (off_cpu), `calls` or `total_ms` (syscall, by count or time), `faults` (fault: the count of page-fault samples) |
| `user_location` | str | `file:line` of the innermost user frame of the row's heaviest stack ("" when unknown) |
| `function_id` | u64 | the function's id in the run (`functions`); u64::MAX for a syscall row |
| `stack_id` | u64 | the row's heaviest stack (the trie node `explain` takes); 0 when it has none |

`--kind fault` needs the run's page-fault stacks (`run --fault-stacks`): without them it is refused with that hint. Its
rows are the functions whose leaf samples are page faults; `value` is the count.

`top RUN --stacks FUNCTION [--kind function|off_cpu|fault] [-n N]` prints `StacksOut`: `run`, `function` (the name as
given), `kind`, `total` (the function's count of the kind, over its leaf samples), and `stacks`, its heaviest stacks
first. Each stack:

| field | type | meaning |
|---|---|---|
| `rank` | u64 | 1 for the heaviest |
| `stack_id` | u64 | the trie node (`explain` takes it) |
| `hash` | u64 | the stack's `hash` (`stacks`): same-build identity; joins stacks of runs with one `target_build_id` |
| `path_hash` | u64 | the stack's `path_hash`: the cross-build identity (function keys only) |
| `count` | u64 | the stack's count of the kind |
| `share_pct` | f64 | `count` as a percent of `total` |
| `path` | [str] | the function names from the root to the stack's leaf, outermost first |

Several stacks can share one `path_hash` (the same functions reached at different call sites): they are listed apart. An
unknown function is refused, naming the function.

`top --set SET` (no RUN) prints `SetTopOut`: `set`, `kind`, `runs`, and `rows` (`SetTopRow`: `key`, `name`, `runs`,
`self_median_pct`, `self_min_pct`, `self_max_pct`, `spread_pct`, `total_median_pct`), each function's median and spread
over the set's runs (a run that did not see a function counts it as 0).

### explain

`explain RUN STACK_ID [--kind on_cpu|off_cpu]` prints `ExplainOut`: `run`, `stack_id`, `kind`, `unit` (the kind's unit:
samples or ns), `self_count` and `total_count` (the node's own and subtree counts), `self_pct` and `total_pct` (of the kind's
total), `user_file` and `user_line` (the innermost user frame), and `frames`, the stack's frames root first. Each frame
(`FrameOut`): `depth`, `stack_id`, `function`, `module`, `file`, `line`, `inline_depth` (0 = innermost), `inlined_into`
(the caller's function when this frame is inlined, "" otherwise), `user_file` and `user_line`.

### hot-path

`hot-path RUN [--kind on_cpu|off_cpu] [--min-pct P] [-n N] [--from-ms MS] [--to-ms MS]` prints `HotPathOut`: `run`, `kind`,
`unit`, `total_count` (the kind's total), `min_pct` (P), `path` (the steps followed from the root while each keeps at least P
percent of its parent), `stop_stack_id` (where the path stops), and `fanout` (the N heaviest groups of children of that
node). Each step (`PathOut`): `stack_id` (the group's heaviest node), `depth`, `function`, `location` (the frame's place as the
trie records it, file:line when known), `user_location`, `total_count`, `nodes` (how many trie nodes the function covers
there: one function at several call sites is several nodes), `pct_of_total` and `pct_of_parent`.

### hist

`hist RUN NAME [--kind syscall|function|phase] [--from-ms MS] [--to-ms MS]` (NAME may be `kind.name`, e.g. `phase.target`)
prints `HistOut`: `run`, `kind`, `name`, `source` (`sketch`: the run's KLL sketch; `window`: rebuilt from the spans in the
window), `count`, `min_ns`, `p50_ns`, `p90_ns`, `p99_ns`, `p999_ns`, `max_ns` (floats, ns), and `total_ns` (exact).
`hist RUN` with no NAME prints `HistList`: `run` and `sketches`, one `SketchEntry` per sketch file (`kind`, `name`, `file`).
The phases a run has are `setup`, `attach` (the wait for the collector's sessions, between the target's setup and its
release) and `target`.

### report

`report RUN` prints the run's `summary.json` (`bloodhound.summary.v1`, the same text `seal` and `run` print); `metrics.json`
and `findings.json` are written next to it. Top-level fields: `schema`; `run` (`id`, `label`, `argv`, `cwd`, `exe`, `wall_ns`,
`target_wall_ns`, `exit_code`, `signalled`, `sample_hz`, `collectors`, `bloodhound_version`, `kernel`); `headline` (one
object: `wall_ms`, `target_wall_ms`, `user_ms`, `sys_ms`, `cpu_util`, `maxrss_kb`, `syscalls`, `syscall_errors`,
`syscall_ms`, `ctx_switches_voluntary`, `ctx_switches_involuntary`, `page_faults_minor`, `page_faults_major`,
`samples_on_cpu`, `off_cpu_ms`, `ipc`, `counters_multiplexed`, `counter_mux_min`, `drops`, `throttled`);
`top_syscalls` and `by_physical` and `off_cpu` (arrays of the rows the summary ranks); `hot_functions` (rows with
`function_id`, `stack_id`, `function`, `self_pct`, `total_pct`, `user_location`, `inlined_into`); `findings` (the
ranked findings: `code`, `severity`, `subject`, `title`, `value`, `threshold`, `function_id`, `nr`, `stack_id`, `next`),
`all_findings` and `findings_total`; `diff` (null unless the run had a baseline: see `diff` below); `dir` (the run
directory); `next` (the suggested next commands, as text); and `metrics` (the flat metrics that `diff` and `bench` read).
The summary has no phase list: the phases are in `hist` and in the `spans` table.

### seal

`seal CAPTURE` (a `capture/` directory, or a run directory whose capture was kept) writes a new run and prints its summary
(as `report` does). `--binaries DIR` finds a mapped binary that has moved, by the build-id or the content hash recorded
in `capture/binaries.txt`; a module found under another file name keeps the name it is found under (`functions.key`).

### diff

`diff BASE CURRENT [--metric NAME] [--force]` prints `DiffOut`: `base` and `current` (the run directories), `base_runs` and
`current_runs` (the runs each side aggregates: 1 for a run directory), `comparable` (`ok`, `forced`, `refused` (the fields
that differ), `warnings`), `verdict` (`PrimaryOut`: `metric`, `found`, `why`, `method`, `primary_verdict`, `verdict`,
`reason`, `base`, `current`, `ratio`, `ci_lo`, `ci_hi`, `n_base`, `n_current`, `post_hoc`), `deltas` (one verdict per
metric), `functions` (the functions paired on `key`: `functions`, `collisions`, `note`, `unsymbolized_base`,
`unsymbolized_current`; see "Verdicts" below), `stacks` (the top stacks of both runs, paired on `hash` or on `path_hash`:
`method`, `paired`, `added`, `removed`, `base_samples`, `cur_samples`, `multi_base`, `multi_cur`, `note`, `stacks`), and
`interleaved` (the interleaved-run fields). A run sealed before the keyed `functions` table existed is refused for the
pairing with "seal it again".

### bench, verdict

`bench` prints `BenchOut`: `set` (the set's directory), `set_id`, `kind`, `runs`, `warmup` and `command` (the measured command
line). The sessions it writes are described in "Sessions" below. `verdict` prints the combined verdict of two sessions
(see "Verdicts" below).

### doctor, last

`doctor` prints the environment checks as JSON (`Doctor`: `kernel`, `perf_event_paranoid`, `perf_sampling_on_child`, `perf_detail`, `ebpf_active`, `ebpf_detail`). `runs/last` holds the newest run's id and a trailing newline; the query
commands read it for `last`.

### events

No query command reads the `events` table yet. Its `page_fault` rows are read by `top --kind fault` (with the `samples`
table, which holds the same faults with their weights); the others (`switch_out`, `fork`, `exit`, `exec`) are for the
reader of the table.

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

## Query output

The JSON of the query commands. Each command's own options are in `pkg/cli/README.md`. A run sealed before a field
existed has no column for it: the field reads as its empty value (`""`, `0` or `false`), never as an error.

### top

`{run, kind, by, rows: [...]}`, the rows sorted by `value` (largest first) and numbered from `rank` 1.

| field | type | meaning |
|---|---|---|
| `rank` | uint64 | 1-based position in the sorted rows |
| `name` | str | the function's demangled name (`function`, `off_cpu`); the span name for `syscall` rows |
| `value` | f64 | in the unit of `metric` |
| `metric` | str | `self_pct` or `total_pct` (percent of on-CPU samples); `self_off_cpu_ms` or `total_off_cpu_ms` (blocked time); `calls` or `total_ms` for `syscall` rows |
| `user_location` | str | `file:line` of the nearest frame in the program's own sources, from the row's heaviest stack (`stack_id`), at that frame or outward toward the root; `""` when there is none |
| `user_location_kind` | str | what `user_location` is. `definition`: the row's own function is in the program's sources, so the line is in its own code. `call_site`: the function is outside the program's sources (Blood std, the runtime, a library), so the line is where the program called it. `""` when there is no `user_location` |
| `def_location` | str | the function's own declaration as `file:line` (`functions.def_file`, `def_line`); `""` when DWARF has none, and for `syscall` rows |
| `function_id` | uint64 | into `functions`; `18446744073709551615` (u64::MAX) for a `syscall` row, which names no function |
| `stack_id` | uint64 | the trie node of the row's heaviest stack; `explain` takes it; 0 when the row has none |

A runtime helper row (`std.rt.buf_free_bytes`, say) is the case that needs both: its `user_location` is the call site
in the program (`call_site`), and its `def_location` is where the helper is declared.

### explain

`{run, stack_id, kind, unit, self_count, total_count, self_pct, total_pct, user_file, user_line, user_location_kind, frames: [...]}`.
The counts are the node's own and its subtree's, in `unit` (`samples` for on_cpu, `ns` of blocked time for off_cpu);
`self_pct` and `total_pct` are their shares of the kind's total.

| field | type | meaning |
|---|---|---|
| `run` | str | the run directory |
| `stack_id` | uint64 | the trie node explained |
| `kind` | str | `on_cpu` or `off_cpu` |
| `unit` | str | `samples` or `ns` |
| `self_count`, `total_count` | uint64 | the node's own and subtree counts, in `unit` |
| `self_pct`, `total_pct` | f64 | their shares of the kind's total, in percent |
| `user_file`, `user_line` | str, uint64 | the nearest frame in the program's own sources, at the node or outward; `""` and 0 when none |
| `user_location_kind` | str | `definition` or `call_site` for `user_file:user_line`, as in `top`; `""` when none |
| `frames` | array | the node's path from the root, root first; `frames[-1]` is the node itself |

Each entry of `frames`:

| field | type | meaning |
|---|---|---|
| `depth` | uint64 | the trie depth of this frame (number of frames from the root) |
| `stack_id` | uint64 | the trie node of the path up to this frame |
| `function` | str | the function's demangled name |
| `module` | str | the module (binary or shared object) |
| `file`, `line` | str, uint64 | the source location of this frame: for an innermost inline level, the line-table row at the pc; for an outer one, the call site of the frame inlined into it. `0` when unknown |
| `line_approx` | bool | true when `line` is approximate. The row at the pc had line 0 (a compiler artefact), so `line` is the nearest non-zero row of the same function or, when there is none, the call site of the inlined callee (or the declaration of a function that is not inlined). `file` goes with it |
| `inline_depth` | uint64 | 0 for the innermost inline level; grows outward |
| `inlined_into` | str | the function this inline level sits in (`""` when not inlined) |
| `user_file`, `user_line` | str, uint64 | the nearest frame in the program's own sources, at this frame or outward (`""`, 0 when none) |
| `user_location_kind` | str | `definition` (the frame is in the program's sources) or `call_site` (the location is an outer frame's); `""` when none |
| `def_location` | str | this frame's function declaration as `file:line`; `""` when DWARF has none |

### Columns behind these fields

`frames.line_approx` (uint64, 0 or 1) carries `line_approx`. `functions.def_file` and `functions.def_line` carry
`def_location`: the function's `DW_AT_decl_file` and `DW_AT_decl_line`, followed through its abstract origin or
specification. The kind of a user location is not stored: it follows from the frame's own file (see above).