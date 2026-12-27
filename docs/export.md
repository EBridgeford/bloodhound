# Exporting a run for viewers (`bloodhound export`)

`bloodhound export RUN --format pprof|speedscope|chrome [--kind on_cpu|off_cpu|all] [--pid N] -o FILE` writes a sealed
run (docs/tables.md) as a file that existing viewers read. The run is only read: Arrow stays the source, and each
format is computed from the tables when the command runs. stdout carries a one-line JSON summary: the format, the
file and its bytes, the format's own counts, and the totals of the kinds it covers (`on_cpu_samples`, `on_cpu_ns`,
`off_cpu_ns`). The code is `pkg/cli/export.blood` (the command, the filter and the aggregates), `export_pprof.blood`
(the protobuf encoder) and `export_json.blood` (speedscope and Chrome). The gate is `scripts/test.d/export.sh`.

## Kinds and the filter

- `--kind all` (the default): on-CPU samples and off-CPU intervals.
- `--kind on_cpu`: on-CPU samples only. `--kind off_cpu`: off-CPU intervals only.
- `--pid N`: only the samples of the process images of pid N (the `processes` table; a pid the run did not have gives
  empty output, which is valid).

On-CPU is counted as `top` counts it: one per sample (the samples count) and the sample's weight in ns (the cpu time,
the sampling period). Off-CPU is the sample's weight in ns, blocked and preempted together (the `off_cpu_*` events).
Both totals are exact integers in the summary.

## pprof (`--format pprof`)

A gzipped `profile.proto` (the gzip wrapper around `std.compress.deflate`, checked by `gzip -t`). Readable by
`go tool pprof`, Parca, Pyroscope and the other pprof consumers.

- Sample types: `samples/count` and `cpu/nanoseconds` for on-CPU, `off_cpu/nanoseconds` for off-CPU; `--kind` picks
  which ones are written. The default sample index is `cpu` (ns) when on-CPU is written.
- One Sample per stack node with a value: its `location_id` list is the stack, leaf first.
- One Location per address: the frame and the inline callers at that address, innermost first (`Line` order), so the
  inlined frames of one address are one location with several lines, as pprof expects.
- One Function per bloodhound `function_id`: its demangled name, its declaration file and line. The file is the
  declaration's, not the line's (the line table is in the Location).
- One Mapping per module (the frames' `module`): the address range seen in the frames table, and the build-id from the
  manifest's `meta.binaries` (matched by path). A module with no build-id in the manifest (a shared library, a script
  target) has an empty one.
- Times and thread ids are not in pprof: use speedscope or Chrome for per-thread views.

Check it: `nix shell nixpkgs#pprof -c pprof -top -sample_index=samples FILE` gives the on-CPU totals and per-function
shares; `-sample_index=off_cpu` the off-CPU ones. `pprof -raw` gives the per-sample values, which sum exactly to the
summary's totals. The gate does this on the fixtures and on a W3 run, and compares each function with `top`: counts
exactly, off-CPU ns within pprof's displayed digits (pprof prints `0.01ms` for 14.1 µs, so the comparison allows half of
the last digit it shows).

## speedscope (`--format speedscope`)

The file format of https://www.speedscope.app (`$schema` set). One sampled profile per thread and kind: `tid N comm
on-CPU` (weights in ns) and `... off-CPU` (weights in ns). Each frame has `name`, and `file` and `line` when DWARF has
them.

- The samples are the thread's stacks, aggregated: each distinct stack once, with the ns of that stack in the thread.
  The order of the samples in time is not kept (speedscope's flame view and its "left heavy" view do not need it; a
  time-ordered timeline is not produced). Its `endValue` is the sum of the weights.
- Frames are shared across the profiles (one index per trie frame, inline levels separate, as the trie has them).

## Chrome trace (`--format chrome`)

The trace event format (JSON object with `traceEvents`), for Perfetto and `chrome://tracing`.

- Metadata: a `process_name` (the exe of the pid's first image) and a `thread_name` (the comm) per thread.
- `X` events: the phases (tid 0, pid 0: `setup`, `attach`, `target`), the thread spans (one per thread's lifetime), the
  eBPF tier's syscall and function spans with their stack id in `args`.
- `C` events: the counters (`rss_kb` and the perf counters), at each read.
- Off-CPU intervals (`--kind` all or off_cpu): one `X` per off-CPU sample, from its switch-in minus its blocked ns
  (`ts` = the sample's `ts_ns` minus `weight`, `dur` = `weight`), named by the leaf function of its stack, category
  `off_cpu` or `off_cpu_preempted`. They sit on a lane of their own, tid + 1000000000 (named `comm (off-CPU)`), so they
  never nest into a span of the thread. On-CPU samples are not events (one per 4 ms of CPU would be noise).
- Times are microseconds with three decimals, which is the nanosecond exactly (not a float): a 1234 ns offset is
  `1.234`. Times are relative to the run's origin (`origin_ns` in the manifest); a span before it is at 0.

## Numbers

Release build, this host, `uptime` load about 4.7 (other workers running). W3 run `w3-host-r1` (1.5M samples,
55257 on-CPU, 56240 off-CPU intervals):

| format | bytes | time | content |
|---|---|---|---|
| pprof (gzip) | 1.55 MB | 0.76 s | 46773 samples, 55889 locations, 15181 functions, 23 mappings |
| speedscope | 19.6 MB | 0.58 s | 808 profiles, 61005 frames |
| Chrome trace | 8.9 MB | 0.48 s | 60989 events |

The rfx fixture (`rfx hot`) runs in a few ms. The file sizes are the cost of the stacks: speedscope repeats each frame
name in full for each thread, so it is the largest; pprof dedupes by index and is the smallest.

## Not in the export

- Lines per sample and per thread in pprof; the counters in pprof (they are time series, Chrome's `C` events carry them).
- Causality links (wakeups, handoffs): no links table exists yet.
- The eBPF tier's span tree in speedscope (speedscope has no spans; Chrome has them with nesting by time).