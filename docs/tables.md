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
  sketches/                    KLL latency sketches (empty until the eBPF tier adds spans)
  capture/                     raw logs; deleted after a successful seal unless run --keep-raw
```

runs/last holds the id of the newest run (the query commands accept `last` for it). The capture is removed by
`bh_sys.remove_file` / `remove_dir` (unlink and rmdir), after the tables are written and checked.

## Tables

Fact tables are sorted by `(tid, ts)` (samples, spans) or `(counter_id, ts)` (counters). Dimension tables
(`functions`, `frames`, `stacks`) have no time column. Ids are per run: join across runs on `functions.key`
(the cross-build function identity, below), never on the numeric ids.

### events

Not written yet (the next piece: context switches, page faults with `--fault-stacks`, signals, forks and exits).

### samples

On-CPU samples (perf cpu-clock), one row per sample. Off-CPU and fault samples are rows too, with their own `event`.

| column | type | meaning |
|---|---|---|
| `ts_ns` | uint64 | CLOCK_MONOTONIC ns (the perf clock); not yet relative to run start |
| `tid` | uint32 | thread id |
| `stack_id` | uint64 | node of the stack trie (`stacks`); 0 is the empty stack |
| `weight` | uint64 | ns for on-CPU samples (the sample period), ns off CPU, 1 per fault |
| `event` | dictionary<utf8> | `on_cpu`, `off_cpu`, `page_fault` (syscall next piece) |

### counters

The counter time series: hardware counters read at each `--counter-ms` tick (not yet a flag: 100 ms), and the
target's RSS from `/proc/PID/statm` (read by bloodhound, not the target), named `rss_kb`.

| column | type | meaning |
|---|---|---|
| `ts_ns` | uint64 | read time |
| `counter_id` | uint64 | id of the counter name in this run |
| `name` | dictionary<utf8> | counter name (`rss_kb`, perf counters by their names) |
| `value` | uint64 | value; perf counters scaled by enabled/running time |

### spans

Run phases (`kind` = `phase`, tid 0: `setup`, `target`) and one span per thread lifetime (`kind` = `thread`,
first to last event, named by the thread's comm). The span columns for nesting and arguments are present and zero
until the eBPF tier (syscall spans) lands.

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

### stacks: the prefix trie

A stack is one integer. `stacks` holds the trie: one row per node, node 0 is the empty stack (root, depth 0), and
every other node is one frame called from its parent.

| column | type | meaning |
|---|---|---|
| `stack_id` | uint64 | the node id (dense from 0); samples' `stack_id` is this |
| `parent_id` | uint64 | the caller's node; 0 for the outermost frame |
| `frame_id` | uint64 | the frame this node adds (`frames.frame_id`); 0 for the root |
| `depth` | uint64 | number of frames from the root; `depth(child) = depth(parent) + 1` |

Invariants (checked by `scripts/test.d/trace.sh`): ids are dense from 0; every parent id is smaller than the node's
id, so one forward pass sees parents first; depth follows the parent. A stack's frames are its path to the root:
"samples under function F" is "the frame of F is on that path", computed in one forward pass over `stacks`.

### Derived by readers

- Self samples of F: samples whose leaf frame (the frame of their `stack_id` node) belongs to F.
- Total samples of F: samples whose path contains a frame of F (once per sample, like the summary).

## manifest.json

```json
{
  "schema": "bloodhound.tables.v1",
  "tables": {
    "samples": {"rows": 1034, "batches": [{"rows": 1034, "min_ts_ns": 10089295206860, "max_ts_ns": 10090323255472}]},
    "functions": {"rows": 21, "batches": [{"rows": 21, "min_ts_ns": 0, "max_ts_ns": 0}]}
  },
  "lost": 0,
  "empty_stacks": 0,
  "spool": {"files": 10, "bytes": 159496, "write_errors": 0},
  "failed_tables": 0
}
```

- `tables.<name>.rows`: rows in the file; equals the sum of the batch rows.
- `tables.<name>.batches[i]`: rows of record batch i and the min and max of its time column (`ts_ns`, or
  `start_ns` for spans, `first_ns` for threads). Dimension tables have zero bounds. A time-range query skips
  batches whose range does not overlap it: the Arrow file footer has no statistics.
- `lost`: perf records the kernel dropped (ring full); `empty_stacks`: samples whose callchain was empty.
- `spool`: capture files, bytes, and failed writes during capture (a failed write means the run is incomplete).
- `failed_tables`: tables that did not write (their entry is absent); the run is not complete if this is not 0.

Sketches (`sketches/`, KLL latency summaries) and the events table are not written yet.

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

```sh
uv run snip.py runs/<run_id> rfx::hot_spin
# rfx::hot_spin: self 70.1 %, total 70.1 %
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

`bloodhound top` (next piece) gives the same self and total numbers from the same tables.
