---
name: bloodhound
description: Use when asked why a compiled program (Rust or Blood) is slow, which functions or syscalls dominate a run, whether a code change made it faster or slower, or to profile a test suite such as cargo test or blood test. Observes the program from outside (perf tier unprivileged, eBPF tier when privileged), writes a run directory of Arrow tables and a JSON summary, and gives noise-aware verdicts from interleaved paired sessions. Includes the measure-and-keep optimization loop and its anti-overfitting contract.
---

# bloodhound

bloodhound observes a compiled program from outside: no ptrace, nothing injected, and the target does no extra work.
Each run writes a directory of Arrow tables, a manifest and a compact JSON summary. `bench --abba` runs two commands
in one interleaved **session** and judges them against an A/A noise floor measured in the same session. A change is
kept or reverted on that evidence, never on a point estimate.

## Conventions in this file

- `bloodhound` is `out/bin/bloodhound` (`just build`). Put `out/bin` on PATH, or call it by that path.
- A block tagged `sh` runs as written on the host (perf tier). `sh vm` runs inside the KVM test VM as root, through
  `scripts/vm-run -- bash -c '...'`. `sh kvm` runs on the host and calls `scripts/vm-run` itself.
- `python` and `python vm` blocks are recipes: save one as a `.py` file and run `uv run --quiet recipe.py RUN FUNC`, where
  RUN is a run directory (`runs/<id>`).
- `text`, `json` and `console` blocks show output, templates or placeholders (`RUN`, `STACK_ID`). They are not run.
- `scripts/test.d/skill.sh` runs every runnable block against the fixtures and checks each `# expect:` line.

## 1. When to use it

