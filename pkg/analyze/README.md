# bh_analyze

The analysis and summary layer of bloodhound. Pure Blood: it takes a `bh_model.Report` (the
symbolized result of one run) and fills in what agents read: per-function numbers, a flat metric
table, ranked findings, and the compact JSON summary. It has no caps and no I/O.

Depends only on `bh_model` (`../model`).

## API

```blood
derive(mut r: bh_model.Report)              // fills r.functions, r.metrics, r.findings
bh_analyze.build_functions(r) -> Vec<FunctionStat>
bh_analyze.build_metrics(r) -> Vec<Metric>
bh_analyze.build_findings(r) -> Vec<Finding>   // unranked; derive ranks them
bh_analyze.rank_findings(list) -> Vec<Finding> // severity, value/threshold, code, subject; cap per code

summarize(r: Report, dir: str, baseline: Option<Summary>) -> Summary   // call derive first; dir is the run directory
Summary.encode(s) -> str                      // compact JSON for summary.json (metrics left out)
Summary.encode_metrics(s) -> str              // the metric map, for metrics.json
Summary.load(text, metrics_text) -> Summary fails { std.json.Bad }   // accepts what encode and encode_metrics write
diff(base: Summary, cur: Summary) -> Vec<MetricDelta>    // the baseline section: each metric's base, current, delta, pct (facts only)
spread_of(xs) -> Spread                                    // n, median, iqr, mad, min, max of one side (facts.blood)
metric_facts(name, base, cur, paired) -> MetricFacts       // one metric's facts: spreads, median ratio, time ratio, its 95 % interval and basis
facts_all(base: [MetricSeries], cur: [MetricSeries], paired) -> Map<str, MetricFacts>   // every shared metric, by name
noise_floor(metric, aa_cur, aa_base) -> NoiseFloor         // the A/A block's interval as the floor (protocol.blood)
compare_meta(base: [MetaField], cur: [MetaField]) -> Comparability   // every field whose values differ, both values
share_facts(fd, bself, cself, btot, ctot) -> FnDelta       // a function's self and total shares over the runs, with ranges
```

Facts (facts.blood, protocol.blood, diff.blood): a metric's values give their spreads (median, IQR, MAD, min, max) and the
ratio of medians; the time ratio and its 95 % interval come from std.perf.stats.analyze_ns (the paired-ratio bootstrap) when
the values have spread, and are exact when they are counts with none. Nothing here judges a change: no direction, no band, no
verdict word. The fields are in docs/tables.md ("Facts").

`Summary` has `schema: "bloodhound.summary.v1"`, `run`, `headline`, `top_syscalls`, `hot_functions`,
`by_physical`, `off_cpu`, `processes` and `process_images` (procs.blood: the top process images by on-CPU), `findings`,
`findings_total`, `diff` (null without a baseline), `dir`, `next`, and `metrics`. summary.json holds all of them but `metrics` (written as `{}`); the metric map is in `metrics.json`
beside it, and `Summary.load` reads both. The row ids (`function_id`, `nr`, `next`) are documented in
`docs/findings.md` (Drill-down).

## Functions

One row per sample kind (`on_cpu`, `off_cpu`, `page_fault`, `syscall`) and function. The key is
the function name and module; unknown frames fall back to the symbol, then `module+0xOFFSET`, then
`[unknown]+0xADDR` when no module is known.

- `self_*`: samples whose leaf frame (inline depth 0) is in the function.
- `total_*`: samples whose stack contains the function, counted once per stack, so recursion does
  not double count.
- `*_pct`: percent of all samples of that kind, by count.
- `file`/`line`: the hottest frame of the function for that kind (the fallback is its first frame
  with a file).

## Metrics

`value` is in the unit shown. "better" says which direction is good; `neither` metrics are
informational and always diff as `same`. A metric's direction is a function of its name
(`better_of`), so a summary can be diffed without the report it came from.

