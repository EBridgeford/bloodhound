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

Each iteration is one change, judged against a baseline of the same workload, by one registered session per workload.
The rules in section 5 apply throughout; the steps are in order.

### 4.0 Before the first measurement: the pre-registration

Write this down in the log (a file in the repository's log, or the iteration table) before anything is measured. The
numbers are fixed here; changing one later is a new plan, not a retry.

```text
main workload:      <command and argv, e.g. ./app --input pins/main.csv>     input sha256: <...>
held-out workload:  <the same code path, other input, e.g. ./app --input pins/heldout.csv>  input sha256: <...>
gate:               target_wall_ns   (or counter.cycles; not counter.instructions, which is refused as a gate)
runs per side:      N = 10 (at least 6; the session's ABBA rounds)     A/A rounds: N     warmup: 1
iterations:         at most K = 5
comparisons:        per iteration, two sessions (main, held-out), one decision: bloodhound verdict MAIN HELDOUT
correctness check:  <the project's test command>, must pass before any session
host:               <hostname, tier (perf or eBPF), bloodhound build-id from doctor>
```

### 4.1 Steps

1. **Pin the workloads.** One main workload and one held-out workload: the same code path with different inputs. Put
   each input in a file, record its hash (`sha256sum`), and pass it with `--input PATH` so the run records its hash
   (`meta.inputs[].hash`). Pin the harness too (the commands, the correctness check): see the pins block below.
2. **Fix the gate, N and the comparisons up front**, as in 4.0. `target_wall_ns` is the default gate. `counter.cycles` is
   the other one: use it when wall time is too noisy for the host. The gate is fixed for the whole loop.
3. **Baseline session.** The base against itself: `bloodhound bench --abba --runs N -- BASE ARGS --vs BASE ARGS`. It is
   identical code, so the A/B rounds are skipped and only the A/A block runs: `noise_floor.mde_pct` is the band a delta
   must clear on this host. Record it. A session that is `UnstableEnvironment` is void (section 6): fix the host first.
4. **Profile and choose ONE finding** from the base run (`bloodhound run -- BASE ARGS`, then `report`, `top`,
   `hot-path`, `explain`, `hist`). Take the finding with the largest share of the gate metric. Write down the
   other findings too; they are not tried in this iteration.
5. **Make ONE change**, and commit it on its own so a revert is clean. The candidate is a new build of the same
   program with the same arguments and inputs.
6. **Correctness gate.** The project's own tests must pass (`blood check && blood test`, `just test`, `cargo test`),
   before any session. A change that fails them is reverted, whatever the numbers say. No build or test runs during a
   session (step 7): they perturb the timing.
7. **Measure, twice, both registered.** One session on the main workload and one on the held-out workload, each
   `bloodhound bench --abba --runs N --binary BASE --binary CANDIDATE -- BASE MAIN_ARGS --vs CANDIDATE MAIN_ARGS` (and the
   same with the held-out arguments). The bench lock holds one session at a time: a second one waits.
8. **Decide.** `bloodhound verdict MAIN_SESSION HELDOUT_SESSION`. Keep the change only when its `keep` is `true`: the main
    session is `faster` (its interval wholly below 1, past its band), and the held-out session is not slower (its interval's
    upper end is under 1 plus its band: `same` and `inconclusive` there pass, `slower` does not). Anything else is a revert:
    a `same` or `inconclusive` main, and every `slower`. A larger N is allowed only if the pre-registration planned it. Never
   re-run a session hoping for a better result.
9. **Record** the iteration, kept or reverted, then start the next iteration from the kept build (or the old base after a
   revert) at step 3:

   ```text
   | # | finding (code, subject, file:line) | change (commit) | gate | main: ratio, interval, verdict | held-out: ratio, interval, verdict | combined | kept? |
   ```

Pins block: pin the inputs and the harness before the loop, and check them before every session. A failed check stops the
loop; it is not repaired by editing the pinned file.

```sh
mkdir -p pins && printf 'id,value\n1,alpha\n2,beta\n' > pins/input.txt
sha256sum pins/input.txt > pins/pins.sha256
sha256sum -c pins/pins.sha256
# expect: pins/input.txt: OK
```

## 5. The anti-overfitting contract

These rules bind the agent that runs the loop. The loop exists to stop a change being kept on luck, so each rule closes
one way of getting a lucky result:

- **The agent does not edit or choose the workload inputs, the harness or the correctness check.** They are fixed by the
  person or the setup before the loop starts, and pinned by hash (the pins block, and the `--input` hashes that each
  run records). The agent may change the program under test and nothing else. If a pinned file must change, the loop
  restarts with a new pre-registration.
- **No best-of-N.** One registered session decides each iteration. Sessions run again for the same pair are recorded and
  reported: bloodhound warns when a pair is measured again on the host (`N sessions of this pair`). Report the session
  that was pre-registered, not the fastest one.
- **No picking the best of many.** Of several findings, several runs or several sessions, none is singled out for being
  significant. The finding is chosen by rule (step 4), and the rest are logged.
- **The verdict must hold on the held-out workload.** A keep needs the main `faster` and the held-out session not slower
  (`keep: true`). A change that wins only on the workload it was tuned on is an overfit: its held-out session is then
  slower, or its interval reaches past the bound, and it is reverted.
- **One session at a time on a host.** The bench lock enforces it. Do not run a build, a test or another workload on the
  same host while a session runs; they are the noise the session measures.
- **Instructions are never the gate.** `counter.instructions` counts work, not time: it is refused as a gate and is a
  descriptive secondary in every session. A change that executes fewer instructions but runs slower is not faster.
- **An `inconclusive` result is a revert**, not a "probably better". A bigger N is only what the pre-registration
  planned.
- **Every iteration is recorded**, kept or reverted. A log with only the kept changes is not evidence.

## 6. Reading a verdict

### 6.1 The verdict and its reasons

A session's `summary.json` has `verdict.primary_verdict`, one of `faster`, `slower`, `same` or `inconclusive`, with
`ratio` (time B over A: below 1, B is faster), its 95 % interval `ci_lo`..`ci_hi`, `mde_pct` (the noise floor) and
`band_pct` (the practical band: `max(3 x mde_pct, 0.5)` %, or the fixed `--band-pct`; `band_formula` says which). The verdict
comes from the interval only. `faster` or `slower` needs the whole interval on one side of 1, past the band; `same` needs
the whole interval inside the band. The reason of an
`inconclusive` verdict and what to do with it:

| `reason` | what it means | what to do |
|---|---|---|
| `InsufficientSamples` | fewer than six runs on a side, or a noisy metric in a single run | plan N of at least 6. A revert if the plan did not have it |
| `InvalidSamples` | a zero in a paired metric, so there is no ratio (common for `user_ns`, `majflt`, `sys_ns` in short runs) | the gate is not zero in a sound run; if it is, the workload is too short. That is a new pre-registration, not a retry |
| `OverlappingCi` | the interval reaches across 1 (or across the band): the difference is not established | revert |
| `BelowThreshold` | the effect, even if it is real, is inside the band (`band_pct`) | revert: it is too small to keep |
| `BelowNoiseFloor` | the point estimate is closer to 1 than the A/A noise floor (`mde_pct`) | revert: this host cannot show a difference that small |
| `ZeroWidthCi` | every paired ratio is the same, so the interval has no width and says nothing | revert; a deterministic run needs no statistics, so check the workload is what you think |
| `Noisy` | the pairs are dispersed (MAD and IQR gates) | the host is not quiet: look at `loadavg` in `session.json` and at other load. The session is void; a new session is a new registration (section 5) |
| `Bimodal` | the runs form two clusters (frequency scaling, migration between cores) | pin the whole bench with `taskset -c LIST` on both sides, and record it; the new session is a new registration |
| `UnstableEnvironment` | the A/A block itself says faster or slower: the host drifts, and nothing in the session is judged | the session is void. Make the host quiet, then run a new session |
| `Multiplexed` | the counter gate was multiplexed (the PMU had too few slots); its values are not exact | gate on `target_wall_ns`, or raise `--counter-ms`, in the pre-registration |
| `NotInterleaved` | a timing metric across two sets (`diff` of two separate benches), not one session | measure the two commands in one `bench --abba` session (section 10 shows why) |
| `PostHoc` | `diff --metric NAME` named a primary after the fact | never a decision: the metric's row is description only |
| `MainNotFaster` | `bloodhound verdict`: the main session is not `faster`, so nothing is kept | revert |
| `HeldOutInferior` | `bloodhound verdict`: the held-out session's interval reaches past its bound (1 + its band), or it has no judged interval | revert |
| `HeldOutDisagrees` | `bloodhound verdict --rule both-faster`: the held-out session does not agree with the main session | revert |
| `NoDirection` | the metric has no better side (not a gate) | none: it is descriptive |

`bloodhound verdict MAIN HELDOUT` takes two session directories, on one gate, under the rule `noninferior` (the default):
`keep` is true only when the main is `faster` and the held-out interval's upper end is under its bound (1 + its band). The
combined verdict is `faster` when kept, `slower` when either session is `slower`, otherwise `inconclusive` (`MainNotFaster`
or `HeldOutInferior`). `--rule both-faster` is the earlier rule: `faster` only when both are. Sessions on different gates or
with different band formulas are refused (exit 2). It exits 1 when a session cannot be read.

Counts are judged differently from times. `syscalls.calls`, bytes, errors and faults are **exact** when every run on
each side reports the same value (`method: exact`): equal is `same`, otherwise `better` or `worse`. When a side's
counts differ between its runs, the count is judged by the paired judge like a time, and it can be inconclusive. Read
`method` before you read the verdict.

### 6.2 `no change (identical code)`

When both sides are the same code, the session says `"identical": true` and `"note": "no change (identical code)"`. Identical
means: the same binaries by build fingerprint (in the same roles), the same argv after the program, and the same inputs.
The A/B rounds are skipped; the A/A block still runs, so the noise floor is measured and the verdict is `same` with no
timing judgement. Use it for the baseline (step 3). A candidate that reports identical code is not a change: nothing to keep.
A byte-identical rebuild is identical too; a rebuild with other bytes (the same work) is judged, not identical.

```sh
# Identical code: the same binary on both sides, pinned with --binary. No A/B rounds; the A/A block gives the floor.
OUT=$(bloodhound bench --abba --runs 6 --label baseline --binary out/fixtures/rfx -- out/fixtures/rfx small-writes 200000 --vs out/fixtures/rfx small-writes 200000)
echo "$OUT" | jq -c '{identical, note, verdict: .verdict.primary_verdict, mde_pct: .noise_floor.mde_pct}'
# expect: "note":"no change (identical code)"
```

### 6.3 Refusals

A refusal is not a verdict. Fix the cause and register the session again.

- `--gate counter.instructions` (or any gate other than `target_wall_ns` and `counter.cycles`): exit 2, with the reason:
  instructions count work, not time, and multiplexing biases them. It stays a descriptive secondary.
The refusals, run here (the gate and a target that exits non-zero):

```sh
rc=0; bloodhound bench --abba --runs 6 --gate counter.instructions -- out/fixtures/rfx small-writes 200000 --vs out/fixtures/rfx buffered-writes 200000 > /dev/null 2> refused.err || rc=$?
echo "gate refusal: exit $rc"; head -1 refused.err
# expect: gate refusal: exit 2
# expect: is not a gate
rc=0; bloodhound bench --abba --runs 6 -- sh -c 'exit 3' --vs sh -c 'exit 3' > /dev/null 2> failing.err || rc=$?
echo "failing target: exit $rc"; head -1 failing.err
# expect: failing target: exit 1
# expect: exited 3: refused
```

The other refusals:

- A session whose runs differ in `env_hash` (the host's CPU, governor, turbo, SMT, isolation, kernel) or in their input
  hashes: exit 1, `not comparable, refused`. Both sides must run on the same host state.
- A target that exits non-zero: exit 1, `exited N: refused`. A wrong result gets no speed verdict. `--allow-fail` keeps
  the runs, for looking only.
- `diff` of two sets whose hard settings differ (tier, unwind, hz, counter period, off-CPU, fault stacks, events, syscall
  stacks, probes): exit 2, naming the fields (`pkg/cli/README.md`, `diff`).
- `--cpus` is refused: pin the whole bench with `taskset -c LIST`.

### 6.4 Environment and pin warnings

Warnings are not refusals. `diff` lists them in `comparable.warnings`, and the session lists its own in `warnings`:

- `env: the environment differs (env_hash A -> B): env.governor performance -> powersave`: the two sets ran on different
  host states. A timing verdict across them is not a decision; measure them in one session.
- `env: the environment is recorded on one side only: not compared`: one side was sealed before the environment was
  recorded. Run it again.
- A different target build-id, binary fingerprint or input hash warns. The target's build-id changes after every edit,
  so that warning is expected in a loop; an input-hash warning is not: the held-out and main inputs must match their pins.
- `N sessions of this pair ... report the one you pre-registered, not the best of them`: the pair was measured before on
  this host. Report the pre-registered session.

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
session judges them (it is not identical code). A real iteration has two builds: `--vs CANDIDATE` with the same argv, and
`--binary` on each build so that the set records its fingerprint.

The pre-registration, written before the first session:

```text
main:       rfx small-writes 200000     vs   rfx buffered-writes 200000
held-out:   rfx small-writes 100000     vs   rfx buffered-writes 100000
gate:       target_wall_ns (default)
runs:       8 ABBA rounds, 8 A/A rounds, warmup 1; eBPF tier (the VM)
guard:      syscalls.calls, judged exactly (method exact), read from the main session's diff
decision:   keep only if bloodhound verdict says keep: true (main faster, held-out not slower)
```

The main and held-out sessions, and the combined verdict. This block runs in the VM so that the syscall counts are exact:

```sh vm
M=$(bloodhound bench --abba --runs 8 --label main --binary out/fixtures/rfx -- out/fixtures/rfx small-writes 200000 --vs out/fixtures/rfx buffered-writes 200000 | jq -r .dir)
H=$(bloodhound bench --abba --runs 8 --label heldout --binary out/fixtures/rfx -- out/fixtures/rfx small-writes 100000 --vs out/fixtures/rfx buffered-writes 100000 | jq -r .dir)
jq -c '.verdict | {primary_verdict, ratio, ci_lo, ci_hi, mde_pct}' "$M/summary.json" "$H/summary.json"
bloodhound verdict "$M" "$H" | jq -c '{keep, rule, primary_verdict: .verdict.primary_verdict, reason: .verdict.reason}'
jq -c '.deltas[] | select(.name == "syscalls.calls") | {name, method, base, current, verdict}' "$M/diff.json"
# expect: "primary_verdict":"faster"
# expect: "method":"exact"
```

The same two commands as separate benches. The timing verdict is not available across two sets:

```sh vm
A=$(bloodhound bench --runs 8 --label small -- out/fixtures/rfx small-writes 200000 | jq -r .set)
B=$(bloodhound bench --runs 8 --label buffered -- out/fixtures/rfx buffered-writes 200000 | jq -r .set)
bloodhound diff "$A" "$B" > separate.json
jq -c '.verdict | {metric, primary_verdict, reason}' separate.json
jq -c '.deltas[] | select(.name == "syscalls.calls") | {name, method, base, current, verdict}' separate.json
# expect: "reason":"NotInterleaved"
```

Why the separate benches are inconclusive, even for a count that falls about 1,700 times:

- `diff` takes its verdict from the gate, `target_wall_ns`. The two sets were measured at different times on the host, so
  their timing is `NotInterleaved`, whatever the counts say. Only the two sides of one session (`a/` and `b/`) share the
  host's drift, because their rounds alternate (round i pairs A_i with B_i). Two separate benches do not.
- The count line is a guard, not the decision. Here it reads `better`, exact, because every run on each side reported the
  same count (200090 for small-writes, 115 for buffered-writes). If a side's count varies between its runs, the count is
  judged as a time is, and the count itself can be inconclusive. The decision still comes from the session, not from a
  count in a diff of two sets.
- A session's `diff.json` (the same as `bloodhound diff a/ b/`) is the one comparison that can say `faster` for timing.

The output of the main and held-out sessions, from the run of this skill's test (trimmed; values vary between runs):

```text
{"primary_verdict":"faster","ratio":0.08,"ci_lo":0.068,"ci_hi":0.099,"mde_pct":7.4}
{"primary_verdict":"faster","ratio":0.157,"ci_lo":0.143,"ci_hi":0.187,"mde_pct":10.4}
{"keep":true,"rule":"noninferior","primary_verdict":"faster","reason":""}
{"name":"syscalls.calls","method":"exact","base":200090.0,"current":115.0,"verdict":"better"}
```

The first two lines are the main session (200000 bytes) and the held-out session (100000 bytes); the third is the combined
verdict; the last is the count guard from the main session's `a/` and `b/`.

The output of the separate benches (the count line is the same as the guard above, but it is not the decision):

```text
{"metric":"target_wall_ns","primary_verdict":"inconclusive","reason":"NotInterleaved"}
{"name":"syscalls.calls","method":"exact","base":200090.0,"current":115.0,"verdict":"better"}
```

The decision for a real change would be: keep only if `keep` is true (the main is `faster`, and the held-out session is not
slower). Here the sessions
are the stand-in, so the example ends at the protocol: the number of the scenario is not a claim about a code change.

Host gate note: on the perf tier, the same comparison with `--gate counter.cycles` is judged on cycles instead of wall time:

```sh
bloodhound bench --abba --runs 6 --gate counter.cycles -- out/fixtures/rfx small-writes 200000 --vs out/fixtures/rfx buffered-writes 200000 | jq -r '.verdict | "\(.gate) \(.primary_verdict)"'
# expect: counter.cycles faster
```

It is judged on cycles instead of wall time.
Use it when wall time is too noisy for the host. `counter.cycles` must not be multiplexed (`Multiplexed`); the target must
run long enough for the counters (about 0.1 s and up), or the verdict is `InvalidSamples`.

## 11. Privileges and limits

- Host without eBPF: `syscall.*` findings, `top --kind syscall` and `hist --kind syscall` are absent (the run says why).
- Counters need a target that runs long enough to be sampled (about 0.1 s and up); shorter runs give `InvalidSamples`.
- Off-CPU stacks on the perf tier are approximate; the eBPF tier gives true ones.
- The summary's findings list is capped at five; read `findings.json` for the rest.
- The verdict is a 95 % interval from the paired rounds, not a p-value. Its interval is the judgement; a point estimate is not.
- Sessions on this host are one at a time (the bench lock, `/tmp/bloodhound-UID/bench.lock`). Each pair measured on the host is recorded in `pairs.txt` in the lock directory.
