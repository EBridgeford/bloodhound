# bloodhound DB schema (`bloodhound.db.v1`)

Each run is one SQLite 3 file. `bh_store.write_report` writes it from a `bh_model.Report`; the
bloodhound CLI calls it after the run. Agents query it with `sqlite3 run.db`. Every table and column is named after the
field of the Report type it stores, so the JSON summary and the DB use the same words. Identifiers that
are SQL keywords are bracket-quoted in the schema (the `end` column of `mappings` is `[end]`).

Units: times and sizes are integers (ns, bytes, KB where the name says `_kb`); `*_pct` are percentages;
`weight` is in the unit of its sample kind (ns for `on_cpu`, `off_cpu` and `syscall`; faults for `page_fault`).
Values of u64 fields are stored as SQLite integers, so anything at or above 2^63 reads back negative
(no real counter gets there).

## Tables

| Table | Rows | Columns |
|---|---|---|
| `run` | 1 | `schema`, `id`, `label`, `argv` (JSON array text), `cwd`, `exe`, `wall_ns`, `exit_code`, `signalled` (0/1), `sample_hz`, `bloodhound_version`, `kernel`, `lost` (kernel records dropped), `empty_stacks` (samples with no user stack) |
| `collectors` | one per collector | `name`, `active` (0/1), `detail` (why it did not run, else empty) |
| `usage` | 1 | `user_ns`, `sys_ns`, `maxrss_kb`, `minflt`, `majflt`, `nvcsw`, `nivcsw`, `blockio` (wait4 rusage of the whole process tree) |
| `counters` | one per perf counter | `name`, `value` (scaled when multiplexed), `enabled_ns`, `running_ns` |
| `syscalls` | one per syscall number seen | `nr`, `name`, `calls`, `errors`, `total_ns`, `max_ns`, `min_ns`, `bytes` (positive returns of read/write family) |
| `syscall_hist` | only nonzero buckets | `nr`, `bucket`, `lo_ns`, `hi_ns` (NULL for bucket 63), `count`. Bucket i holds durations with floor(log2 ns) = i; bucket 0 is [0, 2) ns |
| `threads` | one per thread | `pid`, `tid`, `comm`, `samples`, `on_cpu_ns`, `off_cpu_ns`, `switches`, `preempted` (involuntary switches) |
| `mappings` | one per executable mapping | `pid`, `start`, `[end]`, `pgoff`, `path` |
| `frames` | one per symbolized location | `id`, `addr`, `module`, `offset` (in the file), `function` (demangled, "" if unknown), `symbol` (raw), `file`, `line`, `lang` (rust, blood, c, cpp, unknown), `inline_depth` (0 = innermost; callers of inlined code count up) |
| `stack_frames` | one row per frame of each stack | `stack`, `depth` (0 = leaf, larger = closer to the root), `frame` (= `frames.id`) |
| `samples` | one per (stack, kind) | `stack`, `kind` (`on_cpu`, `off_cpu`, `page_fault`, `syscall`), `count`, `weight` |
| `functions` | one per (function, kind) | `function`, `module`, `file`, `line`, `lang`, `kind`, `self_count` (samples whose leaf is here), `total_count` (samples with it anywhere on the stack, once per stack), `self_weight`, `total_weight`, `self_pct`, `total_pct` (of all samples of that kind), `user_file`, `user_line` (the user-code site, "" and 0 if none), `inlined_into` (the outermost function of the inline chain, "" if none) |
| `probes` | one per uprobe-traced function (`--probe`) | `function`, `module`, `calls`, `total_ns`, `max_ns`, `hist` (JSON array of 64 log2 counts) |
| `metrics` | one per metric | `name`, `value`, `unit`, `better` (lower, higher, neither): the flat numbers `--baseline` diffs |
| `findings` | one per finding | `code` (stable, e.g. `cpu.hot_function`), `severity` (info, low, medium, high), `subject`, `title`, `detail`, `metric`, `value`, `threshold`, `user_file`, `user_line` (set for `cpu.hot_function`; "" and 0 otherwise) |
| `meta` | fixed keys | `schema` = `bloodhound.db.v1`, `report_schema` (the Report's schema), `summary_json` (the JSON summary this run printed) |

A stack is a row of `stack_frames` per frame: `stack` is the id the `samples` rows refer to.

## Indexes

- `frames_id` on `frames(id)`: joins from `stack_frames.frame`.
- `stack_frames_stack` on `stack_frames(stack)`: reads one stack.
- `samples_stack` on `samples(stack)`: joins from stacks to their samples.
- `functions_kind_self` on `functions(kind, self_count)`: "hottest functions of a kind".

## Views

- `hot_functions`: on-CPU functions by `self_pct` descending, with `location` (`file:line`, empty when unknown).
- `top_syscalls`: every syscall with `avg_ns`, `avg_bytes`, and `calls_rank` and `time_rank` (1 = most calls, most total time). Sorted by calls; `ORDER BY time_rank` sorts by time.
- `folded_stacks`: one row per (kind, stack): `folded` is the stack in Brendan Gregg's format, `root;...;leaf`, with `count` and `weight`. Feed `folded` and `count` (or `weight`, for time) to `flamegraph.pl`. Needs SQLite 3.44+ for `group_concat(... ORDER BY ...)`.
- `off_cpu_functions`: off-CPU functions by `self_weight` (ns blocked) descending.
- `thread_summary`: threads by `on_cpu_ns`, with `on_cpu_pct` of the run's wall time.
- `findings_by_severity`: findings ordered high to info, then by code.

## Examples

Each block below runs against a synthetic run (`store_tool sample`) in `scripts/test.d/store.sh`. A
`-- expect:` line is the first line the query must print.

Headline numbers of the run:

```sql
-- expect: sample-1000000000|sample|0|2000000000
SELECT id, label, exit_code, wall_ns FROM run;
```

The top functions on CPU, with where they are:

```sql
-- expect: app.parse_row|src/parse.blood:42|63.16
SELECT function, location, self_pct FROM hot_functions LIMIT 5;
```

Which syscalls are called most, and which take the most time:

```sql
-- expect: write|200|20000
SELECT name, calls, avg_ns FROM top_syscalls ORDER BY calls_rank LIMIT 5;
```

```sql
-- expect: read|9600000
SELECT name, total_ns FROM top_syscalls ORDER BY time_rank LIMIT 1;
```

The latency histogram of `write` (only nonzero buckets):

```sql
-- expect: 10|1024|2048|150
SELECT bucket, lo_ns, hi_ns, count FROM syscall_hist WHERE nr = 1 ORDER BY bucket;
```

Folded stacks for a flamegraph, hottest first:

```sql
-- expect: app::main;app.parse_row|60
SELECT folded, count FROM folded_stacks WHERE kind = 'on_cpu' ORDER BY count DESC LIMIT 3;
```

Time spent blocked, by function:

```sql
-- expect: read|40000000
SELECT function, self_weight FROM off_cpu_functions;
```

Per-thread CPU share of the run:

```sql
-- expect: 1000|prog|4.75475475
SELECT tid, comm, on_cpu_pct FROM thread_summary LIMIT 1;
```

Which functions are hot, joined from raw samples (leaf frame of each on-CPU stack):

```sql
-- expect: app.parse_row|60
SELECT f.function, SUM(s.count) AS samples
FROM samples AS s
JOIN stack_frames AS sf ON sf.stack = s.stack AND sf.depth = 0
JOIN frames AS f ON f.id = sf.frame
WHERE s.kind = 'on_cpu'
GROUP BY f.function
ORDER BY samples DESC;
```

The full call path of an inlined location (depth 0 is the innermost frame):

```sql
-- expect: app::hash_row|0
SELECT f.function, f.inline_depth
FROM stack_frames AS sf
JOIN frames AS f ON f.id = sf.frame
WHERE sf.stack = 2
ORDER BY sf.depth;
```

The findings an agent should act on first:

```sql
-- expect: high|cpu.hot_function|app.parse_row
SELECT severity, code, subject FROM findings_by_severity;
```

Collectors that did not run, and why:

```sql
-- expect: bpf|0|bpf: EPERM (needs CAP_BPF and CAP_PERFMON)
SELECT name, active, detail FROM collectors WHERE active = 0;
```

CPU time of the process tree (user plus system):

```sql
-- expect: 1800000000
SELECT user_ns + sys_ns AS cpu_ns FROM usage;
```

Where a mapping of the traced binary sits in memory:

```sql
-- expect: /work/prog|0x400000
SELECT path, printf('0x%x', start) FROM mappings;
```

The flat metrics that `--baseline` diffs, by name:

```sql
-- expect: cpu.samples|95.0|samples|neither
SELECT name, value, unit, better FROM metrics ORDER BY name;
```

Samples per stack and kind, with the stack's leaf function:

```sql
-- expect: 1|on_cpu|25|25025025|memcpy
SELECT s.stack, s.kind, s.count, s.weight, f.function
FROM samples AS s
JOIN stack_frames AS sf ON sf.stack = s.stack AND sf.depth = 0
JOIN frames AS f ON f.id = sf.frame
WHERE s.stack = 1 AND s.kind = 'on_cpu';
```
