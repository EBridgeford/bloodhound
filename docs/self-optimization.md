# Self-optimization: bloodhound optimizing bloodhound

The virtuous loop, proven first on bloodhound itself: run bloodhound against a binary, find the hotspots, change one
thing, measure it with a noise-aware verdict, keep or revert, repeat. Everything is scripted under `scripts/selfopt/`,
so a worker follows the same steps every time. The observer is pinned (`scripts/pinned-bloodhound.rev`), the inputs are
frozen with their sha256s, and two lanes measure different things:

- **Lane A (analysis):** the time bloodhound spends turning a capture into a run directory and answering queries
  (`seal`, `top`, `explain`, `hot-path`, `hist`, `report`). Judged on its own instructions retired.
- **Lane C (capture):** the overhead bloodhound's capture adds to the traced program (`run -- rfx hot`). Judged on
  the wall of the observed run.

## How to run it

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

## 1. The profiling build

`scripts/selfopt/build BIN_OUT [COMMIT]` builds `bloodhound.main --release --symbols` (the working tree, or a commit in a
scratch worktree that is removed afterwards). It never builds `--dev`. It then checks the result, and exits 1 if it fails:
a `.symtab` with FUNC symbols, DWARF line rows for bloodhound's `.blood` sources, and `DW_TAG_inlined_subroutine` entries.

Measured at the base (`8d424e0`): 3668 FUNC symbols, 18321 inlined subroutines, 8075 line-table rows naming `.blood`
sources. Blood's `--release` does not print its optimization level, so optimized code is inferred from the inlined
subroutines (a `-O0` build has none), not read from the flags. Blood has no `--opt` default to point at, so this is recorded as a finding (below), not
worked around.

## 2. The observer

`scripts/pinned-bloodhound.rev` is `8d424e0a4838348a5798c990ac8649a2e91c11af`, the base. Its release build is made by
`scripts/pinned-bloodhound` (about 10 s cold) and is the binary that observes every measured run. The observer is the
base, not the candidate: a candidate that changes the capture side cannot change how it is observed.

## 3. Frozen inputs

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

## 4. Workload A (analysis side, lane A)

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

## 5. Lane A's verdict: `measure-a`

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

## 6. Lane C's verdict: `measure-c`

