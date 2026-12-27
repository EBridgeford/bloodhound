# Self-optimization: bloodhound optimizing bloodhound

The proof of concept for the optimization loop, run on bloodhound itself: profile bloodhound against a workload, pick a
finding, make one change, test it, measure it, keep or revert, repeat. The scripts are in `scripts/selfopt/`. They report
facts and no decisions: **bloodhound gives information, the agent judges.** Each iteration's agent reads the facts, decides,
and says why in its log. The earlier protocol (v1 to v3, with its pre-registrations, pinned harness and verdicts) is in git:
`2c4db40:docs/self-optimization.md` is its last full text.

## Workloads

**Lane A (analysis).** `scripts/selfopt/workload-a BIN [main|heldout]` runs BIN over each frozen capture of a set: `seal` into
a scratch directory, then `top` (on-CPU and off-CPU), `explain`, `hot-path`, `hist` and `report`. Every command must exit 0, and
each sealed run's table row counts and top-3 functions must equal `reference.json`, which is the observer's own seal of each
capture. `measure-a` times it under `bench --abba`. The observed target is that shell script, so bash start-ups are in the wall.

**Lane C (capture).** `measure-c BASE CAND [N]` observes `BIN run --quiet -- taskset -c 2 rfx hot 300`. Only the target is
pinned; pinning the observer as well inflated setup to 204-410 ms. The wall is the target's wall plus bloodhound's setup and
seal. The bare target's wall and each side's overhead over it are printed as context, not judged (about 2.1% on this host).

**Main and held-out sets.** Main is what an iteration is measured on. Held-out checks that a result is not particular to it.
Lane A main: `rfx-mixed`, `rfx-threads`, `bfx-mixed`, `rfx-nofp-cfi`; held-out: `ho-rfx-threads`, `ho-bfx-hot`,
`ho-bfx-hot-cfi`. Lane C main: `rfx hot 300`; held-out: `bfx hot 300`, another target. Both sessions are printed, and the
agent decides how much the held-out one counts.

**Shared frozen inputs.** `~/.cache/bloodhound/selfopt/inputs/<content-sha>/`, read-only, outside every worktree. The
content-sha is the sha256 of the set's `MANIFEST`, and it is the one line of `scripts/selfopt/inputs.pin`
(`44eda1f7...26e9` on this host). The set holds the fixture binaries (`bin/rfx`, `bin/bfx`, `bin/rfx-nofp`), seven captures made
once by observer `70363f7` with `--keep-raw`, `inputs.json` and `reference.json`. `scripts/selfopt/inputs --check` verifies
every byte against the pin, and creating the set again is refused: it would be different bytes. The captures record their
binary paths, so the set sits behind the symlink `inputs/.stage`, which keeps those paths valid. The pinned observer
(`scripts/pinned-bloodhound`, with `scripts/pinned-bloodhound.rev`) builds one commit once into
`~/.cache/bloodhound/pinned/<sha>/`, source beside it. The VM does not share that cache: copy the observer under `out/` before
`scripts/vm-run` (`scripts/test.d/selfobs.sh` does).

## What was learned about measuring

- **Interleave.** `bench --abba` runs base and candidate alternately, so host drift hits both sides. A session is N ABBA rounds
  plus N A/A rounds; the A/A block is the session's own noise floor.
- **The floor is small here.** A/A calibration: lane A 0.2-0.5% (v2) and 0.4% (v3); lane C 0.1%. Identical sides still read up to
  0.8% apart on the held-out set (1.005 to 1.008). The offset is recorded, not tuned.
- **Instruction counts mislead.** `counter.instructions` was multiplexed and biased: identical binaries gave a 1-3% ratio bias
  and about 5% spread per run. Cycles and instructions are now one counter group and multiplexing is flagged (tooling 6), but
  the bias remains. The judged metric is the wall (`target_wall_ns`), with `counter.task_clock_ns` beside it. Instructions are
  descriptive only.
- **Process start-up is in shell workloads.** `_dl_relocate_object_no_relro` and the bash frames are the cost of the workload's
  processes, not of bloodhound. Keep the process count low, and do not read those rows as targets.
- **A single run's profile is thin.** A run of lane A has about 120 on-CPU samples, so one row is about 0.8%. Aggregate over
  runs (`top --set`) before acting on a row.
- **Short multi-threaded targets are noisy.** `rfx threads 4 2000` (4.6 ms) had an 82% noise floor. Lane C's target runs 2.5 s.
- **Held-out can disagree.** Iteration 2 was 13.5% faster on main and showed no change on held-out (see Results).

## Results so far (v1 protocol, superseded)

v1 judged each change on `counter.instructions`, with task-clock as the fallback and one re-measure at a larger N.

| # | lane | change | measured | decision |
|---|---|---|---|---|
| 1 | A | `parse_unit` reserves `fns` (pkg/dwarf/unit.blood) | instructions 0.992 [0.952, 1.027], inconclusive; task-clock 0.997 [0.996, 0.998] | reverted |
| 2 | A | `fn_totals` passes the tree by read, no clone per node (pkg/cli/drill_read.blood) | instructions 0.643 [0.615, 0.670]; wall 0.841 [0.839, 0.842] | kept |
| 3 | C | `replay_live` backs off while idle (pkg/capture/capture.blood) | target wall 0.995 [0.994, 0.996]; this run pinned the observer, so not comparable | reverted |
| 4 | A | `fixed` checks the bounds once (pkg/dwarf/reader.blood) | instructions 0.989 [0.971, 1.034] at N=30 (inconclusive); 0.966 at N=60 | reverted |

