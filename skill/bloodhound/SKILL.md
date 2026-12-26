---
name: bloodhound
description: Use when asked why a compiled program (Rust or Blood) is slow, which functions or syscalls dominate a run, whether a code change made it faster or slower, or to profile a test suite such as cargo test or blood test. Observes the program from outside (perf tier unprivileged, eBPF tier when privileged), writes a run directory of Arrow tables and a JSON summary, and gives noise-aware verdicts when two runs are compared. Includes the measure-and-keep optimization loop.
---

# bloodhound

bloodhound observes a compiled program from outside: no ptrace, nothing injected, and the target does no extra work.
Each run writes a directory of Arrow tables, a manifest and a compact JSON summary. `bench` repeats a run, and `diff`
compares two sets with verdicts that carry confidence intervals, so a change is kept or reverted on evidence.

## Conventions in this file

- `bloodhound` is `out/bin/bloodhound` (`just build`). Put `out/bin` on PATH, or call it by that path.
- A block tagged `sh` runs as written on the host (perf tier). `sh vm` runs inside the KVM test VM as root, through
  `scripts/vm-run -- bash -c '...'`. `sh kvm` runs on the host and calls `scripts/vm-run` itself.
- `python` and `python vm` blocks are recipes: save one as a `.py` file and run `uv run --quiet recipe.py RUN FUNC`, where
  RUN is a run directory (`runs/<id>`).
- `text`, `json` and `console` blocks show output or placeholders (`RUN`, `STACK_ID`). They are not run.
- `scripts/test.d/skill.sh` runs every runnable block against the fixtures and checks each `# expect:` line.

## 1. When to use it

Use it when the question is about wall time or the kernel's share of it: why a program is slow, which functions or
syscalls dominate, whether a change helped (with a verdict), or what a test suite spends its time on. Do not use it
to check correctness; run the project's tests for that.

## 2. Tiers and privileges

```sh
bloodhound doctor | jq -c '{perf_detail, ebpf_active, ebpf_detail}'
```
```json
{"perf_detail":"ok","ebpf_active":false,"ebpf_detail":"bpf: EPERM (needs CAP_BPF and CAP_PERFMON)"}
```

