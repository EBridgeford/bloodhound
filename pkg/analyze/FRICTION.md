# Blood friction (analyze)

Blood 0.0.23. Each entry is a compiler refusal that cost a rewrite (messages quoted from `blood check`).

1. `.ok()` does not discharge a failure; `??` does. In a function with no `fails` row,
   `out.to_str().ok() ?? ""` is refused with `unhandled_failure: std.bytes.Bytes.to_str raises
   std.Malformed`, while `out.to_str() ?? ""` is accepted. Repro:
   `fn f(b: std.bytes.Bytes) -> str { b.to_str().ok() ?? "" }`.

2. A leading-dot variant needs an expected type, and a `match` used as a `let` value does not get
   one. `let ipc = match o { .Some(v) => .Some(v), .None => .None }` is refused with
   `dot_call: the leading-dot call .Some has no expected type here`. Fix: `let ipc: Option<f64> =`.

3. `for x in move v` needs `v` to be owned by the function: a `mut` parameter is refused
   (`linear_copy`). Fix: take the list `move` and sort a `let` copy of it, as `rank_findings` does.

4. A read parameter cannot be moved into a struct field or an owned result (`moved_read_param`),
   so test helpers that build structs from arguments need `.clone()` or a `move` parameter.

5. A read parameter that the callee keeps is refused at the call site, not the callee: `convention_mismatch:
   takes argument 4 by move, but this argument is a view, reported on the caller's line. The fix is on the callee's
   parameter, `move side: str`. Repro: `pub fn named(side: str) -> Named { Named { side: side } }` and
   `named("base")` in another function. Found in `collisions_of` (`diff.blood`).

6. `.view_of()` is not a method of an array literal: `diff_functions([a, b], [c])` with `.view_of()` on the literal is
   refused (`dot_call: no method .view_of on [bh_analyze.FnRecord; 3]`). Pass the literal straight to the `[T]`
   parameter, which accepts it (`identity_tests.blood`).

## Struct update from a read parameter needs a clone (blood 0.0.23)

`pub fn Summary.encode(s: Summary) -> str { std.json.encode(Summary { metrics: Map.new<str, f64>(), ..s }) }`
is refused by the access check: `cannot move out of read parameter s`, because `..s` moves the rest of `s`.
Writing `..s.clone()` (or `move s` at the call sites) is the fix. Read parameters are not moved by a struct
update, so the error is easy to miss in a short function. Found in summary.blood (`Summary.encode`).

## verdict (std.perf.stats, Blood 0.0.23)

6. `std.perf.stats.analyze_ns` takes `u64` samples and fails closed on any zero (`InvalidSamples`). A zero is a valid
   value for a time that rounds down (rusage `sys_ns` is in coarse steps: 0 in several runs of a 3 ms target, Repro:
   `bloodhound bench --plain --runs 20 -- out/fixtures/rfx small-writes 5000`) and for a counter that did not read.
   bh_analyze maps the verdict to `inconclusive{InvalidSamples}` and says so; it does not add an offset, because an
   offset invents a ratio. A zero-spread count is judged exactly (bh_analyze.judge_metric), so this only bites noisy
   metrics.

7. `analyze_ns` pairs its samples by index and takes the shorter vector's length. Two independent sets (not ABBA) are
   therefore paired arbitrarily; the bootstrap of the paired-ratio median is still a fair interval for the ratio of
   medians, but the MAD and IQR gates see both sets' noise. Documented in docs/tables.md ("Verdicts").

8. Scaling: `analyze_ns` has no float input, so ratios, percentages and rates are scaled by 1e6 and rounded before the
   call (`scale_of`). Times and counts are whole already.

9. `for x in move xs` is needed to push a loop's items into an owned `Vec` from a read parameter (`set_share_verdict` and
   `function_verdicts`): `for f in move fns` with `let fns = fd.functions.clone()`. Iterating `fd.functions` directly and
   pushing `f` is refused with `convention_mismatch`.

10. A view argument that a callee only reads is refused at the call site in two different ways, depending on the
   call's shape (blood 0.0.23). `drop_warnings(b.metrics.view_of(), c.metrics.view_of())` was refused with
   "takes argument 2 by `move`, but this argument is `view`; the callee keeps this argument", and with `move` or
   `.clone()` on the second argument it was refused as "takes argument 2 by `view`". What compiled: the caller computes
   one scalar per side (`max_drops(b.metrics.view_of())`, a single view argument) and passes the two f64s. Pushing a
   borrowed `for w in <call>` item into a `Vec` needs `warnings.push(w.clone())`; `push(w)` is refused.

## std.perf.stats.analyze_ns names InvalidSamples before InsufficientSamples (Blood 0.0.23)

With one sample per side and a zero value (sys_ns of a 3 ms target), `analyze_ns([0], [5], VerdictConfig.default())` returns
`Inconclusive { reason: InvalidSamples }`, although `min_samples` is 6. The actionable reason for an agent is "too few runs".
bh_analyze.judge_metric checks `VerdictConfig.min_samples` itself before calling analyze_ns.

7. A local array variable has no `.view_of()` either, not only a literal (item 6): `let base = [a, b]` then
   `diff_stacks(base.view_of(), ...)` is refused (`dot_call: no method .view_of on [bh_analyze.StackSample; 2]`).
   Pass the variable straight to the `[T]` parameter: `diff_stacks(base, cur, true, 10u64)`. Found in `diff_stacks_tests.blood`.


7. `str` has no `.to_string()` in Blood 0.0.23: a test helper `fn lr(lf: str) -> LeafRow { LeafRow { leaf_function: lf.to_string() } }`
   is refused with `dot_call: no method .to_string on str`. Use `lf.clone()`.

8. A method that writes its struct argument (`pub fn LineTable.add(mut t: LineTable, ...)`) needs `mut` at the call site as well
   as in the signature: `LineTable.add(lt, file, line, 0u64, c)` is refused with `convention_mismatch: takes argument 1 by mut,
   but this argument is a view`. Write `LineTable.add(mut lt, ...)`. Found in `lines.blood`.

## Moved read parameters in a spread literal (procs2)

Blood 0.0.23. `pub fn Summary.with_processes(s: Summary, rows: Vec<ProcRow>, images: u64) -> Summary { Summary { processes: rows, process_images: images, ..s } }`
is refused with `moved_read_param: cannot move out of read parameter rows`: a read parameter that goes into a struct
literal counts as a move. The fix is `move rows` on the parameter. Not a bug, but the message points at the call site, not the
literal, so it reads as a caller error. Also: `std.str` offers no byte slicing that I could find (`blood map 'std.str.*' --sig` lists
none), so short argv is built by whole arguments instead of cut at a byte count.