Iteration 2's later re-check (one run, under the registered amendment; base without the change against the change, N=30):
main 0.865 [0.863, 0.867], noise floor 0.3%; held-out 0.999 [0.997, 1.000]. The main workload is about 13.5% faster, and the
held-out set does not move. The reason is untested; the likely one is that the held-out inputs do not build a large tree for
`fn_totals`. The change stays, as a clear gain on the workload the loop is judged on. Its sibling `Tree.function_name(t.clone())`
in `commands.blood` is not done.

Iteration 3's finding is open: `replay_live` wakes every 1 ms, about 2500 times a run, while it has nothing to decode. Its cost
is the wake-ups on the CPU the target shares, not the work.

## Protocol history

v1 is above. v2 added a gate per lane, a held-out set, an A/A floor in each session, a pre-registration and a keep rule. Its
six iterations were void. The harness pin covered an `inputs.json` with run ids and timestamps that lived only in a removed
worktree, so five iterations were blocked at the harness check before any measurement, and the sixth was cancelled. v3 pinned
the content instead (a MANIFEST of file hashes in the shared cache), added a band rule (max(3 x MDE, 0.5%)), a non-inferiority
rule and a keep field, and was calibrated with base against base. It was dropped for this light loop. The pin, protocol checks
and verdict code cost more than the decisions need, and the decision is the agent's. The shared frozen inputs and
`inputs --check` stay, because the numbers only mean something while the bytes do not change.

## Light loop

Each iteration is one agent, in its own worktree from the base commit (`opencode` worktree tools), with one change and one log
entry.

1. **Profile.** Build the base (`scripts/selfopt/build out/selfopt/base/bloodhound <base-commit>`), then profile it:
   `"$(scripts/pinned-bloodhound)" run --hz 999 --quiet --out out/selfopt/prof -- taskset -c 2 scripts/selfopt/workload-a out/selfopt/base/bloodhound main`.
   Read `top --kind on_cpu -n 12`, `explain` and `hot-path`. If the top rows are one or two samples, profile three runs and use `top --set`.
2. **Pick one finding.** Log the command and its trimmed output.
3. **Make one change** in the worktree. The output must stay the same, and say how you checked.
4. **Test.** From the root: `blood check`, `BLOOD_NO_VERDICT_CACHE=1 blood test`, the relevant `scripts/test.d/*.sh`, `scripts/selfopt/build out/selfopt/cand/bloodhound`, then `scripts/selfopt/workload-a out/selfopt/cand/bloodhound main` and `... heldout`. A workload-a failure means the change is wrong: revert.
5. **Measure once:** `scripts/selfopt/measure-a out/selfopt/base/bloodhound out/selfopt/cand/bloodhound 30`. For a change on the capture or run path, also `scripts/selfopt/measure-c ... 10`. Each prints one JSON facts line and the paths of its sessions.
6. **Decide yourself.** Read the facts: each metric's ratio and interval, `n`, the A/A `noise_floor`, `same_code`, `comparability.differing`, and both sets. Say which metric you judged on and why, whether the held-out set agrees, and keep or revert. If a result is inside the floor, say so and revert, or re-measure and log the re-run.
7. **Log it** below, with the template.

Rules that keep the data honest: do not edit the frozen inputs, the workloads or the reference check during a loop. Do not build or run tests while a measurement runs, since they shift the numbers. Report every measurement you took, including re-runs. Compare only builds of one base on both sides.

