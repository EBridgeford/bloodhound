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

## Struct update from a read parameter needs a clone (blood 0.0.23)

`pub fn Summary.encode(s: Summary) -> str { std.json.encode(Summary { metrics: Map.new<str, f64>(), ..s }) }`
is refused by the access check: `cannot move out of read parameter s`, because `..s` moves the rest of `s`.
Writing `..s.clone()` (or `move s` at the call sites) is the fix. Read parameters are not moved by a struct
update, so the error is easy to miss in a short function. Found in summary.blood (`Summary.encode`).
