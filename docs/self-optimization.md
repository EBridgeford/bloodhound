# Self-optimization: bloodhound optimizing bloodhound

The virtuous loop, proven first on bloodhound itself: run bloodhound against a binary, find the hotspots, change one
thing, measure it with a noise-aware verdict, keep or revert, repeat. Everything is scripted under `scripts/selfopt/`, so
a worker follows the same steps every time.

**The current protocol is v3** (see "Protocol v3" below; the v2 record and its void iterations come after it). It was re-based on the corrected, user-approved protocol: a fixed gate per lane,
a held-out workload that must agree, a noise floor from an A/A block in the same session, a pinned harness, and no
re-measures. The v1 protocol and its four iterations are kept as a record, marked superseded (`## Protocol v1 iterations
(superseded)`). Two lanes measure different things:

- **Lane A (analysis):** the wall of bloodhound turning captures into run directories and answering queries (`seal`,
  `top`, `explain`, `hot-path`, `hist`, `report`), on the main captures and on the held-out ones.
- **Lane C (capture):** the overhead bloodhound's capture adds to a traced program (`run -- rfx hot 300`), on the main
  target and on a held-out target.

## Shared state (harness3)

The frozen inputs and the pinned observer are not per worktree. Every worktree reads the same bytes, and nothing under a
worktree is frozen state.

- **Frozen inputs:** `~/.cache/bloodhound/selfopt/inputs/<content-sha>/`, read-only (`chmod -R a-w`) once made. The content-sha
  is the sha256 of the set's `MANIFEST`: **`44eda1f754014131e8708314ed04a20c4d542e5e5fc1941d53b59c1eed0026e9`** (this host).
  `scripts/selfopt/HARNESS.sha256` pins it on its `frozen-inputs/MANIFEST` line.
- **MANIFEST:** one `<sha256>  <relative path>` line per file of the set, sorted by path: `bin/{rfx,bfx,rfx-nofp}`,
  `captures/<name>/*`, `inputs.json`, `reference.json`. It holds no run ids, timestamps or absolute paths. `inputs.json` (the
  inputs, their sets and args, with run ids as description) and `reference.json` (the correctness check's row counts and top-3
  functions) are covered by it.
- **Creation is one-shot.** `scripts/selfopt/inputs` is refused when the pinned set exists (verify it with `--check`), and when
  the pin names a set this machine lacks. A capture carries this host's run ids, timestamps and timings, so a second creation
  is different bytes and cannot match the pin. To use the set on another machine, copy its directory.
- **Staging:** seal needs every binary a capture mapped to exist at its recorded path. So the captures were made under
  `inputs/.stage`, which is now a symlink to the content directory, and the recorded paths still resolve.
- **Verification from any worktree:** `scripts/selfopt/harness --check` re-hashes the harness files and the shared set
  (`MANIFEST` hashes to the pin, every listed file matches, no other file). `scripts/selfopt/inputs --check` does the same for
  the set. The smoke test (`scripts/test.d/selfopt.sh`) checks the pin from a fresh worktree of HEAD, the read-only state, a
  changed or added file in a copy of the set, a tampered pin, and the refusal to create again.
- **Pinned observer:** `~/.cache/bloodhound/pinned/<sha>/bloodhound`, with its source tree beside it at `<sha>/src` (extracted
  with `git archive`, not a worktree). `scripts/pinned-bloodhound` builds it once, under a flock, and prints the path.
- **Environment:** `SELFOPT_CACHE` (default `~/.cache/bloodhound/selfopt`) and `BLOODHOUND_PINNED_CACHE` (default
  `~/.cache/bloodhound/pinned`). `SELFOPT_INPUT` is gone: the set is always the one the pin names.

## Void and cancelled iterations (v2)