Use it when the question is about wall time or the kernel's share of it: why a program is slow, which functions or
syscalls dominate, whether a change helped (with its measured facts), or what a test suite spends its time on. Do not use it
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
  manifest.json            table row counts, per-batch time ranges, meta (tier, settings, binaries, inputs, env, host)
  tables/*.arrow           facts and dimensions (docs/tables.md)
  sketches/                latency sketches: phase.setup, phase.target; with eBPF also syscall.* and function.*
runs/last                  the id of the newest run made by `run` (`bench` does not update it)
runs/<set_id>/             a bench set: set.json, runs/<run_id>/ (the measured runs), warmup/
runs/<session_id>/         a session (`bench --abba`): session.json (the plan and the facts), a/ and b/ (the two
                           sides' sets, interleaved), aa/a and aa/b (the A/A noise floor), diff.json, summary.json
```

Query commands take a run directory, or `last`. `--out DIR` moves the root. Keep `runs/` out of commits.

Known gaps, observed here:
- `capture/` (raw logs) is deleted after sealing unless `--keep-raw`. The eBPF tier currently leaves `capture/bpf-*.bin`
  behind (about 10 MB per run), so delete `runs/<id>/capture` after use when you make many runs.
- The eBPF span ring drops events under load (`manifest.json` `bpf.spans` and `bpf.drops`; the perf tier's `lost` does
  not count them). The syscall totals are exact in-kernel counts; `hist` and the span tables count only what was kept.

## 4. The optimization loop

This is advice to the agent that runs the loop. bloodhound reports the facts of each session (section 6): spreads,
ratios, intervals, noise floors, comparability. It does not decide whether a change is kept. The steps below are a method
that keeps luck out of the result; the decision is yours, made from the facts, and written in the log with them.

Each iteration is one change, measured against a baseline of the same workload, with an interleaved session on each of two
workloads: the main one you optimize for and a held-out one (the same code path with other inputs).

### 4.0 Before the first measurement: write the plan

Write this down in the log before anything is measured. The numbers are fixed here; changing one later is a new plan.

```text
main workload:      <command and argv, e.g. ./app --input pins/main.csv>     input sha256: <...>
held-out workload:  <the same code path, other input, e.g. ./app --input pins/heldout.csv>  input sha256: <...>
read first:         target_wall_ns   (or counter.cycles where wall time is too noisy for the host)
runs per side:      N = 10 (at least 6; ABBA rounds)     A/A rounds: N (--aa-rounds N, the noise floor)     warmup: 1
iterations:         at most K = 5
effect of interest: <the smallest time ratio you would act on, chosen before measuring>
correctness check:  <the project's test command, run before any session>
host:               <hostname, tier (perf or eBPF), bloodhound build from doctor>
```

### 4.1 Steps

1. **Pin the workloads.** One main workload and one held-out workload. Put each input in a file, record its hash
   (`sha256sum`), and pass it with `--input PATH` so the run records its hash (`meta.inputs[].hash`). Pin the harness
   and the correctness check too (the pins block below).
2. **Baseline session with the floor.** The base against itself, with an A/A block:
   `bloodhound bench --abba --runs N --aa-rounds N -- BASE ARGS --vs BASE ARGS`. Read `noise_floor.target_wall_ns`: `pct`
   is how far a pair of the same code strays on this host, and `ratio_ci` is its interval. If the floor is wider than the
   effect of interest, fix the host (section 6.6) before trusting any smaller change.
3. **Profile and choose one finding** from the base run (`bloodhound run -- BASE ARGS`, then `report`, `top`,
   `hot-path`, `explain`, `hist`). Write down the other findings too; they are not tried in this iteration.
4. **Make one change**, and commit it on its own so a revert is clean. The candidate is a new build of the same program
   with the same arguments and inputs.
5. **Correctness.** The project's own tests must pass (`blood check && blood test`, `just test`, `cargo test`) before any
   session. A change that fails them is reverted. No build or test runs during a session: they perturb the timing.
6. **Measure, on both workloads.** One session per workload, each interleaved:
   `bloodhound bench --abba --runs N --aa-rounds N --binary BASE --binary CANDIDATE -- BASE MAIN_ARGS --vs CANDIDATE MAIN_ARGS`
   (and the same with the held-out arguments). The first two `--binary` paths are the sides' own builds: they are what
   `same_code` compares. The bench lock holds one session at a time; a second one waits.
7. **Read the facts.** `bloodhound compare MAIN_SESSION HELDOUT_SESSION`. For the metric you chose in 4.0, read in each
   session: `time_ratio` and `ratio_ci` (section 6.2), `n_base` and `n_current`, `noise_floor` for that metric, and
   `ratio_basis` (`paired-rounds` is what a session gives). Read the `comparability` of both sessions too: a difference in
   a setting between the sides changes what the numbers mean.
8. **Decide, and say why.** The decision is yours, from those facts and the effect of interest you wrote in 4.0. A change
   that is faster on the main workload and not slower on the held-out one, with its intervals clear of the noise floor,
   is a reasonable keep. An interval that contains 1, a held-out interval that reaches further against the change than the
   main one favours it, or a noise floor wider than the effect, are reasons to revert. Never re-run a session hoping for a
   better result.
9. **Record** the iteration, kept or reverted, with its facts, then start the next iteration from the kept build (or the
   old base after a revert) at step 2:

   ```text
   | # | finding (code, subject, file:line) | change (commit) | main: time_ratio, ratio_ci, n | held-out: time_ratio, ratio_ci, n | noise floor pct | tests | decision and why |
   ```

Pins block: pin the inputs and the harness before the loop, and check them before every session. A failed check stops the
loop; it is not repaired by editing the pinned file.

```sh
mkdir -p pins && printf 'id,value\n1,alpha\n2,beta\n' > pins/input.txt
sha256sum pins/input.txt > pins/pins.sha256
sha256sum -c pins/pins.sha256
# expect: pins/input.txt: OK
```

## 5. Traps to avoid (advice)

These are the ways a result gets luckier than it is. None of them is enforced by the tool.

- **Do not edit the workload inputs, the harness or the correctness check during the loop.** They are fixed before it
  starts and pinned by hash. The agent may change the program under test and nothing else.
- **One registered session per workload and iteration.** Sessions of the same pair measured again are recorded:
  `prior_sessions_of_pair` counts them. Report the session you planned, not the fastest one.
- **Do not pick the best of many.** Of several findings, runs or sessions, choose by the rule in 4.1 and log the rest.
- **Read the held-out workload as closely as the main one.** A change that wins only on the workload it was tuned on is
  an overfit: its held-out ratio and interval say so.
- **Instructions are not time.** `counter.instructions` is reported beside the time. A change that executes fewer
  instructions but runs slower is slower.
- **An interval that contains 1 is not a difference.** It says this session, at this N, does not establish one. Do not
  read a point estimate past its interval.
- **A noise floor wider than the effect of interest means this host cannot show it.** Quiet the host or plan a larger N
  before the session, not after.
- **One session at a time on a host.** Do not run a build, a test or another workload while a session runs.
- **Record every iteration**, kept or reverted, with its facts. A log of only the kept changes is not evidence.

## 6. Reading the numbers

### 6.1 A session's facts (summary.json)

`bloodhound bench --abba` writes `session.json` (its settings and what it measured) and `summary.json` (the facts). The
fields you read:

| field | what it holds |
|---|---|
| `complete` | false while a session runs or after one was interrupted: read facts only from complete sessions |
| `same_code` | the two sides' binaries have the same build fingerprints (the same code) |
| `same_argv` | the arguments after the program match, with each side's own binary written as `<binary>` |
| `same_inputs` | the pinned input hashes match |
| `identical` | all three: the same code run the same way on the same inputs |
| `metrics` | one object per metric (see 6.2): `base` and `current` spreads, the ratio of medians, the time ratio and its interval |
| `noise_floor` | per metric, from the A/A block: `pct`, `ratio_ci`, `ci_excludes_one`, `rounds`; empty without `--aa-rounds` |
| `comparability` | every setting or fingerprint field whose values differ between the sides, with both values |
| `prior_sessions_of_pair` | how many sessions on this host measured the same two binaries before this one |
| `lock_wait_ms`, `loadavg` | the host when the session ran |

Each metric's facts, in `metrics[name]`:

| field | what it holds |
|---|---|
| `base`, `current` | the spread of each side over its runs: `n`, `median`, `iqr`, `mad`, `min`, `max` |
| `median_ratio` | the median of current over the median of base |
| `time_ratio` | the bootstrap time ratio, current over base: below 1 is faster |
| `ratio_ci` | its 95 % interval, `[lo, hi]` |
| `ratio_basis` | `paired-rounds` (a session's A/B rounds), `unpaired` (two sets), `exact` (a count with no spread), `none` (no interval) |
| `ci_note` | why there is no interval, or what std said about it |
| `mux_min` | the lowest multiplexing ratio of the counter over its runs (1 is full; below about 0.95 the counter is scaled) |
| `delta`, `delta_pct` | current minus base of the medians, and that over the base median, in percent |
| `n_base`, `n_current` | the runs on each side |

### 6.2 Reading a time ratio

- Read `ratio_ci` against 1 and against the noise floor, not against a fixed threshold. Both bounds below 1: current is
  faster by about that interval. An interval that contains 1: this session does not establish a difference at this N.
- The noise floor is how far same-code pairs stray on this host. An effect of about that size or less is within what the
  host shows; an effect well past it, with an interval clear of 1, is one the host can see.
- `ratio_basis` says what the interval rests on. `paired-rounds` pairs A_i with B_i in one interleaved session, so the
  host's drift cancels inside each pair. `unpaired` compares two sets measured at different times: their drift is in it.
  `exact` is a count with the same value on every run, so it has no spread. `none` gives no interval (`ci_note` says why).
- Read the same metric in the held-out session too. The question is whether the change holds on the other input.

### 6.3 Comparing sessions

`bloodhound compare SESSION [SESSION...]` puts the sessions side by side, with no combined column: each session's
`comparability`, `same_code` and `prior_sessions_of_pair`, and for every metric one cell per session in the order given
(`n_base`, `n_current`, `delta_pct`, `median_ratio`, `time_ratio`, `ratio_ci`, `ratio_basis`, `ci_note`, `mux_min`,
`noise_floor_pct`, `noise_floor_ci_excludes_one`). Read the cells together.

### 6.4 Diffing two sets or runs

`bloodhound diff BASE CURRENT` takes two runs or sets (a run is a set of one) and prints the same `metrics` shape, plus
`interleaved` (true only when the two are the two sides of one session, which gives `paired-rounds`), `same_code`,
`comparability`, `warnings` (environment, missing metadata, dropped records), `functions` (each paired function's runs,
medians, ranges and `ranges_overlap`) and `stacks`. A difference in settings is a fact in `comparability`, not a refusal.

### 6.5 Refusals that remain

A refusal is not a result. Fix the cause and measure again.

- A target that exits non-zero: exit 1, `exited N: refused`. A wrong result gets no facts. `--allow-fail` keeps the runs,
  for looking only.
- `--gate` and `--band-pct` are removed: exit 2. A session reports every metric; read the facts instead of naming one.
- `--cpus` is refused: pin the whole bench with `taskset -c LIST`.
- A session or set that cannot be read: exit 1, with the path named.

The refusals, run here (a removed option, and a target that exits non-zero):

```sh
rc=0; bloodhound bench --abba --runs 6 --gate counter.instructions -- out/fixtures/rfx small-writes 200000 --vs out/fixtures/rfx buffered-writes 200000 > /dev/null 2> refused.err || rc=$?
echo "gate refusal: exit $rc"; head -1 refused.err
# expect: gate refusal: exit 2
# expect: is removed
rc=0; bloodhound bench --abba --runs 6 -- sh -c 'exit 3' --vs sh -c 'exit 3' > /dev/null 2> failing.err || rc=$?
echo "failing target: exit $rc"; head -1 failing.err
# expect: failing target: exit 1
# expect: exited 3: refused
```

### 6.6 Identical code, and the host

Identical code is measured like any other pair. With the same binary on both sides (`--binary` on it), the session says
`"same_code": true` and `"identical": true`, its time ratio sits near 1, and its noise floor is the host's own spread.
This is the baseline of step 2. A rebuild with other bytes is not the same code: it is measured as a change.

```sh
# Identical code: the same binary on both sides. The A/A block gives the noise floor; the facts say same_code and identical.
OUT=$(bloodhound bench --abba --runs 6 --aa-rounds 6 --label baseline --binary out/fixtures/rfx -- out/fixtures/rfx small-writes 200000 --vs out/fixtures/rfx small-writes 200000)
echo "$OUT" | jq -c '{same_code, identical, floor: .noise_floor.target_wall_ns.pct}'
# expect: "same_code":true
# expect: "identical":true
```

The host shows up in the facts, not in a verdict: `comparability` lists each environment field that differs between
the sides (for example `env.governor`, performance on one side and powersave on the other), and `loadavg` in
`session.json` shows the load when the session ran. A difference in the environment between the two sides is a reason to
measure them again in one session, and a fact to write in the log.

## 7. Drill-down recipes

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

Time windows: `top`, `hot-path` and `hist` take `--from-ms` and `--to-ms` (milliseconds from the run's origin, the start of
the `target` phase; `manifest.json` `origin_ns`).

## 8. Reading the output: findings

`summary.json` has the first five findings. `findings.json` beside it has all of them. Each finding has:
- `code`: a stable name, grouped by family (`cpu.*`, `offcpu.*`, `mem.*`, `sched.*`, `threads.*`, `syscall.*`, `data.*`, `measure.*`);
- `subject` (a function, a syscall, a thread), `title` (for CPU findings, the user-code `file:line`), and
  `value` against `threshold` in the metric's unit;
- `next`: the command to run for drill-down, with `function_id` or `nr` for the row.

A finding is a lead, not a verdict. Confirm it with a session (section 4). The meaning of each code and what to change
are in `docs/findings.md`. Real example from the eBPF run of the worked example below:

```json
{"code":"syscall.small_io","subject":"write","title":"small write calls from __write","value":1.0,"threshold":512.0,"next":"bloodhound hist RUN write --kind syscall"}
```

`value` 1.0 is the average bytes per `write` call, and the threshold is 512: each call moves one byte, so the cost is the
kernel crossing, not the copy.

## 9. Programs that spawn children

`run` and `bench` follow the target's forks and execs, so `sh -c 'a && b'` or `cargo test` is observed whole. The
threads table names each process (`threads.pid`, `comm`). Practical rules:
- Profile the tree, then narrow it with `top --from-ms MS --to-ms MS` (a window of the run) or with a single child.
- `top` ranks functions across all processes; there is no per-process rollup yet.
- Under `nix develop`, `ADDR_NO_RANDOMIZE` is set. Every PIE image then maps at the same address, and symbols of a child
  can be named from another process's image (docs/self-observation.md, item 3). Observe children with ASLR on: run
  outside the devshell, or wrap the command with `python3 -I scripts/test.d/selfobs/aslr.py` in this repository.

## 10. Worked example: small writes against buffered writes, one session

The fixture `rfx` has two scenarios with the same number of bytes. `small-writes N` makes N one-byte `write(2)` calls to
`/dev/null`. `buffered-writes N` pushes N bytes through an 8 KiB `BufWriter`.

This example compares the two scenarios of one binary, as a stand-in for base and candidate: the argv differs, so the
sides are not identical code and their timing is measured. A real iteration has two builds: `--vs CANDIDATE` with the same
argv, and `--binary` on each build so that the session records their fingerprints.

The plan, written before the first session (the same shape as 4.0):

```text
main:       rfx small-writes 200000     vs   rfx buffered-writes 200000
held-out:   rfx small-writes 100000     vs   rfx buffered-writes 100000
read first: target_wall_ns (wall time); syscalls.calls (exact counts, from the eBPF tier)
runs:       8 ABBA rounds, 8 A/A rounds, warmup 1; eBPF tier (the VM)
```

The two sessions, and their facts side by side. This block runs in the VM so that the syscall counts are exact:

```sh vm
M=$(bloodhound bench --abba --runs 8 --aa-rounds 8 --label main --binary out/fixtures/rfx -- out/fixtures/rfx small-writes 200000 --vs out/fixtures/rfx buffered-writes 200000 | jq -r .session)
H=$(bloodhound bench --abba --runs 8 --aa-rounds 8 --label heldout --binary out/fixtures/rfx -- out/fixtures/rfx small-writes 100000 --vs out/fixtures/rfx buffered-writes 100000 | jq -r .session)
bloodhound compare "$M" "$H" | jq -c '.metrics["target_wall_ns"][] | {session_id, time_ratio, ratio_ci, ratio_basis, n_base, n_current, noise_floor_pct}'
bloodhound compare "$M" "$H" | jq -c '.metrics["syscalls.calls"][] | {session_id, median_ratio, ratio_basis, n_base, n_current}'
# expect: "ratio_basis":"paired-rounds"
# expect: "ratio_basis":"exact"
```

The same two commands as separate benches. A diff of two sets is not one interleaved session, so its intervals are unpaired:

```sh vm
A=$(bloodhound bench --runs 8 --label small -- out/fixtures/rfx small-writes 200000 | jq -r .set)
B=$(bloodhound bench --runs 8 --label buffered -- out/fixtures/rfx buffered-writes 200000 | jq -r .set)
bloodhound diff "$A" "$B" > separate.json
jq -c '{interleaved, same_code, time: (.metrics["target_wall_ns"] | {time_ratio, ratio_basis, n_base, n_current})}' separate.json
# expect: "interleaved":false
# expect: "ratio_basis":"unpaired"
```

What the facts say, and what they do not:

- The interval of the time ratio is the one a decision reads. Its basis is `paired-rounds` in a session, because each
  round pairs A_i with B_i and the host's drift cancels inside the pair; across two separate sets it is `unpaired`, with
  the drift in it. Measure both sides in one session when you want the pairing.
- A count with the same value on every run is `exact` (`ratio_basis`), so its ratio is exact too. If a side's count
  varies between its runs, the count gets an interval like a time does.
- The session's `summary.json` and the diff of its `a/` and `b/` (`bloodhound diff a/ b/`) carry the same paired facts.

The facts of the main session and the held-out session, from the run of this skill's test (trimmed; values vary between
runs; this is an illustration, not a claim about a change):

```text
{"session_id":"main-...","time_ratio":0.08,"ratio_ci":[0.068,0.099],"ratio_basis":"paired-rounds","n_base":8,"n_current":8,"noise_floor_pct":7.4}
{"session_id":"heldout-...","time_ratio":0.157,"ratio_ci":[0.143,0.187],"ratio_basis":"paired-rounds","n_base":8,"n_current":8,"noise_floor_pct":10.4}
{"session_id":"main-...","median_ratio":0.0006,"ratio_basis":"exact","n_base":8,"n_current":8}
```

Here the sessions are the stand-in, so the example ends at the facts: the scenario is not a claim about a code change.
Decide from the facts of the sessions you measured for your own change.

Read `counter.cycles` the same way on the perf tier: it appears in `metrics` with its own `time_ratio`, and its
`mux_min` says whether the counter ran for its whole time (1) or was scaled. Use it beside `target_wall_ns` when wall
time is too noisy for the host, and say in the log which one you read first.
## 11. Privileges and limits

- Host without eBPF: `syscall.*` findings, `top --kind syscall` and `hist --kind syscall` are absent (the run says why).
- Counters need a target that runs long enough to be sampled (about 0.1 s and up); shorter runs give `InvalidSamples`.
- Off-CPU stacks on the perf tier are approximate; the eBPF tier gives true ones.
- The summary's findings list is capped at five; read `findings.json` for the rest.
- The interval is a 95 % bootstrap interval from the paired rounds, not a p-value. Read the interval; a point estimate alone says little.
- Sessions on this host are one at a time (the bench lock, `/tmp/bloodhound-UID/bench.lock`). Each pair measured on the host is recorded in `pairs.txt` in the lock directory.

## 8. Evidence ids and the MCP adapter

- Every hot row (`top`, `summary.json` hot_functions) has an `evidence_id`: `on_cpu:N`, `off_cpu:N` or `syscall:N`. Every
  finding has `finding:CODE:SUBJECT`. `bloodhound explain RUN ID` prints the evidence behind it: hashes, the time range and
  per-thread split of its own samples, the commands that reproduce each number, and the lines and disasm views of its leaf.
  Read `reproduce` before quoting a number, and read `ci`: a single run has no interval.
- `top` under `--pid`/`--exe` carries `run_pct` and `filter_pct` on every row; `pct_base` names the base of `value`.
- An agent with MCP support calls the same commands as tools: `bloodhound mcp` (README.md, "MCP") offers `bloodhound_top`,
  `bloodhound_explain` and the rest. Their results are the commands' JSON. Run and bench are not tools: run them in the shell.