| name | unit | better | notes |
|---|---|---|---|
| `wall_ns` | ns | lower | the run's wall time, including bloodhound's setup and tail |
| `target_wall_ns` | ns | lower | the target's own wall time: from its release to its exit. `diff` prefers it over `wall_ns` |
| `drops` | count | lower | records the run did not keep: perf lost, eBPF ring drops and unreadable stacks |
| `user_ns`, `sys_ns` | ns | lower | rusage of the process tree |
| `cpu_util` | ratio | neither | (user + sys) / wall; above 1 when threads overlap |
| `maxrss_kb` | kb | lower | peak resident set |
| `minflt`, `majflt` | count | lower | page faults, minor and major |
| `nvcsw`, `nivcsw` | count | lower | voluntary and involuntary context switches |
| `syscalls.calls`, `syscalls.errors` | count | lower | only when syscall data exists |
| `syscalls.total_ns` | ns | lower | summed over threads; can exceed wall |
| `syscalls.per_sec` | per_sec | lower | calls per second of wall time |
| `syscall.<name>.calls`, `.errors` | count | lower | `<name>` is `nr<N>` when unnamed |
| `syscall.<name>.total_ns` | ns | lower | |
| `syscall.<name>.bytes` | bytes | neither | positive returns of the read/write family |
| `counter.<name>` | count | lower | perf counters as scaled by the collector (value x enabled / running) |
| `counter.<name>.raw` | count | lower | the kernel's count before scaling (absent when the capture did not keep it: runs sealed from captures made before counters kept their times) |
| `counter.<name>.mux` | ratio | neither | running / enabled: the share of the enabled time the counter held a PMU slot. Below `COUNTER_MUX_MIN` (0.95) for a hardware counter, its count is a scaled estimate; absent without timing |
| `counters_multiplexed` | bool (0 or 1) | neither | some hardware counter's mux ratio is below 0.95; the same flag is `headline.counters_multiplexed` in summary.json, with `headline.counter_mux_min` the lowest ratio |
| `ipc` | ratio | higher | instructions / cycles, when both counters exist |
| `cache_miss_rate` | ratio | lower | cache-misses / cache-references |
| `branch_miss_rate` | ratio | lower | branch-misses / branch-instructions |
| `samples.on_cpu`, `samples.off_cpu` | count | neither | sample counts |
| `off_cpu_ns` | ns | lower | only when off-CPU samples exist |
| `threads` | count | neither | threads seen |
| `lost` | count | lower | records the kernel dropped |
| `empty_stacks` | count | lower | samples with no user stack |
| `fn.<function>.self_pct` | pct | neither | top 20 on-CPU functions |

## Findings

Every finding has `code`, `severity` (`high`, `medium`, `low`, `info`), `subject`, `title`,
`detail`, `metric`, `value` and `threshold`. `value` and `threshold` are in the unit of `metric`,
except `syscall.small_io`, where they are average bytes per call. Severity comes from the estimated
share of wall time (at least 25% high, 5% medium, 1% low), or, when no time applies, from value
over threshold (4x high, 2x medium, 1x low). The order is severity, then value over threshold,
then code, then subject, and each code keeps at most 8 findings.

| code | trigger | metric |
|---|---|---|
| `syscall.excessive` | at least 1000 calls and at least 5000 calls per second of wall time | `syscalls.per_sec` |
| `syscall.small_io` | read/write family, at least 1000 calls, average under 512 bytes | `syscall.<name>.bytes` |
| `syscall.errors` | at least 100 errors and at least 10% of calls | `syscall.<name>.errors` |
| `syscall.slow` | one syscall with at least 10% of wall time | `syscall.<name>.total_ns` |
| `syscall.unexpected` | fsync/fdatasync at least 100 calls; sched_yield at least 1000; mmap and munmap at least 1000 each | `syscall.<name>.calls` |
| `cpu.hot_function` | self at least 5% of on-CPU samples | `fn.<f>.self_pct` |
| `cpu.hot_path` | total between 50% and 95%, self at most 20% of total | `fn.<f>.total_pct` |
| `offcpu.blocking` | off-CPU time at least 20% of wall | `off_cpu_ns` |
| `mem.page_faults` | minor faults at least 1000 and 10000 per second; or any major fault | `minflt`, `majflt` |
| `mem.rss` | peak RSS at least 1 GiB | `maxrss_kb` |
| `sched.involuntary` | at least 100 and 500 per second | `nivcsw` |
| `sched.voluntary` | at least 500 and 5000 per second | `nvcsw` |
| `cpu.low_ipc` | IPC under 0.5 with at least 1M cycles | `ipc` |
| `cpu.cache_misses` | miss rate at least 5% with at least 1M references | `cache_miss_rate` |
| `cpu.branch_misses` | miss rate at least 2% with at least 1M branches | `branch_miss_rate` |
| `threads.imbalance` | busiest thread at least 2x the mean of the threads that ran | `threads.on_cpu_max_over_mean` |
| `data.lost` | any lost record (subject `lost`), or empty stacks at least 1% of on-CPU samples (subject `empty_stacks`); severity low | `lost`, `empty_stacks` |
| `data.dropped` | the run dropped records (`drops` above zero): perf lost, eBPF ring drops, or stacks the eBPF tier could not read; severity medium | `drops` |
| `data.collector_missing` | a collector did not run; detail says why; severity info | `collector.<name>.active` |