`scripts/selfopt/measure-c BASE CAND [N=10]` runs `bench --plain --abba --runs N` of `BIN run --quiet -- rfx hot 300` for
BASE and CAND (interleaved), and `bench --plain --runs N` of bare `rfx hot 300` for context. The metric is `wall_ns`: the
wall from before the spawn to the target's exit and bloodhound's seal. The bare target cancels in the difference between
the two sides. The context (not judged) has the bare wall, each side's overhead over it, and the target's own wall
(`target_wall_ns` from each inner run's `metrics.json`). The verdict line is `{metric, base_median, cand_median, ratio,
ci_lo, ci_hi, verdict, reason?, context}`.

Calibration, base against base, N=10: run 1 ratio 1.000, [0.963, 1.001], `OverlappingCi` (inconclusive); run 2 ratio 1.000,
[0.999, 1.001], `same`. Current overhead at the base: the bare `rfx hot 300` wall is 2559 ms; the observed run adds 12.1%
(setup and the seal are in the wall); the target's own wall is 2646 ms, 3.4% over bare.

## 7. Baseline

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

## 8. Iterations

Each iteration is one change. A worker fills in one entry (template below), keeps the change only when the correctness
gate passes and the primary verdict is `better` with its secondaries not worse, and otherwise reverts it. The rule is the
same for every lane. Lane A's gate is `workload-a CAND` plus `measure-a BASE CAND 30`. Lane C's is `measure-c BASE CAND
10`, plus `workload-a CAND` to show nothing else broke.

### Iteration 1: lane A, reverted (`pkg/dwarf/unit.blood`, `parse_unit` reserves `fns`)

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

## 9. Tooling feedback

Everything below was seen while building this harness. Nothing is worked around silently; each item is either a
request for bloodhound or a limit recorded here.

1. **A single run's profile is too thin to act on.** A run of workload A at `--hz 999` has about 120 on-CPU samples,
   so a row at 0.8% is one sample. The bench set has per-run shares for every function, but no command aggregates them.
   The set-wide median was computed here with `jq` over `set.json`. Request: `top --set SET` (median and spread per
   function across the runs).
2. **Blood names carry hashes that change with the build.** `bfx.buffered_writes_05f19218…`, `std.merge_idx_2b660e95…`,
   `priv._own.s81e3e8…`. A `diff` joins functions on their key,
   so any optimization that changes code can change a name and break the join. Request: a key that survives a rebuild
   (the demangled name without the hash), or a `diff` that reports unmatched functions.
3. **`user_location` points at a deleted tree.** The pinned observer is built in a scratch worktree that is removed after
   the build, so every source path in the report is `out/pinned/.src-<sha>.XXXXXX/pkg/...`, and none of them exists. The
   fix is in `scripts/pinned-bloodhound` (not this piece): keep the source tree next to the binary, or strip the prefix.
4. **Off-CPU leaves name the wrong function.** Workload A's largest off-CPU row is bash's `check_read_timeout`. `strace`
   shows bash in `wait4` (`wait_for`, waiting for its children). The leaf is named `check_read_timeout`, which that blocking call does not reach; the cause is not established. The row gives no pc offset and no syscall, so it cannot be checked from the report.
   Request: the blocking syscall (or the leaf's module offset) on off-CPU rows.
5. **Preempted and blocked time are the same off-CPU row.** The outer observer lists `rfx::warm_spin` (663 ms) off-CPU
   for a CPU-bound target. That is preemption, not blocking. Request: split runnable (`prev_state` R) from sleeping.
6. **`counter.instructions` is multiplexed and biased.** The counters are opened together and scaled (`pkg/perf`). The
   same binary on both sides gives a 1 to 3% ratio bias, and about ±5% spread per run. The task-clock does not show it.
   Request: open instructions in its own group, or report `time_running / time_enabled` per counter so the judge can
   refuse a multiplexed value.
7. **bench does not refuse a failing target.** A target that exits non-zero is recorded and still counted, so a wrong
   result gets a speed verdict. `measure-a` and `measure-c` check each set's `exit_code` themselves. Request: bench
   refuses non-zero exits unless `--allow-fail` is given.
8. **`bench --abba` mixes the workload's own output into the stdout** that carries the diff (the diff is the last line).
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
20. **Degenerate CIs for the page-fault secondaries.** `measure-a`'s `counter.page_faults` and `minflt` have `ci_lo == ci_hi`; a `better` there rests on one ratio.
21. **A clone of a read-borrowed tree is silent and costly.** `Tree.function_id(t.clone(), i)` in a loop deep-copies the tree each time, and the profile shows only `__memcpy` under clone glue (iteration 2). Request: a check or lint that flags `.clone()` passed to a read parameter; or `explain` showing the clone's source line.
22. **Zero-width secondary CIs get a decisive verdict.** `measure-a` prints `worse` for `minflt` and `counter.page_faults` with `ci_lo == ci_hi` (iteration 2: 1.001). Request: a zero-width interval is not decisive, or report the count difference alongside the ratio.
23. **Row aggregation hides which stack holds the samples.** Iteration 2's 8.1% row was 11 samples over several stacks; `explain` on the one listed stack had 1. (Item 18, measured.)

24. **measure-c pins bloodhound, not only the target.** `taskset` wraps the observer, so its pool runs on one CPU: setup is 204 to 410 ms (`BLOODHOUND_TIMING`), and the observed run is 12.1% over bare, against 2.3 to 2.8% with the target alone pinned (iteration 3). Request: pin only the target, or report the setup in the context.
25. **The setup phase is not in `report` or `hist`.** `phase.setup` ends before the collector opens its sessions; the wait for them (up to 205 ms when pinned) is in no phase. Request: an "attach" phase.
26. **Off-CPU leaves name the call that returned.** `replay_live`'s sleep (base line 226) is reported at line 221, the decode call. Request: the sleep's own line, or the blocking call (as item 4).
27. **Voluntary switches have no owner.** `report` gives `ctx_switches_voluntary` 2524 for the process; no command gives the thread or site that causes them. Request: per-site wake-ups.
28. **The judge's threshold is not printed.** `BelowThreshold` at N=10 for a 0.6% effect; the threshold is not in the output or the doc.
29. **measure-a's headline verdict can be the fallback's.** Iteration 4: the single line says `verdict: better` (task-clock) with `primary: counter.instructions`, which is `inconclusive`. The primary's own verdict is only inside `secondary`. Request: a `primary_verdict` field.
30. **The instruction verdict's reason changes between sizes.** Iteration 4: the same two binaries gave `OverlappingCi` at N=30 and `Noisy` at N=60, with the ratio at 0.989 and 0.966 (item 6).
31. **Inlined callees get line 0.** `top` gives `bh_dwarf.byte_at` (inlined into `fixed`) `reader.blood:0`. Request: the callee's line, or the caller's when it has none.
32. **`top` row fields are undocumented.** They are `rank`, `name`, `value`, `metric`, `user_location`, `function_id` and `stack_id`. Request: the JSON fields in docs/ or the command's help.

## 10. Requests in shared files (not edited here)

- `scripts/pinned-bloodhound` (tool, not this piece): keep the scratch source tree next to the built binary, so the
  DWARF paths resolve (item 3).
- `pkg/perf`: open or report the counters so that a multiplexed value is identified (item 6).
- `pkg/cli`: `top --set`, `top --kind fault`, a `diff` that reports unmatched function keys (items 1, 2, 12).
- `pkg/cli/args.blood`, `seal`: the `seal RUN_DIR` error text (item 9); `hist` sketch naming (item 10).

No Blood code was written, so no `FRICTION.md` entry. Nothing in Blood's std stood in the way of the harness.