The facts line has the keys `schema, lane, n, same_code, same_argv, same_inputs, identical, comparability, noise_floor, metrics, sessions`.
Each metric has `main` and `heldout` entries with `time_ratio`, `ratio_ci` and `ratio_basis`, `median_ratio`, `delta_pct`, `mux_min`, `n_base`, `n_current`, and `base` and `current` (the per-side values); `comparability` has `differing` and `missing`. A refused run prints `status: "refused"` with a reason and exits 1.
Environment: `SELFOPT_CPU` (default 2 of 3+ CPUs), `SELFOPT_CACHE`, `BLOODHOUND_PINNED_CACHE`, `SELFOPT_KEEP=1` (keep workload-a's scratch runs).

Log template:

```
### Iteration K: lane A|C, kept|reverted (file: change)
- Finding: `command`, trimmed output
- Change: what and why; files (+/-); how the output was checked unchanged
- Tests: blood check, blood test, relevant scripts, workload-a on cand (main, heldout)
- Measurements (every session, re-runs too): measure-a BASE CAND N facts: main ratio [CI], n, floor; heldout ratio [CI], n, floor;
  same_code; comparability.differing
- Decision: keep or revert; the metric judged on, and why; whether held-out agrees
- Tooling feedback: item numbers (new items take the next number)
```

## Iteration log

_Iterations are appended here, newest last._

### Iteration 5: lane A, reverted (pkg/dwarf/unit.blood: `read_fn` moves `av` instead of cloning it)
- Finding: `top out/selfopt/prof/r{1,2,3}/taskset-*  --kind on_cpu -n 10` (pinned observer e7c1c2c, workload-a main, 999 Hz,
  ~104 samples a run): rank 1 is `bh_dwarf.read_fn` at `pkg/dwarf/unit.blood:99` with 9.6, 9.9 and 10.1 % self in the three runs.
  `hot-path` of its stack: `bloodhound.seal` -> `symbolize` -> `resolve_module` -> `Dwarf.lookup_many` -> `locate_indexed`
  -> `Dwarf.ensure` -> `parse_unit` -> `read_fn`. Rank 2 `UnitCode.find_fn` 4.8-5.0 %. The whole DIE walk is eager per unit.
- Change: `read_fn` passed `av.clone()` to `str_of`, `num_of`, `ref_of`, `addr_of` and to `high_av`/`ranges` in
  exclusive `if` branches; each now moves `av` (12 call sites, +12/-12 in one file). The clones are one per attribute of every
  function DIE. Output checked unchanged: `blood check` ok; `BLOOD_NO_VERDICT_CACHE=1 blood test` 276/276 passed;
  `cli`, `trace`, `drill` and `reseal` scripts exit 0; `workload-a` on cand exit 0 for main and heldout, so each sealed
  run's row counts and top-3 functions match `reference.json`.
- Measurements: `measure-a out/selfopt/base/bloodhound out/selfopt/cand/bloodhound 30`, once (log in
  `out/selfopt/measure-a/20261227T044830/`). Main: wall_ns 1.002 [0.999, 1.004], n 30/30, floor 0.4 %; target_wall_ns 1.000
  [0.999, 1.001], floor 0.3 %; cpu-side: user_ns 1.003 [0.974, 1.018], sys_ns 1.000 [0.980, 1.029]; instructions 0.992 (descriptive).
  Held-out: wall_ns 1.000 [0.997, 1.005], target_wall_ns 1.001 [0.999, 1.004], floor 0.5 %. same_code true, identical true,
  comparability.differing only `argv` (the role-token path, as designed). The row that was meant to move,
  `fn.bh_dwarf.read_fn.self_pct`, is 0.947 [0.811, 1.164], bimodal, so it does not show a change. `fn.bh_dwarf.UnitCode.find_fn`
  reads 1.34 [1.27, 1.38], but that is a share of the total, and the total shrank, so it is not a time increase.
- Decision: revert (`git checkout -- pkg/dwarf/unit.blood`). Judged on wall_ns, the metric the loop judges lane A on: the ratio
  is 1.002 with an interval inside the 0.4 % floor, and held-out agrees (1.000). The clones were cheap next to the cost of the
  whole eager walk, so removing them does not change the walk's time. The real cost is the per-unit eager parse of every
  DIE (a lazy or narrower walk), which is a bigger change than one optimization, so this entry stops here. Not re-measured.
- Tooling feedback: 42 (`top` on a run directory under `--out`: `last` is a text pointer there, and `top <out>/last` fails
  with `no readable stack tables`; pass the run directory). 43 (the pinned observer e7c1c2c lacks `top --stacks`, which item 18
  marks fixed in e71b443; base has it. Profile with the observer that has the feature, or note the pin). 44 (`measure-a`'s
  `fn.*.self_pct` is a share of the total, so a ratio of 1.34 reads as a regression when the total shrank; label it as a share).
  45 (a self row on a function's declaration line, such as `read_fn` at line 99, does not localize the hot statement; a
  per-line split of the self count would have shown which attribute or struct copy costs).


### Iteration 6: lane A, kept (pkg/cli/commands.blood, pkg/cli/drill_read.blood: pass `t` by read instead of `t.clone()`)
- Finding: `top out/selfopt/prof/r1/taskset-20261227T045012-1eeb --kind on_cpu -n 14` (base, workload-a main, 999 Hz, 122 samples; the
  profile ran under the pinned observer e7c1c2c, queries under base): rank 1 is `__memcpy_avx512_unaligned_erms` at 6.6 % self
  (`user_location` `pkg/cli/drill_read.blood:348`, `call_site`). Runs 2 and 3: 4.0 % and 4.9 %. `top --stacks` on it shows the
  copy under `Tree.user_kind` -> `__blood_retain_t_Tree` -> `__blood_retain_t_Buf_f64`: each `t.clone()` of the `Tree` copies its
  Vec fields. Reading the source: the `top` loop (commands.blood:314-317) runs once per function with self > 0 and calls
  `Tree.user_at`, `Tree.function_name`, `Tree.user_kind` and `Tree.def_place` with `t.clone()`, four deep copies of the whole tree per row.
  The helpers take `t: Tree` as a read parameter, so the clone is not needed.
- Change: the four calls in the `top` row (commands.blood:314, 317) and `Tree.user_kind` and `Tree.inlined_into` (drill_read.blood:348,
  367) pass `t` instead of `t.clone()` (+4/-4 across two files). The `drill.blood` and `group_out` clones are not
  touched (one per node in drill, a smaller cost; left for a later iteration). Output checked unchanged: `measure-a` reports
  `identical: true`, `same_code` as the argv differs only by the role token, and `workload-a` on cand matches `reference.json`
  (main and heldout).
- Tests: `blood check` ok; `BLOOD_NO_VERDICT_CACHE=1 blood test` 276 passed, 0 failed; `scripts/test.d/cli.sh`, `trace.sh`
  (14/14 blood tests inside, pyarrow snippets), `drill.sh`, `reseal.sh` all exit 0 ("all checks passed"); `scripts/selfopt/build
  out/selfopt/bin/cand` ok; `workload-a` on cand: main ok (4 runs), heldout ok (3 runs). `scripts/test.d/e2e.sh` and the capture
  scripts were not run: the change is on the query path only, not the capture path, so lane C is not measured.
- Measurements (every session; one session only, no re-runs): `measure-a out/selfopt/bin/base out/selfopt/bin/cand 30`, facts in
  `out/selfopt/measure-a/20261227T045216/line.json`, sessions under the same directory. Main: wall_ns 0.978 [0.976, 0.980], n 30/30,
  noise floor 0.3 %; target_wall_ns 0.978 [0.976, 0.979], floor 0.3 %; user_ns 0.965 [0.934, 1.003] (noisy); sys_ns 0.994
  [0.951, 1.038] (noisy); samples.on_cpu 0.939 [0.909, 0.971]. Held-out: wall_ns 1.001 [0.998, 1.004], floor 0.3 %; target_wall_ns 1.001
  [0.999, 1.003], floor 0.2 %; user_ns 0.953 [0.905, 1.014] (noisy). same_code true, identical true, same_inputs true,
  comparability.differing only `argv` (the role-token path, by design).
- Decision: keep. Judged on wall_ns (and target_wall_ns, which agrees): the main ratio is 2.2 % faster with an interval of
  0.976-0.980, about seven times the 0.3 % floor. The held-out set does not move (1.001, inside its floor). The explanation that
  fits the data is size: the held-out runs have 11-12 functions and 12-20 frames (`ho-bfx-hot`, `ho-rfx-threads`), against 38-66
  functions in main, so the per-row copies are small there. That is an inference: no held-out run was made to test it. The
  profile's memcpy share (4-6 %) is the mechanism, but the wall change (2.2 %) is smaller than the memcpy rank alone would
  predict, because the memcpy row includes other callers (symbolize's section bytes, the capture seal).
- Tooling feedback: new items 46-48 (below). Item 21 stays open: the same silent `clone` for a read parameter was found again in the
  `top` loop, and this iteration fixed that loop and the two helpers.


### Iteration 7: lane C, reverted (pkg/model/collect.blood: `intern_stack` pre-sizes its key Vec)
- Finding: the capture side has almost no on-CPU cost of its own. `scripts/pinned-bloodhound run --out D -- BASE run --quiet --out E -- taskset -c 2 rfx hot 300`
  (the observer profiling the base observer observing `rfx hot 300`, 999 Hz, 2591 samples): `top D --kind on_cpu -n 40` gives
  `rfx::hot_spin` 69.3 %, `warm_spin` 19.8 %, `cold_spin` 10.0 %, all the target. The `bh_*` and std rows together are about
  1 % of samples, and the largest of them is `std.rt.buf_reallocs_flags` at `pkg/model/collect.blood:186` with one sample (0.04 %).
  Its off-CPU rows (`std.order_cmp` 2597 ms, `__memset` 2574 ms, `Bytes.slice_mut` 1679 ms) are the outer's wait, whose names
  do not match the code that waits (tooling 50).
- Where the observed run's time goes (timed directly, base binary): bare `taskset -c 2 rfx hot 300` 2557-2559 ms (3 runs);
  `base run` 2617, 2626, 2617 ms, so about +60 ms (2.3 %). `summary.json` phases: attach 2.60 ms, setup 0.50 ms, target
  2571 ms (13 ms slower than bare, the sampling interrupts at 999 Hz on the target). The rest, about 45 ms, is after the target
  exits: `base seal` on a kept capture takes 31 ms alone (symbolize, DWARF of the target, tables: lane A's code, run inside
  `run`). `headline.wall_ms` (2575 ms) stops before that seal.
- Change: `Aggregates.intern_stack` allocates `key` as `Vec.with_capacity<u64>(ips.len() + 1u64)`, not `Vec.new`, so the
  per-sample key is one allocation and not one per push (+1/-1 line). It is about 2600 samples a run, so the saving is sub-ms.
  No change in output.
- Checks: `blood check` ok; `BLOOD_NO_VERDICT_CACHE=1 blood test` 276 passed, 0 failed; `scripts/test.d/cli.sh`, `perf.sh`
  (session overhead 1.14 %), `sys.sh` exit 0; `selfobs.sh` and `e2e.sh` (VM) "all checks passed", 0 failed; `workload-a` on cand
  ok for main and heldout (rows and top-3 match `reference.json`).
- Measurements: `measure-c out/selfopt/bin/base out/selfopt/bin/cand 10`, once (`out/selfopt/measure-c-1.json`, sessions under
  `out/selfopt/measure-c/20261227T050048/`). Main: wall_ns 1.000 [0.999, 1.000] (OverlappingCi), target_wall_ns 1.000
  [0.999, 1.000]; the A/A block of the same session reads wall_ns 1.002 [1.001, 1.002], so the sides differ by that offset
  even when the code is identical, and the floor reported is 0.2 %. Held-out (`bfx hot 300`): wall_ns 1.000 [1.000, 1.001],
  target_wall_ns 1.001 [1.000, 1.001]. `identical` and `same_code` are false, as expected for a changed binary; the
  `comparability.differing` lists the argv, target_exe, build id and binaries.
- Decision: revert (`git checkout -- pkg/model/collect.blood`). Judged on wall_ns and target_wall_ns, as lane C is. The
  ratio is 1.000 on main and 1.000 on held-out, inside the offset (1.002) that the A/A block shows for identical code. The
  mechanism is real but about 1 ms out of 2.6 s, below what this session can see, and the code change is not worth keeping
  without a measured effect. Not re-measured. The change would be kept only if the attach/seal part of the overhead changed.
- Next for lane C (not done here): the 13 ms of target slowdown and the ~45 ms post-target seal are the overhead, not the
  collector's per-sample CPU. The seal part is lane A's symbolize code run inside `run`; a seal phase in `hist` would show it.
- Tooling feedback: new items 49-52 (below).


### Iteration 8: lane A, reverted (pkg/dwarf/line.blood, pkg/dwarf/unit.blood: skip the sorts of input already in order)
- Finding: three profiles of workload-a main under the pinned observer e7c1c2c (999 Hz, `run --hz 999 --quiet --out out/selfopt/prof/rN -- taskset -c 2 scripts/selfopt/workload-a out/selfopt/bin/base main`), read with base: `top <run dir> --kind on_cpu -n 14`. Rank 1 in all three is `bh_dwarf.read_fn` at unit.blood:99 (7.9, 4.3 and 4.9 % of samples in the three runs), the row iteration 5 reverted. The next group is the sorts: `std.merge_idx` (unit.blood:186 `pcs.sort_by` and line.blood:196 `rows.sort_by`), `row_cmp` (line.blood:10), `std.cmp_long` and `qfnthunk`. Their rows add to about 8, 10 and 4 % in runs 1-3. The other candidate, `std.hash.xxh64_round` at binaries.blood:33 (1.8, 4.3, 2.9 %), is tooling item 53. Stacks of `bh_dwarf.UnitCode.find_fn` (rank 2 in run 1) all go through `Dwarf.ensure`, so the DIE walk is the same cost as iteration 5.
- Change: `parse_lines` (line.blood) and `parse_unit` (unit.blood) run their sort only when a linear scan (`rows_sorted`, `pcs_sorted`) finds the input out of order. A stable sort, or the total order of `row_cmp` (seq is unique), leaves ordered input as it is, so the output should be the same. +25/-2 in two files, committed as 32d677e. Checked: `blood check` ok; `BLOOD_NO_VERDICT_CACHE=1 blood test` 276 passed, 0 failed; `cli`, `trace`, `drill` and `reseal` scripts "all checks passed"; `workload-a` on cand ok for main (4 runs) and heldout (3 runs). I did not count how often the skip fires, so it is not known whether these inputs are often in order.
- Measurements (one session, no re-run): `measure-a out/selfopt/bin/base out/selfopt/bin/cand 30`, facts in `out/selfopt/measure-a-1.json`, sessions under `out/selfopt/measure-a/20261227T050907/`. Main: wall_ns 1.005 [1.003, 1.008], n 30/30, noise floor 0.5 %; target_wall_ns 1.007 [1.004, 1.008], floor 0.5 %; user_ns 0.977 [0.947, 1.002] (noisy); samples.on_cpu 1.021 [0.985, 1.053]. Held-out: wall_ns 1.013 [1.008, 1.017], floor 0.9 %; target_wall_ns 1.013 [1.010, 1.016]. same_code true, identical true, same_inputs true; comparability.differing only `argv` (the role-token path, by design).
- Decision: revert (`git checkout 006e955 -- pkg/dwarf/line.blood pkg/dwarf/unit.blood`; the code commit 32d677e stays in the branch history, and this log is the only commit that remains). Judged on wall_ns: the candidate is 0.5 % slower on main and 1.3 % slower on held-out. Both intervals are above 1.0, and the held-out one is above its own 0.9 % floor. Nothing is gained to keep. The facts do not say why: the check may cost more than the skip saves, or the sorts never skip on these inputs, and the code layout could account for the rest. Not re-measured. A next try at the sorts would first count how often the skip fires in a throwaway build.
- Tooling feedback: new items 53 and 54 (below).

## Tooling feedback

One line per item. Numbers are kept from the earlier list, so references to them still work. Status is checked against the
code at `56b379d` and the commits named.

1. fixed (5538209): `top --set SET` gives the median and spread per function across a set's runs.
2. open: Blood names carry a build hash (`bfx.buffered_writes_05f19218...`), so `diff` joins break after a code change. Request: a key without the hash, or an unmatched-function report (none in pkg/analyze/diff.blood).
3. fixed (3c5bfa4): the pinned observer keeps its source beside the binary, so DWARF paths resolve. Two Blood std files stay missing (the toolchain's).
4. partly fixed (c29982f, a6a95c3): off-CPU rows name module, offset and the preempted/blocked split. `blocking_syscall` is `unknown` on the perf tier; only eBPF (VM) names it.
5. fixed (c29982f): preempted and blocked are separate kinds (`top --off`).
6. partly fixed (9eafae4): cycles and instructions form one group, and multiplexing is flagged per counter. Instructions stay biased, so they are descriptive only.
7. fixed (args.blood, 17a77e0): bench refuses a non-zero exit unless `--allow-fail` is given.
8. fixed (17a77e0): bench's stdout is the summary only.
9. fixed (35a8b9a): `seal RUN_DIR` works, and a capture path gets a message that says to use `capture/`.
10. fixed (35a8b9a): `hist NAME` takes `kind.name` (`phase.target`), and `hist RUN` lists the sketches.
11. fixed (a64f1ef): `last` ends with a newline.
12. fixed (e71b443): `top --kind fault` (needs `run --fault-stacks`).
13. open: allocator calls need the eBPF tier (`--probe malloc`); the perf tier has no allocator counts. The VM probe is not run here.
14. open, workload fact: process start-up is in lane A's profile. Keep the process count low; this is not a tool fix.
15. open: `blood build --release` does not print the resolved `--opt`; the build check infers it from inlined subroutines.
16. partly fixed (5efef03): `rfx mixed` takes `SCALE`; `bfx` does not yet (its SCALE was reverted there).
17. fixed (44475fe): runtime helpers carry `user_location_kind` (call_site or definition) and `def_location`.
18. fixed (e71b443): `top --stacks FUNCTION` lists the heaviest stacks with hash and counts.
19. fixed (a64f1ef): trace.sh and unwind.sh run `blood test` with `BLOOD_NO_VERDICT_CACHE=1`.
20. moot (248e5ac): the zero-width CI verdict went with the verdicts; the facts show the interval as it is.
21. open (Blood): a `.clone()` passed to a read parameter is silent and costly. Needs a lint. Found again in the `top` loop (commands.blood:317, four copies of the tree per row), fixed in iteration 6; `drill.blood` still clones per node.
22. moot: as 20.
23. fixed (e71b443): the same as 18.
24. fixed (measure-c): only the target is pinned; `taskset` wraps the target inside `run`.
25. fixed (bd790bd): the attach phase is in `hist` (`phase.attach`).
26. partly fixed (a6a95c3): off-CPU rows carry module and offset, so the sleep site can be found. The call's own line is not checked.
27. open: voluntary switches have per-thread counts (c29982f) but no owner per call site.
28. moot (248e5ac): the threshold went with the verdict; its successor is `band_pct` in the verdict3 work, also gone.
29. moot: no headline verdict since 248e5ac.
30. moot: instructions are not judged.
31. fixed (44475fe): inlined callees get their own line, with `line_approx` when the row has 0.
32. fixed (2a5d15b): the `top` row fields are in docs/tables.md, Query output.
33. moot (248e5ac): `verdict` prints a removal notice and runs compare.
34. moot: as 33.
35. moot: no session protocol now.
36. open, workload fact: the noise floor depends on the target's length (82% for `rfx threads 4 2000`, 4.6 ms). Read the floor against the target's wall.
37. moot: as 33.
38. fixed (e7c1c2c): `same_argv` replaces the binary path with its role token, so a copy of the same code is `same_code` and `identical`.
39. open: lane A's target is `workload-a`, a bash script, so bash start-ups are in its wall and its floor. This is the wall a user waits for; it is a design limit, not a bug.
40. open: a newer capture fails in an older build with "sealing ... failed for N table(s)", naming no table and no format version (pkg/cli/seal.blood:186).
41. fixed here (measure-a, measure-c): the refusal names bench's exit and that bench refuses a non-zero target, then the stderr head.
H1. partly fixed (e71b443): `seal` needs each mapped binary at its recorded path (pkg/cli/seal.blood:165). New captures record build-id and xxh64 (binaries.txt), and `seal --binaries DIR` finds moved binaries. The frozen captures predate that, so the staging symlink stays.
45. open: a self row on a function's declaration line (`read_fn` at `unit.blood:99`) does not show which statement costs; a per-line split of the self count would localize it.
44. open: `measure-a`'s `fn.*.self_pct` metrics are shares of the total, so a ratio can read as a regression when the total shrank. Label them as shares.
43. open: the pinned observer (e7c1c2c) lacks `top --stacks`, which item 18 marks fixed (e71b443 is not in the pin). The pin and the notes disagree.
42. open: `top <out>/last` fails with `no readable stack tables` when the run was written with `--out`; `last` is a text pointer there. Pass the run directory.
H2. moot: a session's observer had to be the commit that wrote its verdict; there are no verdicts now.
46. open: `top` names a `__memcpy` self row at its caller's line (`drill_read.blood:348`, a read call), but the copy is a `.clone()` of a struct with Vec fields, visible only in `top --stacks` as `__blood_retain_t_Tree` -> `__blood_retain_t_Buf_f64`. A row for a copy should name the clone's source line.
47. open: `top --set DIR` on a directory of run directories is refused with "no set or run called DIR", and the usage does not say what a set is (bench's set directory). Say so, or accept a directory of runs.
48. open: `measure-a`'s noise_floor lists counters that are zero on both sides (alignment_faults, context_switches, cpu_migrations, major_faults, drops, lost, majflt) with ratio 0.0 and `ci_excludes_one: true` (basis exact). They read as a 0 % floor with a signal, which is false. Drop them or mark them as no signal.
49. open: `top` on a run that observed a process tree (`run -- BIN run ... -- TARGET`) counts the inner observer and its target
in one profile. The capture side's own frames (`bh_*`) are a few samples among the target's, and there is no filter by exe or pid.
50. open: the off-CPU rows of an observer's own wait name unrelated code (`std.order_cmp` 2597 ms, `__memset_avx512_unaligned_erms`
2574 ms, `std.bytes.Bytes.slice_mut` 1679 ms, in the outer run of iteration 7). The waiting code is poll/sleep. Suspected: the blocked
frame's return address is symbolized in the wrong function. Not verified.
51. open: `summary.json` `headline.wall_ms` (2575 ms) excludes the seal that `run` does after the target exits (about 31 ms alone; the
process wall is 2617-2626 ms). A user reading `wall_ms` underestimates `run`'s cost.
52. open: `hist` has the phases attach, setup and target only. There is no phase for the seal `run` does after the target, so the
post-target cost cannot be read from the sketches.
53. open: the seal of a capture without binaries.txt hashes every mapped binary in full, on each seal (pkg/cli/seal.blood:158-162 calls `record_binaries`; pkg/capture/binaries.blood:28-33 reads and hashes each file). The frozen captures are read-only, so the write of binaries.txt fails and `let _ =` (seal.blood:162) drops the error without a word. Each seal then re-reads and re-hashes the target and its libraries: `xxh64_round` is 2-4 % of workload-a's on-CPU samples. A user sealing a writable old capture pays once; a read-only one pays on every seal, and nothing says so.
54. open: a sort's cost shows as `std.merge_idx_<hash>`, `std.cmp_long` and `qfnthunk_<hash>` rows at std/slice.blood:240, not at the caller (`pcs.sort_by` at unit.blood:186, `rows.sort_by` at line.blood:196). The caller is only in `top --stacks`. A row for a std helper should name the calling line, as item 46 asks for copies.
55. open, wrong fact (found in the conclusion measurement): `measure-a` reports `same_code: true` and `identical: true` for two different binaries. Example: `out/selfopt/measure-a/20261227T051121`, START (`bin/base`, build_fingerprint xxh64:2cf3bfb9d11b9fd2) and BASE (`bin/cand`, xxh64:077b34099bcea6f5); the files differ (sha256 differs, `.text` 0x2b0770 vs 0x2b0570 bytes). Cause: `pkg/cli/sets.blood:752` compares the first run of each side with `bh_capture.same_code`, and each side's run records both `--binary` entries (the same list), so the lists match whatever the code is. Any `measure-a` with the two binaries passed as `--binary` reads same_code true. The wall numbers do not depend on the flag, but `identical` must not be read as "no code change" until this is fixed.
56. open: `measure-c`'s `same_argv` is false by construction, so `identical` can never be true in lane C. The inner observer's `--out` path carries the side's name (`inner/main/base` vs `inner/main/cand`), and `comparability.differing` lists argv for that reason alone (`out/selfopt/measure-c/20261227T051301/line.json`). The out directory should be taken out of the compared argv, as the program path is.


## Conclusion of the light loop

The loop ran four lane-A changes and one lane-C change in the light protocol (iterations 5-8), after four v1 iterations. Each
iteration's log is above; this table is the summary. "Key numbers" are the judged metric's ratio with its interval (candidate
over base; below 1 is faster) and the session's floor. Iteration 6 is the only change that was kept.

| # | protocol | lane | finding | change | key numbers | decision |
|---|---|---|---|---|---|---|
| 1 | v1 | A | not recorded in the v1 table (the change reserves `fns` in `parse_unit`) | `parse_unit` reserves `fns` | instructions 0.992 [0.952, 1.027]; task-clock 0.997 [0.996, 0.998] | reverted |
| 2 | v1 | A | `fn_totals` clones the tree per node | passes the tree by read (`drill_read.blood`) | instructions 0.643; wall 0.841 [0.839, 0.842]; re-check main 0.865 [0.863, 0.867], held-out 0.999 | kept |
| 3 | v1 | C | `replay_live` wakes every 1 ms (about 2500 wake-ups a run) | back off while idle | target wall 0.995 [0.994, 0.996]; the observer was pinned, so not comparable | reverted |
| 4 | v1 | A | not recorded in the v1 table (bounds checks in `fixed`) | check the bounds once | instructions 0.989 [0.971, 1.034] at N=30; 0.966 at N=60 | reverted |
| 5 | light | A | `read_fn` is rank 1 (9.6-10.1 % self), but its copies are cheap next to the eager DIE walk | `read_fn` moves `av` | wall 1.002 [0.999, 1.004], floor 0.4 %; held-out 1.000 | reverted (not re-measured) |
| 6 | light | A | `top` clones the whole tree four times per row (memcpy 4-7 % of samples, under `Tree.user_kind`) | `top` and two helpers pass `t` by read | wall 0.978 [0.976, 0.980], floor 0.3 %; held-out 1.001 (floor 0.3 %) | kept |
| 7 | light | C | the capture side's own CPU is about 1 % of samples; the observed run is about 2.3 % slower than bare | `intern_stack` pre-sizes its key | wall 1.000 [0.999, 1.000]; held-out 1.000 [1.000, 1.001]; A/A offset 1.002 | reverted |
| 8 | light | A | the sorts in `parse_lines` and `parse_unit` are 8-10 % of samples | skip the sort when the input is in order (committed as 32d677e, then reverted) | wall 1.005 [1.003, 1.008], floor 0.5 %; held-out 1.013 [1.008, 1.017], floor 0.9 % | reverted |

**End-to-end, the loop's own change.** START is `a0c37ef` (the loop's first commit) and BASE is `e00747b` (its last, `Land piece light-4`).
Their only code difference is iteration 6's change (`git diff --name-only` lists `pkg/cli/commands.blood`, `pkg/cli/drill_read.blood`,
and this file). Both binaries were built with `scripts/selfopt/build`. `measure-a` ran with N=30 and `measure-c` with N=10, once each.

- `measure-a START BASE 30` (`out/selfopt/measure-a/20261227T051121/line.json`). Main: wall_ns 0.980 [0.979, 0.983], n 30/30,
  floor 0.3 %; target_wall_ns 0.980 [0.979, 0.983], floor 0.3 %; samples.on_cpu 0.953 [0.933, 0.980]; user_ns 0.948 [0.919, 0.998]
  (noisy); sys_ns 1.019 [0.960, 1.065] (noisy). Held-out: wall_ns 0.999 [0.998, 1.002], floor 0.8 %; target_wall_ns 1.001
  [1.000, 1.004], floor 0.7 %; samples.on_cpu 1.018 [0.982, 1.058] (noisy). comparability.differing: argv only.
  `same_code` and `identical` are reported true, but the binaries differ; that flag is wrong (tooling 55).
- `measure-c START BASE 10` (`out/selfopt/measure-c/20261227T051301/line.json`). Main: wall_ns 1.000 [0.999, 1.000], floor 0.1 %;
  target_wall_ns 1.000 [0.999, 1.001], floor 0.0 %. Held-out (`bfx hot 300`): wall_ns 1.000 [1.000, 1.001], floor 0.2 %;
  target_wall_ns 1.000 [1.000, 1.001], floor 0.1 %. Context, not judged: the bare target is 2559 ms, and each side's overhead is
  2.18 % of it. `same_code` false, as expected for two observers. `same_argv` false by construction (tooling 56).

My reading (mine, not the tool's): the change is about 2 % faster on the main lane-A workload and shows nothing on the held-out set,
whose interval sits inside its 0.8 % floor. Iteration 6's single session gave 2.2 %, so this end-to-end number repeats it. Lane C does
not move, which is expected: the change is on the query path. The held-out result fits the explanation in iteration 6 (held-out runs
have fewer functions, so the per-row copies cost little there), but no run tested that. Nothing in the loop changed the capture path.
The larger costs the profiles showed (the eager DIE walk in `parse_unit` and `read_fn`, and the observer's seal after the target
exits) were not addressed, and the sorts (iteration 8) were a measured loss. The loop ends here. Its next step would be a lazy or
narrower DIE walk, a larger change than the one-line iterations.

**Open tooling gaps, ranked by how much they got in the way** (each with its example):

1. Attribution: a profile row does not name the line that costs. `read_fn` at `unit.blood:99` (9.6-10.1 %) and the sort rows
   (`std.merge_idx`, `std.cmp_long`, at `std/slice.blood:240`) did not show the copy or the caller; each was found only through
   `top --stacks` and the source (items 45, 46, 54). This cost iterations 5, 6 and 8 most of their time.
2. Wrong facts: `same_code`/`identical` true for different binaries (55). It would pass a code change as no change.
3. Lane C cannot localize overhead. Iteration 7's outer profile mixes observer and target (49), off-CPU rows name unrelated
   code (50), `headline.wall_ms` excludes the post-target seal of about 31 ms (51), and `hist` has no seal phase (52).
4. `same_argv` is always false in lane C (56), so lane C's `identical` is never true.
5. Silent clones passed to read parameters are costly and need a lint (21). Iteration 6 found four per row by hand; `drill.blood`
   still clones per node.
6. The seal rehashes every mapped binary when the capture is read-only and the write of `binaries.txt` fails silently (53):
   `xxh64_round` is 2-4 % of lane A's samples, and it lands in the profile the loop reads.
7. `measure-a` lists counters that are zero on both sides with ratio 0.0 and `ci_excludes_one: true` (44, 48). Example:
   `noise_floor.main.lost` reads 100 % with a 0.0 ratio. Shares (`fn.*.self_pct`) read as regressions when the total shrinks (44).
8. The pinned observer lacks `top --stacks` (43), so the profile was read with the base build.
9. The noise floor depends on the target's length (36) and on bash start-up in lane A (39). In iteration 8 the held-out ratio
   1.013 sat above its 0.9 % floor, so it was read as a loss; a floor measured on a shorter target would have read differently.
10. `top <out>/last` fails when the run was written with `--out` (42).