- **v2-1 to v2-5: void.** Each was blocked at `scripts/selfopt/harness --check` ("frozen-inputs/inputs.json differs from
  HARNESS.sha256"), before any measurement or change. The cause: the pin covered an `inputs.json` that embedded run ids,
  timestamps and per-run capture hashes. That file lived only in the setup worktree's `out/`, which was lost when the worktree
  was removed. Regenerating it can never reproduce the pinned hash. Nothing was measured, so running these iterations again
  under v3 is not a re-measure.
- **v2-6: cancelled** before it measured.
- **The fix** is in the shared state above: v3 pins the content (a MANIFEST of file hashes, with no run ids), in a directory
  outside every worktree, and nothing regenerates it.

## Amendment (2026-12-26, harness3): the held-out rule is non-inferiority

Written before any v3 result was read. By the user's decision, the held-out rule changes. It replaces the earlier "both
faster" rule (protocol v2, item 7, and `verdict --rule both-faster`, which stays available as the earlier rule):

- **Keep** iff the main session is `faster` (its verdict: the time-ratio interval wholly past its band, and beyond its noise
  floor) **and** the held-out session is not slower: its `ci_hi` lies under `1 + its band`.
- A held-out `same` or `inconclusive` passes this when its upper bound holds. An unjudged one (UnstableEnvironment,
  InsufficientSamples, InvalidSamples, Multiplexed, PostHoc) does not.

**Applied to the registered `fn_totals` re-check** (the amendment of protocol v2: BASE' against CAND, N = 30 on both sets).
The result is not re-run. Its figures are as recorded in the v2 section below:

- Main: ratio 0.865, 95% CI [0.863, 0.867], noise floor 0.3%. Under v3's band (`max(3 x 0.3, 0.5)` = 0.9%) it is `faster`.
- Held-out: ratio 0.999, CI [0.997, 1.000], noise floor 0.1%. Its band is `max(3 x 0.1, 0.5)` = 0.5%, so the bound is 1.005.
  `ci_hi` 1.000 lies under 1.005: not slower.
- **Outcome under the new rule: keep.** The combined verdict is `faster`. Under v2's 2% band, both sessions give the same
  reading. This supersedes the v2 reading ("not confirmed", `HeldOutDisagrees`), which was the "both faster" rule's answer.
  The change is already in CAND (`70363f7`) and therefore in the v3 base (`6ad96b4`).

## Protocol v3 (pre-registration)

Written and committed before any v3 measurement. The calibration below is the first, and it runs after this commit. One block
covers the whole loop session, with no per-change amendments. A change to any item is a new protocol, not a retry.

1. **Version and driver.** Protocol v3. The driver (bench, verdict, and seal in the harness) is the pinned observer
   `scripts/pinned-bloodhound.rev` = **`6ad96b49056351d6e4e16e323c1c8f93136e080c`**, the verdict3 commit this piece is based on.
   It writes the session band fields, and its `verdict` has `--rule`. The frozen set was made by the v2 driver (`70363f7`). Its
   captures and reference are unchanged, and the 6ad96b4 build passes `workload-a` on both sets, so the seals agree.
2. **Gates.** Lane A: `target_wall_ns` of `workload-a BIN main`. Lane C: `target_wall_ns` of `BIN run --quiet -- taskset -c 2
   rfx hot 300`. Both are unchanged from v2. The v2 calibration floors were 0.1 to 0.5%, so there is no reason to change them.
3. **Size and rounds, fixed.** Lane A: N = 30 ABBA rounds and 30 A/A rounds per session. Lane C: N = 10 and 10. Warmup 1. Only
   the target is pinned (taskset around the target). The A/A block gives each session's noise floor (`mde_pct`).
4. **Band.** Per session: `band_pct = max(3 x mde_pct, 0.5 %)`, from that session's own A/A floor. No fixed `--band-pct`. The
   formula is recorded in `session.json` and `summary.json` (`band_formula`).
5. **Keep rule (non-inferiority, the amendment above).** `bloodhound verdict MAIN HELDOUT --rule noninferior`. Keep iff the
   combined verdict is `faster`, meaning: the main is `faster` past its band, and the held-out is not slower (`ci_hi` under
   `1 + its band`). Anything else is a revert: `same`, `slower`, `inconclusive` (`MainNotFaster`, `HeldOutInferior`), and every
   unjudged verdict. Secondaries are reported, not judged.
6. **Correctness gate.** Before any keep: `workload-a` passes on both sets (each capture's rows and top-3 match the reference),
   and the tests pass (`blood test`, `just test`).
7. **Iterations: 6, fixed.** Lanes in order: A, A, C, A, C, A. One change per iteration, recorded in the template below.
8. **No re-measures.** A registered comparison runs once. No larger N, no second session of the same pair, no best of several.
   The smoke test's A/A (N = 6, `scripts/test.d/selfopt.sh`) checks the harness and is not a registered comparison.
9. **Pinned harness.** `scripts/selfopt/HARNESS.sha256` pins the harness files (`scripts/selfopt/*`, except itself;
   `scripts/pinned-bloodhound`; `scripts/pinned-bloodhound.rev`) and the frozen set's MANIFEST (the content-sha). Every measure
   script runs `harness --check` first, which re-hashes the shared set, and refuses on any difference. An iteration branch that
   changes the harness is rejected.
10. **Frozen inputs.** Content-sha `44eda1f754014131e8708314ed04a20c4d542e5e5fc1941d53b59c1eed0026e9`. The same seven inputs as
    v2 item 11 (names, targets, args and unwinds), captured once under harness3. The v2 captures were lost with their worktree,
    so these are new bytes. Main: `rfx-mixed`, `rfx-threads`, `bfx-mixed`, `rfx-nofp-cfi`. Held-out: `ho-rfx-threads`,
    `ho-bfx-hot`, `ho-bfx-hot-cfi`. Lane C: main target `rfx hot 300`, held-out target `bfx hot 300`.
11. **Calibration (registered, after this commit).** One A/A run of each lane, base against base, with `BASE` the pinned observer
    (`6ad96b4`) copied to two paths (byte-identical; the paths differ, so bench does not take the identical-code path):
    `measure-a BASE BASE 30` and `measure-c BASE BASE 10`. Each verdict must be `same` or `inconclusive`, never `faster` or
    `slower`. If one is `faster` or `slower`, stop and report blocked.
12. **Iteration log.** Each iteration is written in the template in "Iterations (v3)" before its sessions are read: the change
    (commit), gate, N, the correctness gate, the main and held-out sessions (ratio, CI, band, noise floor, verdict, reason,
    session path), the combined verdict and `keep`, then the decision.

## Protocol v2 (pre-registration)

Superseded by v3 where they differ (the band, the held-out rule, the observer and the harness pin). Kept as the record of v2 and its void iterations.


Written before the first v2 measurement. The calibration and the one re-check below are the first runs under it. The
harness probes (three N=6 runs of `measure-a` and `measure-c` against a byte-different copy of the observer, and two
`bench --plain` runs of the held-out target's wall spread) were run while the harness was being written; no verdict
from them was used, and the one choice they informed (the lane C held-out target) is recorded in item 11. A change to
any item is a new protocol with its own pre-registration; it is not a retry.

1. **Gate, lane A: `target_wall_ns` of `workload-a BIN main`.** This is the wall of the analysis (`seal`, then the
   queries, on four captures): the time a user waits for. It is the metric v1 showed to be steady: with the workload
   pinned to one CPU it spread about 0.5% across identical runs (`counter.instructions` carried a 1 to 3% bias between
   identical sides). `counter.task_clock_ns` counts CPU time, so a change that trades parallel work for serial work can
   look faster on it. `counter.cycles` is the alternative for a host whose wall is noisy; it is not used here.
2. **Gate, lane C: `target_wall_ns` of the observed run `BIN run -- taskset -c 2 rfx hot 300`.** The bare target cancels
   between the two sides, so the gate is what bloodhound adds to the traced program: the traced rfx's wall plus
   bloodhound's own setup and seal. bench gates on the wall of the command it observes, which is `BIN run`, so the
   traced target's own wall (its `target_wall_ns` in the inner run's metrics) is context, not the gate. Setup and seal
   are bloodhound's cost too, so they stay in the gate.
3. **Instructions are secondary.** `counter.instructions` is reported in every session as a descriptive secondary and
   never gates. bench refuses it as a gate.
4. **Size and rounds, fixed.** Lane A: N = 30 ABBA rounds and N = 30 A/A rounds per session. Lane C: N = 10 and N = 10.
   Warmup 1. Only the target is pinned (`taskset -c 2` around the target, not around the observer). The observer is
   the pinned base binary, the same for both sides.
5. **Two sessions per iteration, one decision.** A main session and a held-out session, then
   `bloodhound verdict MAIN HELDOUT`. Lane A's main is `workload-a BIN main` and its held-out is `workload-a BIN heldout`:
   the same code paths on other data. Lane C's main target is `rfx hot 300`; its held-out target is `bfx hot 300`, another
   traced program.
6. **Iteration count: 6, fixed.** The lanes, in order: A, A, C, A, C, A. One change per iteration.
7. **Keep rule.** Keep a change only when the correctness gate passes (`workload-a` on both sets, and the tests) and
   `bloodhound verdict` gives `faster`: both sessions faster on the gate, each interval wholly below 1 past the 2% band,
   and the point estimate further from 1 than the session's noise floor (`mde_pct`; a closer one is `BelowNoiseFloor`).
   Anything else is a revert: `same`, `slower`, `HeldOutDisagrees`, and every `inconclusive`. Secondaries are reported,
   not judged.
8. **No re-measures.** A session runs once, as registered. No larger N, no second session of the same pair, no best of
   several. The calibration and the re-check are registered runs, not retries.
9. **Pinned harness.** `scripts/selfopt/HARNESS.sha256` lists the harness files (`scripts/selfopt/*`, except itself,
   `scripts/pinned-bloodhound` and `scripts/pinned-bloodhound.rev`) and the frozen inputs' manifest, whose per-input
   sha256s it covers. Every measure script runs `scripts/selfopt/harness --check` first and refuses on any difference, a
   file added or removed. The loop orchestrator rejects an iteration branch that touches these files.
10. **Observer.** `scripts/pinned-bloodhound.rev` is `70363f7f1e5184393ee3aef29f062a2b52f57073`, the base of this piece. It
    has the protocol v2 tooling (`bench --abba` sessions, `bloodhound verdict`, the bench lock, `--binary` and `--input`
    fingerprints).
11. **Inputs, pinned.** Main set (`inputs.json`, `set: main`): `rfx-mixed` (`rfx mixed`), `rfx-threads` (`rfx threads 8 20000`),
    `bfx-mixed` (`bfx mixed`), `rfx-nofp-cfi` (`rfx-nofp mixed`, unwound with cfi). Held-out set (`set: heldout`):
    `ho-rfx-threads` (`rfx threads 4 6000`), `ho-bfx-hot` (`bfx hot 100`), `ho-bfx-hot-cfi` (`bfx hot 100`, cfi). Each
    input's sha256 is in `inputs.json`; each session records them (`--input`). The lane C held-out target `bfx hot 300` was
    chosen over `rfx threads 4 2000` because the latter's bare wall is 4.6 ms: its probe spread was far too wide to
    judge. Both probes were before this section was written; the choice was made on the wall spread alone.

**Calibration (registered, run once each, base against base):** `measure-a BASE BASE 30` twice and `measure-c BASE BASE 10`
twice. The two sides are byte-identical copies of the same build. Their argv differs (each side names its own copy's path),
so bench does not take the identical-code path: the A/B rounds run, and the A/A block gives the noise floor. This is the
judged A/A the calibration needs. Each verdict must be `same` or `inconclusive`, never `faster` or `slower`.
(The identical-code path is not used by the harness. The scripts' test found it not taken for this reason; see tooling
item 38.)

**Re-check (registered, run once; superseded by the amendment below):** iteration 2's kept change, commit `ca1497a` (`fn_totals` passes the tree as a read
borrow instead of a clone per node), against its parent `ee68c65`. Both are built with `scripts/selfopt/build`, then
`measure-a` runs once, between them, with N = 30 on both sets. If the v2 verdict is not `faster`, that is reported. The
change is not reverted automatically: the report decides.

**Amendment (2026-12-26, committed before any run of the comparison below).** The re-check above is replaced by one
pre-registered comparison. Reason: the v1 pair cannot read the v2 captures (tooling item 40). The v2 captures carry a counters
table (`capture/counters.bin`, sealed to `tables/counters.arrow`) that the `ee68c65` build does not read, so every workload
fails to seal under it. The observer stays `70363f7` (item 10), so nothing else changes.

- **BASE'** = `70363f7` with only iteration 2's change reverted: `pkg/cli/drill_read.blood`, `fn_totals`, the two calls
  `Tree.function_id(t, …)` put back as `Tree.function_id(t.clone(), …)`. The exact diff from `70363f7` (made in the scratch
  worktree `out/selfopt/base-prime`, not committed to the branch):

```diff
diff --git a/pkg/cli/drill_read.blood b/pkg/cli/drill_read.blood
index 8a3ab81..e1cdbad 100644
--- a/pkg/cli/drill_read.blood
+++ b/pkg/cli/drill_read.blood
@@ -350,13 +350,13 @@ pub fn fn_totals(t: Tree) -> Vec<FnTotals> {
     }
     let n = t.parent.len()
     for i in 1u64..n {
-        let fid = Tree.function_id(t, i)
+        let fid = Tree.function_id(t.clone(), i)
         if fid < nf {
             let row = out[fid].clone()
             let outermost = true
             let up = t.parent[i]
             while up != 0u64 {
-                if Tree.function_id(t, up) == fid { outermost = false }
+                if Tree.function_id(t.clone(), up) == fid { outermost = false }
                 up = t.parent[up]
             }
             let on = if outermost { row.total_on + t.sub_on[i] } else { row.total_on }
```

- **CAND** = `70363f7`, unchanged.
- **Run:** `scripts/selfopt/measure-a BASE' CAND` once, N = 30 on both sets, under the lane A protocol and the keep rule of
  item 7. BASE' is built with `scripts/selfopt/build` in the scratch worktree; CAND with `scripts/selfopt/build BIN 70363f7`.
- **Reading.** `faster` on the combined verdict means the v1 change holds under v2. Any other verdict is reported as it
  comes. The change is not reverted automatically: the report decides. There is no re-run, whatever the verdict.

## Harness v2

Superseded for the frozen inputs and the observer: see "Shared state (harness3)". `SELFOPT_INPUT` and `out/selfopt/input` below are v2's and no longer exist.

```sh
nix develop -c scripts/selfopt/inputs                          # once: the main and held-out inputs (then verifies them)
nix develop -c scripts/selfopt/harness --check                 # the harness pin (HARNESS.sha256)
nix develop -c scripts/selfopt/build out/selfopt/cand/bloodhound            # a candidate: the working tree
nix develop -c scripts/selfopt/build out/selfopt/base/bloodhound <commit>   # or any commit (a scratch worktree)
nix develop -c scripts/selfopt/workload-a out/selfopt/cand/bloodhound main      # correctness: exit 1 on a mismatch
nix develop -c scripts/selfopt/workload-a out/selfopt/cand/bloodhound heldout
nix develop -c scripts/selfopt/measure-a out/selfopt/base/bloodhound out/selfopt/cand/bloodhound 30   # lane A verdict
nix develop -c scripts/selfopt/measure-c out/selfopt/base/bloodhound out/selfopt/cand/bloodhound 10   # lane C verdict
nix develop -c bash scripts/test.d/selfopt.sh                  # the harness's smoke test
```

- `measure-a BASE CAND [N]` and `measure-c BASE CAND [N]` run the two sessions (main, held-out) and then
  `bloodhound verdict`. Each prints one JSON line: `lane`, `gate`, `base_median`, `cand_median` (ns, the main session's
  gate), `ratio`, `ci_lo`, `ci_hi` (main), `noise_floor_pct` (main, the A/A block's `mde_pct`), `threshold_pct`,
  `verdict` `{main, heldout, combined}`, `reason` (when not ``), `heldout` `{ratio, ci_lo, ci_hi, noise_floor_pct,
  reason}`, `secondary` (`counter.instructions` for each session, descriptive), `sessions`, `keep` (true only for
  `combined` = `faster`). Lane C adds `context`: the bare target's wall, each side's overhead over it, and each side's
  inner target wall. A refused session (a target that exits non-zero, or a bench that wrote no finished session) prints
  `{verdict: "refused", refused: true, reason}` and exits 1.
- `measure-a` runs `workload-a` on the main set and on the held-out set. `measure-c` runs `BIN run -- taskset -c 2 rfx hot 300`
  (main) and `BIN run -- taskset -c 2 bfx hot 300` (held-out), with the bare target for context.
- `workload-a BIN [main|heldout]` is the correctness gate (the reference is the observer's own seal of each capture).
- `scripts/selfopt/harness --write` writes `HARNESS.sha256`. Run it only after a reviewed change to the harness, and
  not on an iteration branch. The frozen-inputs line is machine-specific (each host's captures differ): a host that makes
  its own inputs writes it with the same review, and the checked-in line is this machine's.
- `SELFOPT_INPUT=<absolute dir>` shares one set of frozen inputs between worktrees; the harness pin then names that
  manifest. `SELFOPT_CPU=N` pins the target to CPU N (default 2 on three or more CPUs).
- The lane C context's bare target and the held-out target run under the same pin as the sessions' targets.

## Calibration and re-check (v2)

Results are filled in from the registered runs listed in the protocol. Nothing here is a verdict on a change.

### Calibration (v2)

Four registered runs, base against base (`out/selfopt/calib/`, observer `70363f7`). Each side is a byte-identical copy, and
the verdict of every run is `same`. `identical` is false in all four (the argv names each copy), so each run was judged.

| run | lane | gate ratio, 95% CI (main) | noise floor, main | held-out ratio, 95% CI | noise floor, held-out | combined |
|---|---|---|---|---|---|---|
| A1 | A (N=30) | 1.002 [1.000, 1.004] | 0.2% | 1.005 [1.001, 1.008] | 0.3% | `same` |
| A2 | A (N=30) | 1.001 [0.999, 1.003] | 0.3% | 1.005 [1.002, 1.007] | 0.5% | `same` |
| C1 | C (N=10) | 1.000 [0.999, 1.001] | 0.1% | 1.000 [0.999, 1.000] | 0.1% | `same` |
| C2 | C (N=10) | 1.000 [0.999, 1.001] | 0.1% | 1.000 [0.999, 1.001] | 0.1% | `same` |

- **Noise floors (the minimum detectable effects of this setup):** lane A about 0.2 to 0.5%, lane C about 0.1%. The
  practical band is 2% (`threshold_pct`), which is wider than either floor, so the band decides, not the floor: an
  effect under 2% cannot be `faster` on this setup, however precise the interval.
- **Bias:** lane A's held-out intervals sit a little above 1 (up to 1.008) with the same build on both sides. That is a
  sub-1% offset between the two sides, under the 2% band. It is recorded, not tuned.
- Lane C's context, not judged: the bare target 2556 to 2559 ms; the observed run's overhead 2.0 to 2.1% over bare on both
  sides; the traced target's own wall 2571 ms on both sides.
- The calibration passes the requirement: no run gives `faster` or `slower`.

### Re-check: iteration 2 (`ee68c65` against `ca1497a`) under v2

**Not run: blocked before the measurement.** The registered pair cannot read the frozen v2 inputs, so the correctness gate
failed for both builds and `measure-a` refused (no session, no verdict was read).

- `scripts/selfopt/build` built both commits (3668 FUNC symbols, 18321 inlined subroutines, 8075 line rows for `ee68c65`).
- `workload-a` on each build and set: all seven inputs fail. `seal` reports `this capture cannot be sealed: sealing ... failed
  for 1 table(s)`. The old build writes seven tables (`events`, `frames`, `functions`, `samples`, `spans`, `stacks`,
  `threads`) and not `counters`, which the v2 captures carry as `counters.bin` (written by the `70363f7` observer).
- The counters format came after `ee68c65`: 23 commits separate it from `70363f7` (among them `9eafae4`, `perf: group the
  PMU pair, keep raw and mux per counter`, and `8358b06`, `fingerprint ... (manifest meta v2)`).

The change itself is two lines in `pkg/cli/drill_read.blood`, so its effect is not in question here; what is missing is a
before-build that reads the captures. Two ways to get one, neither taken:

- **(a) A substitute pair on the v2 base:** `70363f7` against `70363f7` with the two lines of `fn_totals` reverted (the same code
  otherwise, so the change is isolated). This is a different comparison from the one registered, so it needs its own
  pre-registration and your approval.
- **(b) Recapture the inputs with an observer at `ee68c65`:** this changes the pinned observer, which the protocol does not allow.

The v1 keep is therefore unchecked under v2. Nothing was reverted: the report decides.

### Re-check (amendment, run once): iteration 2's change, BASE' against CAND, under v2

Run once, as registered by the 2026-12-26 amendment, N = 30 on both sets. Artefacts: `out/selfopt/measure-a-amendment.json`,
sessions under `out/selfopt/measure-a/20261227T025051/`. No re-run.

- Gate (`target_wall_ns`), main: ratio 0.865 [0.863, 0.867], noise floor 0.3%, verdict `faster`
  (base median 223.0 ms, CAND 192.8 ms).
- Gate, held-out: ratio 0.999 [0.997, 1], noise floor 0.1%, verdict `same`.
- Combined (`bloodhound verdict`): `inconclusive` (`HeldOutDisagrees`). `keep`: false.
- Secondary (descriptive): `counter.instructions` main ratio 0.674 (`faster`), held-out 0.985 (`same`).
- Result: the v1 change is **not** confirmed under v2. The main workload is faster by about 13.5%, which is well outside the
  noise floor, but the held-out set does not agree (within 0.1% of 1). Under the keep rule this is a revert. Per the amendment,
  the change is not reverted automatically: the report decides. Nothing was committed to the branch for BASE'.
- Reading (not a judgment): the held-out inputs (`rfx threads 4 6000`, `bfx hot 100`, and the cfi capture of `bfx hot`) may not
  exercise `fn_totals` on a large tree, so the change's effect is visible only on the main inputs. This is a hypothesis; it
  has not been checked.

## Iterations (v2)

No iteration has run under v2 or v3 yet. v2-1 to v2-5 are void and v2-6 was cancelled (see "Void and cancelled iterations (v2)"). The six are fixed by the protocol: lanes A, A, C, A, C, A, one change each. Every
iteration is recorded here, kept or reverted, and written before its sessions are read.

```
### Iteration K: <lane A|C>, <kept|reverted>
- Pre-registration: the change (commit), the gate, N, the main workload, the held-out workload, the correctness gate.
- Finding: <what bloodhound showed: command, trimmed output, stack_id or function_id>
- Change: <one change; files; commit>
- Correctness gate: <workload-a main and heldout; the tests; their results>
- Main session: ratio, 95% CI [ci_lo, ci_hi], noise floor (mde_pct), verdict (reason), session path
- Held-out session: ratio, 95% CI, noise floor, verdict (reason), session path
- Combined (bloodhound verdict): faster | slower | same | inconclusive (reason)
- Secondary (descriptive): counter.instructions (main, held-out), task-clock, target wall, page faults, maxrss
- Decision: kept only when the combined verdict is faster; otherwise reverted, and why
- Tooling feedback: <where bloodhound's output was wrong, missing or hard to act on>
```
## Calibration under v3 (registered, run once each after `e9f3fcd`)

Base against base: `BASE` is the pinned observer `6ad96b4`, copied to two paths (byte-identical, so bench takes the A/B path, as
in v2). Artefacts (gitignored, per worktree): `out/selfopt/measure-a/20261227T033330/` and `out/selfopt/measure-c/20261227T033422/`.

| run | lane | gate ratio, 95% CI (main) | band, main (noise floor) | held-out ratio, 95% CI | band, held-out (bound) | main | held-out | combined | keep |
|---|---|---|---|---|---|---|---|---|---|
| A-1 | A (N=30) | 1.000 [0.998, 1.003] | 1.2% (0.4%) | 1.005 [1.002, 1.007] | 1.8% (0.6%; bound 1.018) | `same` | `same` | `inconclusive` (MainNotFaster) | false |
| C-1 | C (N=10) | 1.001 [1.000, 1.001] | 0.5% (0.1%) | 1.000 [1.000, 1.000] | 0.5% (0.1%; bound 1.005) | `same` | `same` | `inconclusive` (MainNotFaster) | false |

- **Result: passes.** No verdict is `faster` or `slower`, so nothing is blocked. The combined verdict of an A/A is
  `inconclusive` (`MainNotFaster`), not `same`: the non-inferiority combination never returns `same`. An A/A is "not faster and
  not slower", and it is kept false.
- **Noise.** Lane A's floor is 0.4% on this run (0.2 to 0.3% in v2), so its band is 1.2%. Its held-out ratio sits at 1.005, as
  in v2: a sub-1% offset between identical sides, under the band. It is recorded, not tuned.
- **Lane C context (not judged):** the bare target 2556 ms; each side's overhead over it 2.09% (base) and 2.11% (candidate); the
  traced target's own wall 2572 and 2570 ms.
- **The v2 A/A results under v3's band** (re-evaluated by hand from the table in "Calibration and re-check (v2)", since the v2
  sessions were lost; the table is rounded to 0.1%). Band = max(3 x mde, 0.5%):
  - A1: main band 0.6%, CI [1.000, 1.004] inside [0.994, 1.006]: `same`. Held-out band 0.9%, [1.001, 1.008] inside [0.991, 1.009]: `same`.
  - A2: main band 0.9%, [0.999, 1.003] inside [0.991, 1.009]: `same`. Held-out band 1.5%, [1.002, 1.007]: `same`.
  - C1 and C2: main band 0.5%, [0.999, 1.001] inside [0.995, 1.005]: `same`. Held-out [0.999, 1.000] and [0.999, 1.001]: `same`.
  - **All still `same` under v3.** The v2 calibration stands.

## Iterations (v3)

No iteration has run under v3 yet. The six are fixed: lanes A, A, C, A, C, A, one change each. Each is written here before its
sessions are read:

```
### Iteration K: <lane A|C>, <kept|reverted>
- Pre-registration: the change (commit), the gate, N, the main workload, the held-out workload, the correctness gate.
- Finding: <what bloodhound showed: command, trimmed output, stack_id or function_id>
- Change: <one change; files; commit>
- Correctness gate: <workload-a main and heldout; blood test; just test; their results>
- Main session: ratio, 95% CI [ci_lo, ci_hi], band (noise floor), verdict (reason), session path
- Held-out session: ratio, 95% CI, bound (band), verdict (reason), session path
- Combined (bloodhound verdict --rule noninferior): faster | slower | inconclusive (reason); keep
- Secondary (descriptive): counter.instructions (main, held-out), task-clock, target wall, page faults, maxrss
- Decision: kept only when keep is true; otherwise reverted, and why
- Tooling feedback: <where bloodhound's output was wrong, missing or hard to act on>
```

## Protocol v1 iterations (superseded)

The v1 protocol is superseded by v2 above. Its setup sections (1 to 7) and its four iterations are kept as they were, with
the v2 verdict each would have given where that is known. Read them as the record, not as the current harness: the
observer pin (`8d424e0`), the frozen inputs (four, no held-out set), `measure-a` and `measure-c` are v1 and have changed.
The v1 rules: the verdict on `counter.instructions` with a `task-clock` fallback, one re-measure at a larger N, and
gating `measure-c` on the whole observed run with the observer pinned (tooling item 24). None of these is v2.

### How to run it (v1)

```sh
nix develop -c scripts/selfopt/inputs                       # once: the frozen inputs (then: verifies their sha256s)
nix develop -c scripts/selfopt/build out/selfopt/cand/bloodhound            # a candidate: the working tree
nix develop -c scripts/selfopt/build out/selfopt/base/bloodhound <commit>   # or any commit (scratch worktree)
nix develop -c scripts/selfopt/workload-a out/selfopt/cand/bloodhound       # correctness first: exit 1 on any mismatch
nix develop -c scripts/selfopt/measure-a out/selfopt/base/bloodhound out/selfopt/cand/bloodhound 30   # lane A verdict
nix develop -c scripts/selfopt/measure-c out/selfopt/base/bloodhound out/selfopt/cand/bloodhound 10   # lane C verdict
nix develop -c bash scripts/test.d/selfopt.sh                # the harness's own smoke test (about 10 s)
```

`SELFOPT_INPUT=<absolute dir>` shares one set of frozen inputs between worktrees. Without it, each checkout makes its
own captures and its own reference, and their numbers are not comparable. Set it to the same directory in every worktree
that runs the loop. `SELFOPT_CPU=N` pins the measured work to CPU N (default 2 on a host with three or more CPUs).
`SELFOPT_KEEP=1` keeps workload A's scratch runs.

### 1. The profiling build

`scripts/selfopt/build BIN_OUT [COMMIT]` builds `bloodhound.main --release --symbols` (the working tree, or a commit in a
scratch worktree that is removed afterwards). It never builds `--dev`. It then checks the result, and exits 1 if it fails:
a `.symtab` with FUNC symbols, DWARF line rows for bloodhound's `.blood` sources, and `DW_TAG_inlined_subroutine` entries.

Measured at the base (`8d424e0`): 3668 FUNC symbols, 18321 inlined subroutines, 8075 line-table rows naming `.blood`
sources. Blood's `--release` does not print its optimization level, so optimized code is inferred from the inlined
subroutines (a `-O0` build has none), not read from the flags. Blood has no `--opt` default to point at, so this is recorded as a finding (below), not
worked around.

### 2. The observer

`scripts/pinned-bloodhound.rev` is `8d424e0a4838348a5798c990ac8649a2e91c11af`, the base. Its release build is made by
`scripts/pinned-bloodhound` (about 10 s cold) and is the binary that observes every measured run. The observer is the
base, not the candidate: a candidate that changes the capture side cannot change how it is observed.

### 3. Frozen inputs

`scripts/selfopt/inputs` makes them once, with the pinned observer and `run --keep-raw`, under
`out/selfopt/input/` (or `SELFOPT_INPUT`). The target binaries are copied to `bin/` so that `seal` resolves them. Every
sha256 is in `inputs.json`; `--check` (run by every workload and measurement) fails if one changes. `reference.json` is
the observer's own re-seal of each capture: the row counts of its manifest and its top-3 functions.

| name | target (bin/) | unwind | args | target sha256 | capture sha256 |
|---|---|---|---|---|---|
| `rfx-mixed` | `rfx` | fp | `mixed` | `6798d1feac0eda00dca79e38f1619373a2412419a4339a37867f7b1865c23296` | `84214c7905d58c7e59c2235d7009ecfda15c4a3255c5234a9171c83d6fd7c830` |
| `rfx-threads` | `rfx` | fp | `threads 8 20000` | (as rfx-mixed) | `41a9a41334c57d5043db442c4b84ef5e77e0b25aa0a023100683634b5ad8bac9` |
| `bfx-mixed` | `bfx` | fp | `mixed` | `255927448cd8a52d590f3756649cd5dab22d61f28b2b9363010b5e988e1b2fd8` | `c938ada07feaea7c60b52a4c45ef96ef22aecbb807e55399421330d9e39ed66c` |
| `rfx-nofp-cfi` | `rfx-nofp` | cfi | `mixed` | `28074a4f7d6a3f1c481b26d755139432f393baf82262d041f70f5b68e3e131ea` | `b6d012a7d7ef04588ac4159f17419a9102e1bfb47326c86d46095a5b26633232` |

- `rfx-nofp` is the same crate built with `RUSTFLAGS="-C force-frame-pointers=no"` (the fixture's `.cargo/config.toml`
  forces frame pointers; the env var overrides it). In its `hot_spin` the prologue has no `push %rbp`; the default build
  has one.
- The capture hash is a tree hash of the `capture/` files (sorted relative paths and their sha256s).
- The observer binary's sha256 is `8cf23a0e5d30260ec18e11c5a7ff70f4e8100b0d258a4a4bc7f282d4d5c0e7d4`.
- `rfx mixed` takes about 1 s, not the 10 s the brief suggested. The fixture has no duration argument, so it is used as is.
- Captures are per machine: `out/` is ignored by git. A checkout that makes its own inputs gets its own hashes and its own
  reference; the table above is this machine's.

Reference (the base's seal of each capture): `rfx-mixed` top-3 `rfx::hot_spin`, `rfx::warm_spin`, `rfx::cold_spin`, 916
samples, 60 events, 9 spans; `rfx-threads` top-3 `__syscall_cancel_arch`, `__write`, 53 samples; `bfx-mixed` top-3
`bfx.spin`, `bfx.buffered_writes_<hash>`, `__write`, 919 samples; `rfx-nofp-cfi` top-3 `rfx::hot_spin`, `rfx::warm_spin`,
`rfx::cold_spin`, 905 samples. The full row counts for every table are in `reference.json`.

### 4. Workload A (analysis side, lane A)

`scripts/selfopt/workload-a BIN` runs nothing else. For each frozen capture it runs `BIN seal` into a scratch directory,
then on the sealed run: `top`, `top --kind off_cpu`, `explain` (the top on-CPU stack), `hot-path`, `hist ... target
--kind phase`, `report`. Each command must exit 0. One `jq` per input then checks that every output parses, that the
table row counts equal the reference, and that the top-3 functions equal the reference. Any mismatch exits 1 and names
it. This is the correctness gate: a wrong optimization fails here, before any speed is judged.

It takes about 0.28 s per run (28 bloodhound processes, about 9 `jq` calls). Fewer processes is deliberate: each adds
noise to the instruction count (see the calibration).

**Allocations.** Measured on the perf tier, with no privilege: `minflt` and `counter.page_faults` (page faults),
`maxrss_kb` (peak resident set), and the profile of the malloc/free family. The baseline has `_int_malloc` 3.0%,
`__libc_malloc` 1.6%, `_int_free_create_chunk` 1.6%, `_int_free_merge_chunk` 1.6% of on-CPU self time, with
`std.rt.str_alloc` 2.0% self and 9.0% total. Exact allocator call counts need `--probe malloc`, an eBPF uprobe, so they
need the VM (`scripts/vm-run`). That was not run here. The gap: no counted allocation totals on the perf tier, and no
command ranks the `page_fault` events that `run --fault-stacks` records (rfx mixed with `--fault-stacks` writes 5549 rows to `events.arrow`, its page-fault events among them).

### 5. Lane A's verdict: `measure-a`

`scripts/selfopt/measure-a BASE CAND [N=30]` copies both binaries into `out/selfopt/measure/<stamp>/`, verifies the inputs,
and runs `bench --abba --runs N --warmup 1` of `workload-a BASE` against `workload-a CAND` (A B, B A, ...). It then
diffs the two sets on `counter.instructions`. A run that exits non-zero is refused (the bench records the exit status
and still counts the run, so the script checks it). It prints one JSON line:

`{metric, base_median, cand_median, ratio, ci_lo, ci_hi, verdict, reason?, refused?, primary, fallback, secondary}`

The verdict rests on the first of `counter.instructions` (primary), `counter.task_clock_ns`, `target_wall_ns` whose verdict
is decisive (`better`, `worse` or `same`). `metric` names it and `fallback` is true when it is not the primary. If none is
decisive, the primary's inconclusive verdict is printed with its reason. `secondary` carries the verdicts of instructions,
task-clock, target wall, `maxrss_kb`, `minflt` and `counter.page_faults`.

**Why the fallback.** Instruction counts from the observer are noisy at this size (see Calibration). Task-clock is not.
The rule is written before any iteration, so the metric is not chosen after seeing the result.

### Calibration

Base against itself (the same binary on both sides), with the final harness: N=30 ABBA, pinned to CPU 2, after the
`workload-a` process count was cut:

| run | primary (instructions) | decisive metric | ratio | 95% CI | verdict |
|---|---|---|---|---|---|
| 1 | 1.007, [0.953, 1.033], `Noisy` | `counter.task_clock_ns` | 1.000 | [0.998, 1.002] | `same` |
| 2 | 0.985, [0.932, 0.992], `Noisy` | `counter.task_clock_ns` | 1.002 | [1.000, 1.005] | `same` |

Both are `same` or `inconclusive` as required. Run 2's instruction interval excludes 1, but the judge marks it `Noisy`
(dispersed pairs), so it is not decisive.

Earlier steps, for the record (base against base):

| setup | instructions ratio, 95% CI, verdict |
|---|---|
| N=6, first workload (about 40 processes, `sha256` of the binaries on every run) | 1.011, [0.917, 1.115], `OverlappingCi` |
| N=10, unpinned, about 40 processes, no input check | 1.052, [0.988, 1.084] (`OverlappingCi`); 1.027, [0.934, 1.097] (`Noisy`) |
| N=10, unpinned, 28 bloodhound + 9 jq processes | 1.019, [0.986, 1.046] (`OverlappingCi`); 1.003, [0.926, 1.087] (`Noisy`) |
| N=20, pinned | 1.016, [0.958, 1.058]; 1.028, [0.957, 1.078] (both `Noisy`) |

What was learned, and what was done:

- **The workload had too many processes.** `top` alone varies by about ±15% in instructions across runs, a bare `jq`
  by about ±10%: process start-up and exec dominate those counts. The fix was to verify the inputs once per measurement
  (not in every workload run: hashing 15 MB of binaries is not bloodhound's work) and to make one `jq` call per input.
  Wall time pinned to one CPU became steady (about 0.5% spread across runs; unpinned, about 2%).
- **Instruction counts carry a bias of 1 to 3% between sides with the same binary**, in every ABBA calibration, while
  the wall times agree (ratio 1.000). The observer's counters are opened together and multiplexed (`pkg/perf` says
  "multiplexed; scaled"), so the scaled values depend on which events held the PMU. Report it; do not tune around it.
- **Address randomization** changed one `seal`'s instructions from ±5% to ±2% and its wall from about 90 to 39 ms. The devshell
  already runs with `ADDR_NO_RANDOMIZE` (personality `0x40000`), so measurements there are unaffected. `measure-a` does not
  add `setarch -R` itself.
- **The judge's decision for a real change:** a wrapper that adds 150 KB of `sha256sum` per call (about 28 extra
  processes) gives instructions 1.289, [1.172, 1.360], `worse`, with task-clock and page faults also `worse`. A wrong
  candidate (a wrapper that drops the first row of every `top`) is refused and exits 1. The effect size at which the
  verdict flips is not measured: a change of a few per cent is expected to be inconclusive at N=30.

A `measure-a` at N=30 took well under a minute here (not timed precisely).

### 6. Lane C's verdict: `measure-c`

`scripts/selfopt/measure-c BASE CAND [N=10]` runs `bench --plain --abba --runs N` of `BIN run --quiet -- rfx hot 300` for
BASE and CAND (interleaved), and `bench --plain --runs N` of bare `rfx hot 300` for context. The metric is `wall_ns`: the
wall from before the spawn to the target's exit and bloodhound's seal. The bare target cancels in the difference between
the two sides. The context (not judged) has the bare wall, each side's overhead over it, and the target's own wall
(`target_wall_ns` from each inner run's `metrics.json`). The verdict line is `{metric, base_median, cand_median, ratio,
ci_lo, ci_hi, verdict, reason?, context}`.

Calibration, base against base, N=10: run 1 ratio 1.000, [0.963, 1.001], `OverlappingCi` (inconclusive); run 2 ratio 1.000,
[0.999, 1.001], `same`. Current overhead at the base: the bare `rfx hot 300` wall is 2559 ms; the observed run adds 12.1%
(setup and the seal are in the wall); the target's own wall is 2646 ms, 3.4% over bare.

### 7. Baseline

Lane A (`scripts/selfopt/workload-a`), observed by the pinned observer: `bench --runs 10 --warmup 1 --hz 999 -- taskset -c 2
workload-a BASE`, saved in `out/selfopt/baseline/`. Medians over the ten runs: wall 238 ms, task-clock 220 ms,
instructions 1.82 G, `maxrss_kb` 47 MB, `minflt` 33958.

Set-wide profile (median over the 10 runs, from `set.json`'s per-run shares; `out/selfopt/baseline/top-set.json`). A single
run has about 120 on-CPU samples, so one row at 0.8% is one sample. The set-wide median is the one to act on:

| function | self % (median) | total % (median) |
|---|---|---|
| `__memcpy_avx512_unaligned_erms` | 7.11 | 7.11 |
| `bh_dwarf.read_fn` (pkg/dwarf/unit.blood) | 6.58 | 11.99 |
| `bh_dwarf.fixed` (pkg/dwarf/reader.blood) | 3.77 | 4.15 |
| `bh_dwarf.UnitCode.find_fn` | 3.09 | 3.09 |
| `_int_malloc` | 3.00 | 3.00 |
| `std.rt.str_free_link` (pkg/cli/drill_read.blood) | 2.37 | 2.37 |
| `_dl_relocate_object_no_relro` (process start-up) | 2.30 | 4.57 |
| `std.rt.str_alloc` (pkg/cli/drill_read.blood) | 2.00 | 8.99 |
| `_int_free_create_chunk` | 1.59 | 1.59 |
| `__libc_malloc` | 1.57 | 1.57 |
| `_int_free_merge_chunk` | 1.56 | 3.83 |
| `bh_dwarf.byte_at` | 1.53 | 1.53 |
| `bh_dwarf.cstr_end` | 1.49 | 1.49 |

Single-run views, from `top`, `hot-path`, `explain` and `top --kind off_cpu` on the first run of that set (in
`out/selfopt/baseline/`):

- `hot-path` (min 80%): `_start` → `__libc_start_main` → `main` → `bloodhound.main` (96.7%) → `dispatch` → `seal_cmd` 75 of 116 samples
  (64.7% of its parent, below 80%, so the walk stops; `fanout` lists `top_cmd` 30 and the rest).
- `explain` of the top three stacks: the top stack is `std.rt.buf_resize_realloc` → `__libc_realloc` → `__memcpy`
  (0.8% self). The second is `bh_dwarf.read_ranges` → `ranges4` → `bh_dwarf.fixed`. The third is `bh_dwarf.Dwarf.ensure` →
  `parse_unit` → `read_fn` (1.6% total).
- Off-CPU: `check_read_timeout` (bash) at 211.6 ms of the 240 ms wall. This is not a bloodhound stall: `strace -f` shows
  the bash script blocked in `wait4`, waiting for its `seal` and `top` children. See the tooling feedback.

Lane C (`measure-c`'s target, observed by the pinned observer): `BASE run --quiet -- rfx hot 300`, observed with
`run --hz 999` (`out/selfopt/baseline/capture/`). On-CPU, the target's shares are `rfx::hot_spin` 69.4%, `rfx::warm_spin`
19.8%, `rfx::cold_spin` 9.9%. The inner bloodhound's on-CPU share is below the 0.05% that `top` rounds; the collector and
replay threads are almost always blocked. Off-CPU is dominated by `__blood_drop_t_Str_…` (2564 ms summed over the threads),
`__syscall_cancel_arch` (2260 ms), and `rfx::warm_spin` (663 ms). The last one is a CPU-bound target showing off-CPU time:
rfx was runnable but not running (preempted, likely by the inner's threads on the same CPU), and the off-CPU view does
not separate that from blocking. This is unresolved; see the feedback.

### Iterations (v1, as they were)

Each iteration is one change. A worker fills in one entry (template below), keeps the change only when the correctness
gate passes and the primary verdict is `better` with its secondaries not worse, and otherwise reverts it. The rule is the
same for every lane. Lane A's gate is `workload-a CAND` plus `measure-a BASE CAND 30`. Lane C's is `measure-c BASE CAND
10`, plus `workload-a CAND` to show nothing else broke.

### Iteration 1: lane A, reverted (`pkg/dwarf/unit.blood`, `parse_unit` reserves `fns`)

> **Under v2:** the gate is target_wall_ns. Its N=30 interval is 0.996 [0.995, 0.997] (\`same\`), so v2 would have said \`same\` (no held-out run was made, and the change was reverted anyway).

- Finding: `bloodhound top RUN --kind on_cpu -n 12` on one `run --hz 999 -- taskset -c 2 scripts/selfopt/workload-a out/selfopt/bin/base` (run `wa-20261227T000320-7d2d`, 137 on-CPU samples), trimmed:
  ```
  1  bh_dwarf.read_fn                       self 8.76%  unit.blood:97    function_id 39  stack_id 256
  2  __memcpy_avx512_unaligned_erms        self 6.57%  unit.blood:170   function_id 48  stack_id 60
  3  bh_dwarf.fixed                        self 4.38%  reader.blood:70  function_id 168 stack_id 258
  ```
  `explain RUN 60` (2 of the 9 memcpy samples): `bloodhound.main` → `dispatch` → `seal_cmd` → `reseal` (inlined) → `bh_symbolize.symbolize` → `symbolize_warm` → `resolve_module` → `Dwarf.lookup_many` → `locate_addr` → `locate_indexed` → `Dwarf.ensure` → `bh_dwarf.parse_unit` (unit.blood:170, `fns.push(fd)`) → `std.rt.buf_grow_val_slow` → `buf_resize_realloc` → `__libc_realloc` → `__memcpy`. So the memcpy is the per-unit `FnDie` array regrowing by doubling, not a general copy.
- Hypothesis and change: reserve the per-unit `fns` vector up front, `Vec.with_capacity<FnDie>(hint)` with hint = the unit's DIE bytes / 32, clamped to [16, 65536], so the array is not regrown while the unit parses. Output unchanged. Files: `pkg/dwarf/unit.blood` (+5/-1). Not committed: reverted, patch kept at `out/selfopt/rejected-iteration-1.patch` (ignored by git).
- Correctness gate: `blood check` ok; `BLOOD_NO_VERDICT_CACHE=1 blood test` 243 of 243 passed; candidate build 3668 FUNC symbols, 18321 inlined subroutines, 8075 line rows (same as base); `scripts/selfopt/workload-a` ok on the candidate for all four inputs; `scripts/test.d/cli.sh`, `trace.sh`, `drill.sh`, `reseal.sh` all exit 0 (`trace.sh` reported 7 of its 9 checks as cached verdicts).
- Metric: `counter.instructions` (primary), base median 1 873.6 M, cand median 1 859.5 M, ratio (cand/base) 0.992, 95% CI [0.952, 1.027], `inconclusive` (OverlappingCi). Fallback `counter.task_clock_ns`: base 214.58 ms, cand 213.97 ms, ratio 0.997, CI [0.996, 0.998], `same`. The judged verdict is `same`, from the fallback.
- Secondary: `target_wall_ns` 0.996 [0.995, 0.997] `same`; `minflt` 0.987 `same`; `counter.page_faults` 0.982 `better` (its CI is a single value, [0.982, 0.982]); `maxrss_kb` 1.000 `same`.
- Decision: **reverted.** The primary is inconclusive and the decisive fallback is `same`, so the rule says revert. The ratio is 0.3 to 0.8%, well under the noise of the instruction count (1 to 3% between identical sides), so it is not the promising case that would justify a larger N, and no re-run was made. Not checked: the candidate's own profile, so whether the 6.57% memcpy row fell is unmeasured. Note that stack 60 was 2 of the row's 9 memcpy samples, so the row's share is mostly from other callers this change does not touch.
- Tooling feedback:
  - Item 1 applies: one run has 137 on-CPU samples, so every row here is 1 to 9 samples; the rank of rows 2 and 3 is not stable enough to act on from one run.
  - New (17): `top` locations for runtime and std helpers are the innermost Blood call line, not the helper's definition. `std.rt.str_alloc`, `std.rt.str_pop_charge`, `std.rt.buf_free_bytes` and `__blood_retain_t_Str_…` all show `pkg/cli/drill_read.blood:359`, which reads as where they are defined.
  - New (18): `top` aggregates a function over all its stacks, but `explain` takes one stack_id and `top` does not list them. `__memcpy` (6.57% row) resolves to several stacks (stack 60 has 1.46% of 137), and only the one stack was seen. Request: `top --stacks FUNC` or `explain FUNC` listing its top stacks.
  - New (19): `scripts/test.d/trace.sh` runs `blood test` without `BLOOD_NO_VERDICT_CACHE=1`, so 7 of its 9 checks were cached verdicts from an earlier run. A passing gate can be a cached result. (Tooling, not bloodhound.)
  - New (20): `measure-a`'s `counter.page_faults` and `minflt` secondaries have a degenerate CI (`ci_lo == ci_hi`), so a `better` there rests on one ratio. Not judged, but it should not be read as a confidence interval.


### Iteration 2: lane A, kept (`pkg/cli/drill_read.blood`, `fn_totals` stops cloning the tree per node)

> **Under v2:** the main session's gate is 0.841 [0.839, 0.842] (\`faster\`), so the main verdict would have been \`faster\`. v2 keeps a change only on a held-out \`faster\` too; that session was not run in v1. The re-check below runs it on this change under v2.

- Finding: `bloodhound run --hz 999 --out out/selfopt/prof -- taskset -c 2 scripts/selfopt/workload-a out/selfopt/bin/base` (run `taskset-20261227T000716-216b`, 135 on-CPU samples), `report` `hot_functions` trimmed:
  ```
  __memcpy_avx512_unaligned_erms  self 8.148%  user_location pkg/cli/drill_read.blood:359  function_id 114  stack_id 162
  bh_dwarf.read_fn                self 6.667%  unit.blood:97                              function_id 38   stack_id 58
  bh_dwarf.fixed                  self 6.667%  reader.blood:70                            function_id 25   stack_id 51
  ```
  `explain RUN 162` (chain, root first): `_start` → `__libc_start_main` → `main` → `bloodhound.main` → `dispatch` → `bloodhound.top_cmd` → `bloodhound.fn_totals` (drill_read.blood:359) → `__blood_retain_t_Map_Str_f64` → `__blood_retain_t_Buf_Str` → `__memcpy`. The 8.1% row is 11 samples over several stacks; stack 162 alone is 1 sample (0.74%), so the row was read from its callers, not from this stack (tooling item 18). The `top` command's own loop is the hotspot: `top --kind on_cpu` and `top --kind function` both go through `fn_totals`.
- Hypothesis and change: `fn_totals` calls `Tree.function_id(t.clone(), i)` and `Tree.function_id(t.clone(), up)` for every node (and every ancestor, in the outermost walk). `Tree.function_id` takes `t: Tree` as a read parameter, so the clone is not needed; in Blood there is no refcount, so `.clone()` copies the seven `Vec`s, the `Map` and the name `Vec` of the whole tree each time, which is O(nodes × tree size) of memcpy. Change: pass `t` (the read borrow). Output unchanged. Files: `pkg/cli/drill_read.blood` (+2/-2); the same pattern in `commands.blood` (`Tree.function_name(t.clone(), fid)`, `Tree.user_at(t.clone(), node)` per function) is left for another iteration. Commit: this entry and the code in the same commit.
- Correctness gate: `blood check` ok; `BLOOD_NO_VERDICT_CACHE=1 blood test` 243 of 243 passed; candidate build 3669 FUNC symbols, 18320 inlined subroutines, 8075 line rows (base 3668, 18321, 8075); `scripts/selfopt/workload-a out/selfopt/bin/cand` ok on all four inputs (exit 0); `BLOOD_NO_VERDICT_CACHE=1 bash scripts/test.d/{cli,trace,drill,reseal}.sh` all exit 0 (trace.sh 9 of 9 executed). Output equality beyond the reference: each of rfx-mixed and bfx-mixed sealed with base and cand, then `top` (`--kind function --by self`, `--by total`, `--kind on_cpu`, `--kind off_cpu`, all rows) and `hot-path -n 50` compared with `cmp`: identical in all 10 pairs.
- Metric: `counter.instructions` (primary; `measure-a BASE CAND 30`, ABBA, pinned to CPU 2); base median 2 023.9 M, cand median 1 301.9 M; ratio 0.643; 95% CI [0.615, 0.670]; `better` (decisive, not the fallback).
- Secondary: `counter.task_clock_ns` 0.832 [0.831, 0.833] `better`; `target_wall_ns` 0.841 [0.839, 0.842] `better`; `maxrss_kb` 1.000 `same`; `minflt` 1.001 and `counter.page_faults` 1.001 are judged `worse`, with CIs of zero width ([1.001, 1.001]): about 30 more faults on 32 654. Not a material change; it is recorded here, not read as a regression (tooling item 22).
- Profile after (one run, `taskset-…` in `out/selfopt/prof-cand/`, 108 on-CPU samples against 135): `__memcpy_avx512_unaligned_erms` 3.70% (was 8.15%). One run; it supports the verdict, it is not one.
- Decision: **kept.** The primary is `better` at 0.643 with its CI wholly below 1, the fallback is not needed, and no secondary is worse except the zero-width page-fault pair, which is 0.1%.
- Tooling feedback:
  - The 8.1% row's leaf line (`drill_read.blood:359`) was the innermost Blood line, the call that made the copy, and `explain` showed the clone glue (`__blood_retain_t_…`) under it. That was enough to find the cause. A clone-site label on those rows would make it obvious (tooling item 17 again).
  - `explain` takes one stack; the row aggregates 11 samples across several stacks, and the one stack that was explained holds 1 (item 18, now measured).
  - `measure-a` gave `worse` to two secondaries with zero-width CIs (item 20). A decisive `worse` on a zero-width interval should not be printed as one.
  - The `explain` JSON names its counts `self_count`, `total_count` and `self_pct`, not the `own`/`subtree` the first attempt used. The docs do not give the field names.
  - `docs/self-optimization.md` section 3 gives rfx-threads' top-3 as `__syscall_cancel_arch`, `__write`; the frozen `reference.json` has `rfx::small_writes` as the third (the workload passes on it). The doc omits the third name.

### Iteration 3: lane C, reverted (`pkg/capture/capture.blood`, `replay_live` backs off while idle)

> **Under v2:** not comparable. This run pinned the observer, which v2 does not (tooling item 24), so its 12.1% overhead is the artifact. The v1 gate (outer wall, N=30) was 0.995 [0.994, 0.996] (\`same\`); v2 would have said \`same\` for it, with the target pinned, the lane C numbers differ.

- Finding: the observer profiles the base's capture. `scripts/pinned-bloodhound run --hz 999 --quiet --out out/selfopt/prof-c/outer -- out/selfopt/bin/base run --hz 999 --quiet --out out/selfopt/prof-c/inner -- rfx hot 300` (outer run `base-20261227T001101-1f06`). `top --kind off_cpu -n 400 --by count` names the live replayer's wait, trimmed:
  ```
  bh_capture.replay_live_31ff7d4f2c1b8b91fde7a029519780  off-CPU 2383.1 ms  capture.blood:221  function_id 100  stack_id 142
  bh_capture.decode_file_bd906e7364868ceb2d6b18dd649bdb  off-CPU 1593.6 ms  capture.blood:160  function_id 99   stack_id 143
  ```
  The bloodhound threads' `report` headline gives `ctx_switches_voluntary 2524` for the inner process (2 for the target). `replay_live` (base line 226) is `bh_perf.sleep_ms(1i32)` in a loop that wakes every 1 ms while it has nothing to decode, about 2500 times a run, each one a switch on the CPU the target shares (the measurement pins both). The row points at line 221, the decode call, not at the sleep (tooling item 24). On-CPU, bloodhound's own work is about 7 samples of 2605 outside the target's rfx functions, so the cost is in the wake-ups, not the work.
  The timing for the same run (`BLOODHOUND_TIMING=1`, unpinned target, `taskset -c 2` on the target only): setup 2.5 ms, target 2573 ms, collector tail 0.9 ms, symbolize 27 ms, analyze 0.6 ms; bare `rfx hot 300` 2558 ms.
- Hypothesis and change: back off the replayer's idle wait, 1 ms doubling to `REPLAY_IDLE_MAX_MS = 4`, reset on work, so a run makes about 600 wake-ups instead of 2500. Decoding order and output are unchanged. Files: `pkg/capture/capture.blood` (+10/-2). Reverted: the patch is not committed.
- Correctness gate: `blood check` ok; candidate build 3669 FUNC symbols, 18320 inlined subroutines, 8075 line rows (base: same); `scripts/selfopt/workload-a out/selfopt/bin/cand` ok on all four inputs (exit 0); `BLOOD_NO_VERDICT_CACHE=1 blood test` 243 of 243 passed. The `scripts/test.d` scripts (cli, perf, sys, e2e) were not run: the change was reverted on the measurement, before those were needed.
- Metric: `wall_ns` (measure-c, the judged metric). N=10: base median 2869.2 ms, cand 2853.1 ms, ratio 0.994, 95% CI [0.931, 0.996], `inconclusive` (BelowThreshold). Re-measured at N=30 (the one larger run, because the first ratio was below 1 with a CI that excludes 1): base 2866.1 ms, cand 2851.3 ms, ratio 0.995, CI [0.994, 0.996], `same`.
- Context (measure-c's): bare rfx 2556.1 ms; base overhead 12.1%, cand 11.5%; target wall base 2642.8 ms, cand 2627.8 ms (0.6% less).
- Secondary: not judged. `same` on wall, so the page-fault and task-clock secondaries are not read; the target's own wall moved 0.6%, in the direction the wake-up count predicts.
- Decision: reverted. The judged verdict is `same` at N=30 and the effect (0.5%) is below the judge's threshold. The gain is real in the target's wall (about 15 ms of 2640), but a change of that size does not justify a kept iteration by the rule.
- Tooling feedback:
  - **measure-c's overhead is mostly a pinning artifact (item 24).** `measure-c` runs `taskset -c 2 BIN run ...`, pinning bloodhound itself. Then the whole observer runs on one CPU: `setup` (the wait for the collector to open its sessions, with the DWARF warm-up queued before it on the one pool worker) takes 204 to 410 ms (`BLOODHOUND_TIMING`), and the observed run is 2868 ms, 12.1% over bare. The same command with `taskset` around the target only (bloodhound on all CPUs) gives setup 3 to 17 ms and an observed run of 2617 to 2630 ms, 2.3 to 2.8% over bare (bare 2558 ms, 3 runs each). The doc's 12% baseline is this artifact, not the capture's cost. Request: pin only the target in measure-c, or report the setup phase in its context.
  - **The setup phase is not in `report`.** `hist RUN setup --kind phase` gives 0.38 ms for the run whose setup was 2.5 ms (unpinned) and 205 ms (pinned), because the phase ends before the collector opens its sessions (`run.blood`: `t_start` to `t_rel`, the `state` wait). Request: a phase for that wait (the "attach" phase).
  - **The off-CPU row for a sleep names the line of the call that returned** (`capture.blood:221` for the `sleep_ms` at line 226). The leaf is the inlined decode call, so the row cannot be read as "sleeping here" (see items 4 and 17).
  - **Voluntary switches have no owner.** The `report` headline gives `ctx_switches_voluntary` (2524) for the whole process, and no command says which thread or call site causes them. Request: a per-site wake-up count (`top --kind wakeups`) or a `perf sched`-like view.
  - **The judge's threshold is not stated.** A 0.6% effect with a CI wholly below 1 is `BelowThreshold` at N=10 and `same` at N=30; the reason does not say what the threshold is. Request: print the threshold with the verdict.

### Iteration 4: lane A, reverted (`pkg/dwarf/reader.blood`, `fixed` checks the bounds once, not per byte)

> **Under v2:** the main session's gate (target_wall_ns) is 0.969 to 0.971 (\`faster\`); instructions are not the gate. v2 keeps the change only with a held-out \`faster\`, which v1 did not run, so this would have been a held-out check, not a keep.

- Finding: `bloodhound run --hz 999 --quiet --out out/selfopt/prof4 -- taskset -c 2 scripts/selfopt/workload-a out/selfopt/bin/base`, repeated ten times (`out/selfopt/prof4/set/`). One run has about 49 on-CPU samples at this size (a 2% row is one sample), so the ten runs were aggregated with `jq` over `top --kind on_cpu -n 400` (mean self % per function; tooling item 1). Trimmed, set-wide mean:
  ```
  bh_dwarf.read_fn                 7.38%  pkg/dwarf/unit.blood:99
  bh_dwarf.fixed                   6.40%  pkg/dwarf/reader.blood:70
  __memcpy_avx512_unaligned_erms   4.82%  pkg/dwarf/unit.blood:170
  bh_dwarf.UnitCode.find_fn        4.64%  pkg/dwarf/unit.blood:232
  bh_dwarf.cstr_end                2.53%  pkg/dwarf/reader.blood:117
  bh_dwarf.byte_at                 2.50%  pkg/dwarf/reader.blood:0
  ```
  `explain out/selfopt/prof4/taskset-20261227T002150-9fbd 92` (stack 92 is the `fixed` row of that run, 9 of 98 samples; frames root first): `bloodhound.main` → `dispatch` → `seal_cmd` → `reseal` → `bh_symbolize.symbolize` → `symbolize_warm` → `resolve_module` → `Dwarf.lookup_many` → `locate_addr` → `locate_indexed` → `Dwarf.ensure` → `parse_unit` → `parse_lines` (line.blood:133) → `fixed` (reader.blood:70).
- Hypothesis and change: `fixed` (the little-endian integer of n bytes that every DWARF offset and line-program operand goes through) calls `byte_at` for each byte, and each call bounds-checks and returns a `Result`; `need(c, n)?` has already bounded the read. Change: one check for the whole read (the same `Truncated` payload `byte_at` gives), then a `while` loop that indexes `d` directly. Output unchanged. Files: `pkg/dwarf/reader.blood` (+9/-2). Reverted; the patch is kept at `out/selfopt/rejected-iteration-4.patch` (ignored by git).
- Correctness gate: `blood check` ok; `BLOOD_NO_VERDICT_CACHE=1 blood test` 243 of 243 passed. Candidate build: 3668 FUNC symbols, 18247 inlined subroutines, 8074 line-table rows (base 3669, 18320, 8075). `scripts/selfopt/workload-a out/selfopt/bin/cand` ok on all four inputs (exit 0). `BLOOD_NO_VERDICT_CACHE=1 bash scripts/test.d/{cli,trace,drill,reseal}.sh` all exit 0 (trace.sh 9 of 9 executed).
- Metric: primary `counter.instructions`.
  - N=30, ABBA, CPU 2: ratio 0.989, 95% CI [0.971, 1.034], `inconclusive` (OverlappingCi).
  - N=60 (the one larger run, because the first ratio was below 1 with a CI that reached it from below): ratio 0.966, CI [0.932, 0.990], `inconclusive` (Noisy).
  - Fallback `counter.task_clock_ns` (not the primary), N=30: base median 180.88 ms, cand 174.94 ms, ratio 0.967, CI [0.967, 0.970], `better`. N=60: base 181.44 ms, cand 175.62 ms, ratio 0.968, CI [0.967, 0.970], `better`. So measure-a's printed `verdict` is `better`, but it comes from the fallback.
- Secondary: `target_wall_ns` 0.969 [0.968, 0.972] at N=30 and 0.971 [0.969, 0.972] at N=60, `better`; `maxrss_kb` 1.000 `same`; `minflt` 0.999 `same`; `counter.page_faults` 0.998 `better` (zero-width CI, tooling item 20).
- Decision: **reverted.** Section 8 keeps a change only when the primary verdict is `better`. The primary is inconclusive at both N, so the change is reverted, even though task-clock and target wall both show a gain of about 3%. That rule was written before this iteration and the fallback was not chosen after seeing the result. A 3% gain is about the size of the instruction bias (tooling item 6), so instructions cannot show it at this N. Whether task-clock should count as the judge for a change like this is a question for the orchestrator; it is not decided here.
- Tooling feedback:
  - Item 29: `measure-a`'s single line gives `verdict: better` with `primary: counter.instructions` and `fallback: true`. The primary's own verdict is only in `secondary`. A reader of the headline cannot tell that the judged metric was the fallback without reading two fields. Request: a `primary_verdict` field next to `verdict`.
  - Item 30: the primary's reason changed between N=30 (`OverlappingCi`) and N=60 (`Noisy`), with the ratio moving from 0.989 to 0.966, for the same binaries (item 6 again).
  - Item 31: `top` gives the `bh_dwarf.byte_at` row at `reader.blood:0`. The callee was inlined into `fixed`, and the row has no line. It was only found through the explain chain. Request: the line of the inlined callee, or the caller's line when the callee has none.
  - Item 32: `top` rows are `{rank, name, value, metric, user_location, function_id, stack_id}`. `self_pct` and `location` (as a first guess) do not exist. The fields are not documented (the same as iteration 2's note on `explain`).
  - Item 1 (set-wide view) is still open. The ten-run aggregation was a manual `jq` over `top` output.

```
### Iteration K: <lane A|C>, <kept|reverted>
- Finding: <what bloodhound showed: command + trimmed output + stack_id/function_id>
- Hypothesis and change: <one change; files; commit>
- Correctness gate: <commands, results>
- Metric: <name>; base median, cand median; ratio; 95% CI [lo, hi]; verdict (reason)
- Secondary: <task-clock, wall, faults/maxrss, ...>
- Decision: kept | reverted, and why
- Tooling feedback: <where bloodhound's output was wrong, missing or hard to act on>
```


## Tooling feedback (one running list)

Items are numbered as in v1. An item marked fixed was fixed after v1; the mark says where. Items 33 and on are from v2.

Everything below was seen while building this harness. Nothing is worked around silently; each item is either a
request for bloodhound or a limit recorded here.

1. **[fixed: `top --set`, verdict2]** **A single run's profile is too thin to act on.** A run of workload A at `--hz 999` has about 120 on-CPU samples,
   so a row at 0.8% is one sample. The bench set has per-run shares for every function, but no command aggregates them.
   The set-wide median was computed here with `jq` over `set.json`. Request: `top --set SET` (median and spread per
   function across the runs).
2. **Blood names carry hashes that change with the build.** `bfx.buffered_writes_05f19218…`, `std.merge_idx_2b660e95…`,
   `priv._own.s81e3e8…`. A `diff` joins functions on their key,
   so any optimization that changes code can change a name and break the join. Request: a key that survives a rebuild
   (the demangled name without the hash), or a `diff` that reports unmatched functions.
3. **[fixed here for bloodhound's own sources: `scripts/pinned-bloodhound` keeps `out/pinned/<sha>/src` beside the binary, and 6 of the 8 `user_location` files of a self-profile exist. The 2 missing are Blood std (`src/std/slice.blood`, `text.blood`), which the toolchain supplies and the worktree does not contain]** **`user_location` points at a deleted tree.** The pinned observer is built in a scratch worktree that is removed after
   the build, so every source path in the report is `out/pinned/.src-<sha>.XXXXXX/pkg/...`, and none of them exists. The
   fix is in `scripts/pinned-bloodhound` (not this piece): keep the source tree next to the binary, or strip the prefix.
4. **Off-CPU leaves name the wrong function.** Workload A's largest off-CPU row is bash's `check_read_timeout`. `strace`
   shows bash in `wait4` (`wait_for`, waiting for its children). The leaf is named `check_read_timeout`, which that blocking call does not reach; the cause is not established. The row gives no pc offset and no syscall, so it cannot be checked from the report.
   Request: the blocking syscall (or the leaf's module offset) on off-CPU rows.
5. **Preempted and blocked time are the same off-CPU row.** The outer observer lists `rfx::warm_spin` (663 ms) off-CPU
   for a CPU-bound target. That is preemption, not blocking. Request: split runnable (`prev_state` R) from sleeping.
6. **[partly fixed: the gate refuses a multiplexed counter (`Multiplexed`); instructions remain a biased secondary]** **`counter.instructions` is multiplexed and biased.** The counters are opened together and scaled (`pkg/perf`). The
   same binary on both sides gives a 1 to 3% ratio bias, and about ±5% spread per run. The task-clock does not show it.
   Request: open instructions in its own group, or report `time_running / time_enabled` per counter so the judge can
   refuse a multiplexed value.
7. **[fixed: bench refuses a non-zero exit unless `--allow-fail`]** **bench does not refuse a failing target.** A target that exits non-zero is recorded and still counted, so a wrong
   result gets a speed verdict. `measure-a` and `measure-c` check each set's `exit_code` themselves. Request: bench
   refuses non-zero exits unless `--allow-fail` is given.
8. **[fixed: bench's stdout carries only the summary]** **`bench --abba` mixes the workload's own output into the stdout** that carries the diff (the diff is the last line).
   Its diff picks the default metric by a fixed order (`counter.instructions` first, then `syscalls.calls`, `minflt`, ...). `measure-a` re-runs `diff --metric` on the two sets instead of trusting the default.
9. **`seal` on the run directory gives a misleading error.** `seal RUN_DIR` reports "the capture is incomplete:
   run.json is missing"; the usage line says CAPTURE is the `capture/` directory. Say so in the error.
10. **`hist` names do not match the sketch files.** The sketches are `phase.setup.kll` and `phase.target.kll`, but
    `hist RUN phase.target --kind phase` is refused ("no sketch or span named phase.target"). The name is `target`.
11. **`last` has no trailing newline.** `read -r` returns non-zero at the end of the file, so a shell loop under `set -e`
    exits silently. Use `$(<file)`, or end the file with a newline.
12. **Page-fault events have no command.** `run --fault-stacks` writes page-fault events (5549 rows in all for rfx mixed), but `top`,
    `hot-path` and `explain` do not read them. Request: `top --kind fault`.
13. **Allocator calls are not counted on the perf tier.** `--probe malloc` needs eBPF, and this host has none. The
    perf-tier proxies are the page-fault counts and `maxrss_kb`. Not run here: the VM probe.
14. **Process start-up is in the profile.** `_dl_relocate_object_no_relro` (2.3%) and the `bash` frames are the cost of
    the workload's many processes, not of bloodhound. Keep the workload's process count low; do not read these as targets.
15. **The optimization level of `blood build --release` is not printed.** The build check infers optimization from
    inlined subroutines. Request: the resolved `--opt` in `blood build`'s output.
16. **The fixture `rfx mixed` takes about 1 s**, not 10 s; the fixture has no duration argument, so the sample count of
    the `mixed` input is small (about 900 samples).

17. **Runtime helpers are located at their caller.** `top` gives `std.rt.str_alloc`, `std.rt.str_pop_charge` and `std.rt.buf_free_bytes` the same location, `pkg/cli/drill_read.blood:359`, the innermost Blood call line. Request: label it as a call site, or give the definition's location.
18. **A row's stacks are not listed.** `top` aggregates a function over its stacks, and `explain` takes one stack_id. Request: `top --stacks FUNC`, or `explain FUNC` listing its top stacks.
19. **The test gate can be cached.** `scripts/test.d/trace.sh` runs `blood test` without `BLOOD_NO_VERDICT_CACHE=1`, so some checks are cached verdicts. Tooling, not bloodhound.
20. **[fixed: a zero-width interval is `ZeroWidthCi`, not decisive]** **Degenerate CIs for the page-fault secondaries.** `measure-a`'s `counter.page_faults` and `minflt` have `ci_lo == ci_hi`; a `better` there rests on one ratio.
21. **A clone of a read-borrowed tree is silent and costly.** `Tree.function_id(t.clone(), i)` in a loop deep-copies the tree each time, and the profile shows only `__memcpy` under clone glue (iteration 2). Request: a check or lint that flags `.clone()` passed to a read parameter; or `explain` showing the clone's source line.
22. **[fixed: a zero-width interval is `ZeroWidthCi`, not decisive]** **Zero-width secondary CIs get a decisive verdict.** `measure-a` prints `worse` for `minflt` and `counter.page_faults` with `ci_lo == ci_hi` (iteration 2: 1.001). Request: a zero-width interval is not decisive, or report the count difference alongside the ratio.
23. **Row aggregation hides which stack holds the samples.** Iteration 2's 8.1% row was 11 samples over several stacks; `explain` on the one listed stack had 1. (Item 18, measured.)

24. **[fixed here: measure-c and measure-a pin only the target]** **measure-c pins bloodhound, not only the target.** `taskset` wraps the observer, so its pool runs on one CPU: setup is 204 to 410 ms (`BLOODHOUND_TIMING`), and the observed run is 12.1% over bare, against 2.3 to 2.8% with the target alone pinned (iteration 3). Request: pin only the target, or report the setup in the context.
25. **The setup phase is not in `report` or `hist`.** `phase.setup` ends before the collector opens its sessions; the wait for them (up to 205 ms when pinned) is in no phase. Request: an "attach" phase.
26. **Off-CPU leaves name the call that returned.** `replay_live`'s sleep (base line 226) is reported at line 221, the decode call. Request: the sleep's own line, or the blocking call (as item 4).
27. **Voluntary switches have no owner.** `report` gives `ctx_switches_voluntary` 2524 for the process; no command gives the thread or site that causes them. Request: per-site wake-ups.
28. **[fixed: `threshold_pct` is in the summary]** **The judge's threshold is not printed.** `BelowThreshold` at N=10 for a 0.6% effect; the threshold is not in the output or the doc.
29. **[fixed: v2 has no fallback metric; the gate is fixed]** **measure-a's headline verdict can be the fallback's.** Iteration 4: the single line says `verdict: better` (task-clock) with `primary: counter.instructions`, which is `inconclusive`. The primary's own verdict is only inside `secondary`. Request: a `primary_verdict` field.
30. **[moot: instructions are no longer judged]** **The instruction verdict's reason changes between sizes.** Iteration 4: the same two binaries gave `OverlappingCi` at N=30 and `Noisy` at N=60, with the ratio at 0.989 and 0.966 (item 6).
31. **Inlined callees get line 0.** `top` gives `bh_dwarf.byte_at` (inlined into `fixed`) `reader.blood:0`. Request: the callee's line, or the caller's when it has none.
32. **`top` row fields are undocumented.** They are `rank`, `name`, `value`, `metric`, `user_location`, `function_id` and `stack_id`. Request: the JSON fields in docs/ or the command's help.

33. **`verdict`'s JSON names its session paths `main` and `held`, and the verdict is under `verdict`.** The probe read `{main: <path>, held: <path>, verdict: {primary_verdict, ...}}`, so `.main` looks like the main verdict and is a directory. Request: `main_verdict` and `held_verdict` next to the paths, or name the paths `main_session`, `held_session`.
34. **A summary's `secondary` is an array of objects, not a map by name.** A consumer has to select by `name` (the harness does). Request: document the shape next to `verdict` in the session schema.
35. **A session's `session.json` is written before its first run (the pre-registration).** A session that does not finish can leave a `session.json` with no `summary.json`. The harness treats a session as finished only with its `summary.json`. Request: say in the bench output which of the two a refusal left.
36. **Multi-threaded short targets are noisy when pinned to one CPU.** `rfx threads 4 2000` (4.6 ms observed) had a noise floor of 81.9% in a session. The held-out lane C target is `bfx hot 300` (2.56 s, about 0.1% spread). This is a workload fact, not a bloodhound bug, but the noise floor should be read against the target's length: a floor this large is the target's, and the session says so only as a number.
37. **`verdict` exits 0 on an inconclusive result.** It exits 1 only when a session cannot be read. The harness reads `primary_verdict`, so this is fine; a reader who checks the exit code alone would call an inconclusive pair a success.
38. **Identical-code detection needs identical argv, and the workload's argv names the binary.** `measure-a BIN BIN` copies the binary to two paths, and `workload-a` takes the path as its argument, so bench sees two different commands and judges them (the smoke test found `identical: false`). That is the right behaviour for an A/A calibration, but `identical: true` (`no change (identical code)`) is never reached from the harness. Request: an identical-code match on the binary fingerprints and the argv with the binary path replaced by its role.
39. **Lane A's gate is the analysis wall of a shell script (`workload-a`).** The target is a bash script that runs bloodhound children, so bench's observed target is the shell. Its `target_wall_ns` includes the bash process starts (tooling item 14). The gate is still the wall the user waits for, but the bash starts are in it, and the noise floor includes them.

- harness3: `seal` needs every binary a capture mapped at its recorded path ("Every binary the run mapped must still be
  there", `pkg/capture/reseal.blood`), so a capture cannot be renamed into a content-named directory. The staging symlink
  (`inputs/.stage`) is the workaround. A seal that resolves a missing binary from the capture, or records its content hash,
  would remove it.
- harness3: the observer that drives a session must be the commit that wrote it. `70363f7` predates `--rule` and the band fields,
  so its `verdict` could not judge a verdict3 session; v3 drives with `6ad96b4`. The frozen captures are still valid under it.

## Requests in shared files (one running list)

- `scripts/pinned-bloodhound` (tool, not this piece): keep the scratch source tree next to the built binary, so the
  DWARF paths resolve (item 3).
- `pkg/perf`: open or report the counters so that a multiplexed value is identified (item 6).
- `pkg/cli`: `top --set`, `top --kind fault`, a `diff` that reports unmatched function keys (items 1, 2, 12).
- `pkg/cli/args.blood`, `seal`: the `seal RUN_DIR` error text (item 9); `hist` sketch naming (item 10).

No Blood code was written, so no `FRICTION.md` entry. Nothing in Blood's std stood in the way of the harness.
40. **A capture from a newer observer fails in an older build with no table named.** `seal` of a v2 capture by `ee68c65` reports `this capture cannot be sealed: sealing ... failed for 1 table(s)`; the table is `counters` (`counters.bin`), which that build does not read. The re-check was blocked on it (see Calibration and re-check). Request: name the table and the capture's format version, and state that the build cannot read a newer capture.
41. **A refusal for a workload that exits non-zero reads as "bench wrote no session".** `measure-a` printed `bench wrote no session (exit 1 main, 1 heldout)` and quoted `workload-a`'s stderr, when the cause was the workload's exit status. The message is the harness's, and the harness is pinned for this protocol, so it is noted here, not changed. Fix it in a later registered harness revision.