What each code means and how to fix it is in `docs/findings.md`. Thresholds live in one place:
`thresholds.blood`.

## Diff

`diff(base, cur)` gives the facts of the metrics both summaries have (`facts.blood`): each side's spread, the
ratio of medians, and the time ratio with its 95 % interval when the values have spread. It judges nothing: no direction
and no band. Read the interval against 1 and against the metric's noise floor (docs/tables.md, "Facts").

Wall-clock metrics are noisy. Compare runs of the same program on an idle machine, and treat small
swings in `wall_ns`, `target_wall_ns`, `user_ns`, `sys_ns` and `off_cpu_ns` as noise.

## Size

summary.json must stay within 4500 bytes for every fixture run in `scripts/test.d/cli.sh` (rfx hot, bfx hot,
sleepy, faults, threads); cli.sh asserts it. Measured (pretty-printed before the drill-down change, then
compact): rfx 11245 -> 4059, bfx 9520 -> 3425, sleepy 4709 -> 3346, faults 9470 -> 3704, threads 4470 -> 1950 (the last
cli.sh run; the largest of 12 sampled runs was 4089, rfx hot).
What moved out: the metric map (metrics.json), `file_line`/`lang` and `avg_*` on the rows, `detail` and
`metric` on findings, and every row past the top 5 (functions and syscalls), 3 (physical and off-CPU) or 5
(findings, with `findings_total` for the rest; the `data.collector_missing` notes are left out of the list, since
`run.inactive` names those collectors, and `findings.json` keeps every finding). The compact encoding carries no indentation.

## Lines (`lines.blood`)

`function_lines(function, rows, kind_total, n) -> LinesOut`: one function's self samples by source line (`self`, and for the
code inlined into it, `call_site` at the call line and `inlined_own` at the callee's own line) and by instruction address
(`pcs`). Input: one `LeafRow` per leaf group (the leaf's function, file:line and address; the physical frame's function,
file:line; the count). `LineTable` and `PcTable` are the accumulators. Facts only: every percentage's base is named in
`bases`. The trie walk that makes the rows is in pkg/cli (`lines_cmd.blood`). Tests: `lines_tests.blood`.

## Limits

- Percent figures are by sample count. Off-CPU ranking is by weight.
- `file:line` is the hottest frame of a function for that kind; a function with several source
  locations shows only one.
- `syscall.small_io` names the leaf of the hottest syscall-kind stack, or the hottest on-CPU
  function. It does not know which stack issued which syscall.
- Error findings carry counts only: the errno is not in the report (use `strace -e trace=NAME`).
- A missing collector means its metrics are absent, not zero; `diff` skips metrics one side lacks.
- Summary `next` hints name bloodhound's own commands (`top`, `report`); the summary's `dir` is the run directory.

## Top-down block (topdown.blood)

`topdown_of(report)` (also `topdown_from(counters, collectors)`) gives the `topdown` block of summary.json: mode `level1`
(the four fractions of the slots, slots = 6 x td_cycles, their sum, the five counts and their mux ratios), `fallback`
(cycles, instructions, IPC, with the reason) or `absent`. `Summary.topdown` is an `Option`: a summary written before the
block has none, and still loads as a baseline. Formulas and provenance: docs/topdown.md.

## Cost

- `summarize` takes the report by borrow and computes the hottest sample of each kind and leaf in one pass (`hottest_table`,
  with `HotPick`); each finding's stack is a lookup, not a scan of the samples.
- `frame_sites` tests each frame's user-code file once and indexes frames by id, so the stack walk is linear in the stacks.