| tier | needs | gives |
|---|---|---|
| perf (default) | `perf_event_paranoid` <= 2 | on-CPU stack samples, hardware counters (`counter.instructions`, cycles, cache and branch misses, faults, task clock), context switches, off-CPU durations (stacks approximate: the thread's last on-CPU stack) |
| eBPF | CAP_BPF and CAP_PERFMON, or root | syscall spans and exact per-syscall totals (`top --kind syscall`, `hist --kind syscall`, the `syscall.*` findings), true off-CPU stacks, uprobes (`--probe`) |

A missing collector is not an error: the run still happens, and `summary.json` `run.inactive` names it with its reason.
`manifest.json` `meta.tier` says which tier ran. This host is unprivileged, so its eBPF tier is inactive (`EPERM`).
To get eBPF here, run inside the test VM (docs/vm.md):

```sh vm
bloodhound doctor | jq -c '{kernel, ebpf_active}'
```
```json
{"kernel":"6.18.68","ebpf_active":true}
```

## 3. Run layout

```text
runs/<run_id>/             run_id = <label>-<UTC>-<4 hex>; `run --out DIR` replaces runs/
  summary.json             headline, hot_functions, by_physical, off_cpu, top_syscalls, findings (first 5), next
  findings.json            every finding, with the same ids and `next`
  metrics.json             the flat metric table (names: pkg/analyze/README.md)
  manifest.json            table row counts, per-batch time ranges, meta (tier, settings, target build-id, host)
  tables/*.arrow           facts and dimensions (docs/tables.md)
  sketches/                latency sketches: phase.setup, phase.target; with eBPF also syscall.* and function.*
runs/last                  the id of the newest run made by `run` (`bench` does not update it)
runs/<set_id>/             a bench set: set.json, runs/<run_id>/ (the measured runs), warmup/
```

Query commands take a run directory, or `last`. `--out DIR` moves the root. Keep `runs/` out of commits.

Known gaps, observed here:
- `capture/` (raw logs) is deleted after sealing unless `--keep-raw`. The eBPF tier currently leaves `capture/bpf-*.bin`
  behind (about 10 MB per run), so delete `runs/<id>/capture` after use when you make many runs.
- The eBPF span ring drops events under load. The worked example's run kept 92850 spans and dropped 107240 (`manifest.json`
  `bpf.spans` and `bpf.drops`; the perf tier's `lost` does not count them). `top --kind syscall` counts come from the exact
  in-kernel totals (200000 writes, exact). `hist` and the span tables count only what was kept.

## 4. The optimization loop

Each iteration is one change, measured against a baseline of the same workload. Follow the steps in order.

1. **Pin one reproducible workload.** One command with fixed inputs: a program and its input (`./app --input fixed.csv`),
   a test command (`cargo test -q parser`), or the project's e2e suite. Write it down in the log (step 9) with its inputs,
   the build (commit and flags), the host and the tier. The same workload and sizes in every iteration. This
   skill's worked example pins `out/fixtures/rfx small-writes 200000`.
2. **Pick the metric before measuring.** Judge by the lowest-variance metric the change can move, in this order:
   `counter.instructions` (needs a target long enough for counters, about 0.1 s or more, or the VM), `syscalls.calls`
   (an exact count, eBPF tier), `minflt`/`majflt` (exact fault counts), `counter.task_clock_ns`, `user_ns`, `wall_ns`.
   Wall time has the most run-to-run noise (2 to 3 points on the reference host), so it comes last. `diff` picks the
   first of these with a usable verdict; `--metric NAME` names another. Write the chosen metric in the log.
3. **Baseline:** `bloodhound bench --runs 10 -- CMD ARGS` (one warmup run, not counted). It prints `{set, set_id, ...}`:
   keep the `set` path. Six runs per side is the minimum for a verdict. Ten is the default and what this skill uses.
4. **Find the target.** `bloodhound report last`, then `hot-path`, `top --by self`, `explain` on a row's stack, and
   `hist` for a syscall or a phase. Each finding names a `subject`, the file and line in its title, and the command to
   run next. Pick the finding that accounts for the most of the chosen metric.
5. **Make one change.** Only one, and commit it on its own (or keep a note of it), so a revert is clean.
6. **Correctness gate.** The project's own tests must pass (`blood check && blood test`, `just test`, `cargo test`).
   A change that fails them does not count, whatever the numbers say: revert it.
7. **Measure.** `bloodhound bench --runs 10 -- CMD ARGS` on the same workload. To compare two builds, prefer
   `bloodhound bench --abba --runs 10 -- A ARGS --vs B ARGS`: it alternates A B, B A, ..., so drift cancels. Keep the
   tier and the settings the same on both sides, or `diff` refuses (below).
8. **Compare:** `bloodhound diff BASE CANDIDATE [--metric NAME]`. Read `verdict` (the primary metric) and `deltas`
   (every metric, worst first):
   - **keep** only if the chosen metric is `better`, and no metric that matters is `worse` (check `syscalls.calls`,
     faults and `wall_ns` in `deltas`);
   - **revert** on `same` or `worse`;
   - **`inconclusive` means revert**, or measure again with a larger N (`--runs 20`). Never keep an inconclusive result;
   - a refusal (exit 2) is not a verdict: fix the settings (below).
9. **Record** the iteration in the log, then repeat from step 3 with the new baseline (the kept candidate's set, or the
   old base if reverted):

   ```text
   | # | finding (code, subject, file:line) | change | metric | base -> candidate (ratio, 95% CI) | verdict | kept? |
   ```

Before the first baseline, measure the noise band of the workload: two sets of the same command. The verdict should be
`same` or `inconclusive`, never `better` or `worse`:

```sh
A=$(bloodhound bench --runs 6 --label noise-a -- out/fixtures/rfx hot 300 | jq -r .set)
B=$(bloodhound bench --runs 6 --label noise-b -- out/fixtures/rfx hot 300 | jq -r .set)
bloodhound diff "$A" "$B" | jq -c '.verdict | {metric, verdict, reason}'
```

The ABBA form alternates two commands (A B, B A, ...) and prints the diff of their two sets. Here both sides are the same command, so the verdict shows the noise band; with two builds, the sides would be the two binaries:

```sh
bloodhound bench --abba --runs 6 --label ab -- out/fixtures/rfx hot 300 --vs out/fixtures/rfx hot 300 | tail -n 1 | jq -c '.verdict | {metric, verdict}'
```

### When `diff` refuses

`diff` exits 2 and prints the fields that differ. The check below makes two sets that differ in `hz`:

```sh
A=$(bloodhound bench --runs 3 --label hz-a -- out/fixtures/rfx hot 100 | jq -r .set)
B=$(bloodhound bench --runs 3 --hz 499 --label hz-b -- out/fixtures/rfx hot 100 | jq -r .set)
rc=0; bloodhound diff "$A" "$B" > refused.json || rc=$?
echo "exit $rc"
jq -c '{fields}' refused.json
# expect: exit 2
# expect: "field":"hz"
```

Its refusal, trimmed:

```json
{"error":"not comparable: observation settings differ (these change the metrics); --force diffs them with a warning","fields":[{"field":"hz","base":"999","current":"499"}],"hint":"tier, unwind, hz, counter period, off-CPU, fault stacks, events, syscall stacks and probes must match to compare"}
```

The hard fields are tier, unwind, hz, counter period, off-CPU, fault stacks, events, syscall stacks and probes. Rebuild
both sets with the same settings. `--force` is for looking, not for a keep decision. Other differences are warnings
only (host, kernel, argv, the target's build-id and path, bloodhound's build). The target's build-id changes after every
edit, which is expected, so a warning about it is normal.

### Cross-build function matching

Functions are paired by `functions.key` (`<module base name>!<stable name>`, for example `rfx!rfx::hot_spin`), never by
numeric id or build-id. The stable name drops the Rust legacy hash and clone suffixes, so a rebuild with new hashes still
pairs. `diff` lists each function in `functions.functions[]` with `verdict` (`same`, `up`, `down`, `added`, `removed`) and
its `basis`. A function that was renamed or moved is `added` and `removed`, never paired. Two functions with one key
(a function and its `.cold` part, say) are a collision and are not paired. A run sealed before the key existed has none,
and `diff` says so: run it again.

### Programs that spawn children

`run` and `bench` follow the target's forks and execs, so `sh -c 'a && b'` or `cargo test` is observed whole. The
threads table names each process (`threads.pid`, `comm`). Practical rules:
- Profile the tree, then narrow it with `top --from-ms MS --to-ms MS` (a window of the run) or with a single child.
- `top` ranks functions across all processes; there is no per-process rollup yet.
- Under `nix develop`, `ADDR_NO_RANDOMIZE` is set. Every PIE image then maps at the same address, and symbols of a child
  can be named from another process's image (docs/self-observation.md, item 3). Observe children with ASLR on: run
  outside the devshell, or wrap the command with `python3 -I scripts/test.d/selfobs/aslr.py` in this repository.

## 5. Drill-down recipes

The commands below use `last` (the newest run made by `run`). In this repository's tests they run on the fixtures.

```sh
bloodhound run --quiet --label hot -- out/fixtures/rfx hot 300
bloodhound report last | jq -c '.headline | {wall_ms, cpu_util, samples_on_cpu, ctx_switches_involuntary}'
bloodhound top last --kind function --by self -n 3 | jq -c '.rows[] | {name, value, user_location}'
bloodhound top last --kind function --by total -n 3 | jq -c '.rows[] | {name, value}'
bloodhound hot-path last --min-pct 70 -n 3 | jq -c '{stop: .path[-1].function, fanout: [.fanout[]? | .function]}'
SID=$(bloodhound top last --kind function --by self -n 1 | jq -r '.rows[0].stack_id')
bloodhound explain last "$SID" | jq -c '{leaf: .frames[-1].function, self_pct, total_pct, user_file, user_line}'
bloodhound hist last target --kind phase | jq -c '{name, count, p50_ns, max_ns}'
# expect: rfx::hot_spin
```

Output (trimmed, from the run of this skill's test; values vary between runs):

```text
{"wall_ms":2577.872,"cpu_util":0.99,"samples_on_cpu":2569,"ctx_switches_involuntary":30}
{"name":"rfx::hot_spin","value":70.02724795640327,"user_location":"./src/main.rs:129"}
{"name":"rfx::warm_spin","value":19.96885947839626,"user_location":"./src/main.rs:121"}
{"name":"rfx::cold_spin","value":10.003892565200466,"user_location":"./src/main.rs:131"}
{"name":"rfx::hot","value":100.0}
{"name":"rfx::main","value":100.0}
{"name":"std::sys::backtrace::__rust_begin_short_backtrace::<fn(), ()>","value":100.0}
{"stop":"rfx::hot_spin","fanout":[]}
{"leaf":"rfx::hot_spin","self_pct":46.71078240560529,"total_pct":46.71078240560529,"user_file":"./src/main.rs","user_line":129}
{"name":"target","count":1,"p50_ns":2574050860.0,"max_ns":2574050860.0}
```


- `report` gives the headline and findings. `hot-path` follows the heaviest function while it keeps 70 % of its parent,
  then lists its `fanout`. `top --by total` is the time with a function on the stack; a high total with a low self means
  the time is in its callees. `explain` takes a `stack_id` from `top` and gives its frames, root first.
- `hist` reads the run's latency sketch: a phase (`setup`, `target`), a syscall (eBPF), or a function (uprobe).

Two more recipes read the tables themselves. `docs/tables.md` has the same two, with the table schemas. Save each one, then run
it on a run directory:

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

Output on the `rfx hot` run:

```text
rfx::hot_spin: self 70.0 %, total 70.0 %
```

```python
# /// script
# dependencies = ["polars"]
# ///
# The leaf ranking in polars: join the on-CPU samples to their leaf frame's function, then count by name.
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

Output:

```text
shape: (3, 3)
┌────────────────┬──────┬──────────┐
│ name           ┆ len  ┆ self_pct │
│ ---            ┆ ---  ┆ ---      │
│ cat            ┆ u32  ┆ f64      │
╞════════════════╪══════╪══════════╡
│ rfx::hot_spin  ┆ 1799 ┆ 70.0     │
│ rfx::warm_spin ┆ 517  ┆ 20.1     │
│ rfx::cold_spin ┆ 253  ┆ 9.8      │
└────────────────┴──────┴──────────┘
```

An eBPF run has the exact syscall totals, which polars reads without the spans:

```python vm
# /// script
# dependencies = ["polars"]
# ///
# Per-syscall totals from the eBPF tier: exact call and error counts from the in-kernel totals, and the time they took.
import sys
import polars as pl

run = sys.argv[1]
totals = pl.read_ipc(f"{run}/tables/syscall_totals.arrow")
top = totals.filter(pl.col("calls") > 0).sort("calls", descending=True).head(5)
print(top.select("name", "calls", "errors", "total_ns", "max_ns"))
```

Output:

```text
shape: (5, 5)
┌────────────┬────────┬────────┬──────────┬─────────┐
│ name       ┆ calls  ┆ errors ┆ total_ns ┆ max_ns  │
│ ---        ┆ ---    ┆ ---    ┆ ---      ┆ ---     │
│ cat        ┆ u64    ┆ u64    ┆ u64      ┆ u64     │
╞════════════╪════════╪════════╪══════════╪═════════╡
│ write      ┆ 200000 ┆ 0      ┆ 45519102 ┆ 159300  │
│ openat     ┆ 20     ┆ 16     ┆ 2935697  ┆ 1070709 │
│ newfstatat ┆ 15     ┆ 14     ┆ 1582213  ┆ 583761  │
│ mmap       ┆ 12     ┆ 0      ┆ 128501   ┆ 80512   │
│ read       ┆ 6      ┆ 0      ┆ 26371    ┆ 9808    │
└────────────┴────────┴────────┴──────────┴─────────┘
```

Time windows: `top`, `hot-path` and `hist` take `--from-ms` and `--to-ms` (milliseconds from the run's origin, the start of
the `target` phase; `manifest.json` `origin_ns`).

## 6. Reading the output: findings

`summary.json` has the first five findings. `findings.json` beside it has all of them. Each finding has:
- `code`: a stable name, grouped by family (`cpu.*`, `offcpu.*`, `mem.*`, `sched.*`, `threads.*`, `syscall.*`, `data.*`);
- `subject` (a function, a syscall, a thread), `title` (for CPU findings, the user-code `file:line`), and
  `value` against `threshold` in the metric's unit;
- `next`: the command to run for drill-down, with `function_id` or `nr` for the row.

A finding is a lead, not a verdict. Confirm it with `bench` and `diff`. The meaning of each code and what to change are
in `docs/findings.md`. Real example from the eBPF run of the worked example below:

```json
{"code":"syscall.small_io","subject":"write","title":"small write calls from __write","value":1.0,"threshold":512.0,"next":"bloodhound hist RUN write --kind syscall"}
```

`value` 1.0 is the average bytes per `write` call, and the threshold is 512: each call moves one byte, so the cost is the
kernel crossing, not the copy.

## 7. Worked example: small writes to buffered writes

The fixture `rfx` has two scenarios with the same number of bytes. `small-writes N` makes N one-byte `write(2)` calls to
`/dev/null`. `buffered-writes N` pushes N bytes through an 8 KiB `BufWriter`. The loop below is one full iteration:

1. **Workload:** `out/fixtures/rfx small-writes 200000` (200000 bytes, one `write` each).
2. **Metric:** `counter.instructions`, the default primary. `syscalls.calls` is the guard, an exact count.
3. **Baseline, eBPF tier (8 measured runs):** the set `A`.
4. **Finding:** `syscall.small_io` (above). The call histogram and top syscalls confirm it.
5. **Change:** the same 200000 bytes through a `BufWriter`, which is what `buffered-writes` does.
6. **Correctness gate:** the fixture has no test of its own; a real program runs its tests here.
7. **Measure:** the set `B`, 8 measured runs.
8. **Compare:** `diff A B`.
9. **Record:** kept (`better` on `counter.instructions`, no `worse` on the guard).

```sh vm
# Baseline: 8 measured runs of small-writes under the eBPF tier (one warmup run).
A=$(bloodhound bench --runs 8 --label small -- out/fixtures/rfx small-writes 200000 | jq -r .set)
# The finding: one observed run, its syscall findings, the top syscalls and the write histogram.
bloodhound run --quiet --label small-ebpf -- out/fixtures/rfx small-writes 200000
jq -c '.[] | select(.code == "syscall.small_io") | {code, subject, title, value, threshold}' "runs/$(cat runs/last)/findings.json"
bloodhound top last --kind syscall --by count -n 2 | jq -c '.rows[] | {name, value}'
bloodhound hist last write --kind syscall | jq -c '{count, p50_ns, p99_ns}'
# The change: the same bytes through a BufWriter (the fixture's buffered-writes scenario). Measure it the same way.
B=$(bloodhound bench --runs 8 --label buf -- out/fixtures/rfx buffered-writes 200000 | jq -r .set)
# Compare: the primary metric, then the syscall count as the guard.
bloodhound diff "$A" "$B" | jq -c '.verdict | {metric, verdict, ratio, ci_lo, ci_hi, n_base, n_current}'
bloodhound diff "$A" "$B" --metric syscalls.calls | jq -c '.verdict | {metric, verdict, base, current}'
# expect: syscall.small_io
# expect: "verdict":"better"
```

Output (trimmed, from the run of this skill's test; values vary between runs):

```text
{"code":"syscall.small_io","subject":"write","title":"small write calls from __write","value":1.0,"threshold":512.0}
{"name":"write","value":200000.0}
{"name":"openat","value":20.0}
{"count":88293,"p50_ns":180.0,"p99_ns":241.0}
{"metric":"counter.instructions","verdict":"better","ratio":0.034,"ci_lo":0.007,"ci_hi":0.227,"n_base":8,"n_current":8}
{"metric":"syscalls.calls","verdict":"better","base":200090.0,"current":115.0}
```

The decision: keep. The primary metric is `better`: the candidate needs about 3 % of the baseline's instructions, and the 95 % interval (0.007 to 0.227) lies wholly below 1. The guard agrees: the syscall count falls from 200090 to 115. The histogram counts the 88293 spans the ring kept; `top` gives the exact 200000 writes, and the rest were dropped (section 3).

Had the interval crossed 1 (`inconclusive`), the decision would be revert, and the next step would be `--runs 20`.

Host note: on the perf tier, a target of about 70 ms is too short for the counters, so `counter.instructions` has no
usable verdict there (the primary falls to `majflt`). Use a longer target on the host, or run the eBPF example in the VM.

## 8. Privileges and limits

- Host without eBPF: `syscall.*` findings, `top --kind syscall` and `hist --kind syscall` are absent (the run says why).
- Counters need a target that runs long enough to be sampled (about 0.1 s and up); shorter runs give `InvalidSamples`.
- Off-CPU stacks on the perf tier are approximate; the eBPF tier gives true ones.
- The summary's findings list is capped at five; read `findings.json` for the rest.
- Run `bloodhound diff` only on sets or runs with the same settings; the verdict is a 95 % interval, not a p-value.