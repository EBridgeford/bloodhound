# bh_perf: Blood friction

Blood 0.0.23 (#304e45c1). Each entry has a minimal repro.

## 1. A fork cannot capture a linear or non-Copy outer local

```blood
test "t" { provide { std.tasks.PoolTasks } {
    let s = make_linear()            // linear: Session
    scope { let t = fork { consume(move s) }; std.tasks.Task.join_ok(move t) }
} }
```
refused: `worker_violation: cannot move a non-copy or linear outer local into a fork job`. Workaround used:
the worker creates the linear value itself (`observe` in session.blood) and communicates through
`std.sync.Atomic`s (`state`, `stop`), which are Shareable. Copy values (pid, options) are captured fine.

## 2. dbg of a field of a linear value is refused

`dbg(s.layout.ctx_ids)` where `s` is linear: "the element holds a value that is move-only, and an element
cannot be disassembled". Workaround: `let ids = s.layout.ctx_ids.clone()` then `dbg(ids)`.

## 3. Asserting on a linear Result needs a match

`let r = try Session.open(...); assert r.is_err()` is refused: "linear value `r` must be consumed before scope
exit". Only `match r { .Ok(s) => Session.close(move s), .Err(_) => {} }` consumes it.

## 4. `try f() catch { ... }` on one line is refused with a misleading message

`try overhead(5u64) catch { e => ... }` gives "try without catch makes a std.Result", even though a catch
is written. The accepted form is `try { overhead(5u64)? } catch { e => ... }`.

## 5. `.view_of()` on an array literal

`all.push_bytes([9u8, 0u8].view_of())`: "no method .view_of on [u8; 8]". Arrays auto-borrow to `[u8]`
parameters, so `all.push_bytes([9u8, 0u8])` works.

## 6. `$` in a plain string starts an interpolation

`"i=0; while [ $i -lt 9 ]; do ..."` is rejected: "`$i` in a string interpolates `i`". Write `$$i`. Shell
scripts passed to `sh -c` need this everywhere.

## 7. `mut` argument for a temporary

`decode(bytes, layout, mut agg, DecodeState.new())`: the callee takes `mut state`, so the temporary needs
`mut DecodeState.new()` at the call. The error is clear ("write mut at the call"), noting it for the next
reader.

## 8. Sinks take `move` for stored values

`state.pend.insert(tid, p)` for a non-Copy `p`: "value is moved into an owned result here; write move on that
parameter". Fixed by declaring `move p: OffPend` in the helper and calling `settle(tid, move p, ...)`.

## 9. `let mut` is removed

The loader rejects `let mut x` ("locals are mutable until borrowed"). The guide says so; the habit is hard to
lose when writing Rust. No change requested.

## 10. `Map.get` on a missing key is a failure in a test body (blood 0.0.23)

`assert agg.cells.get(k).is_none()` in a `test` block is refused: "std.Map.get raises std.NotFound, which is not handled
here". Workaround used: `assert agg.cells.contains(k) == false`. Also worth knowing: `?? default` on `get` is the idiom
the package already uses. No change requested; the message names the fix, but the `.is_none()` spelling reads like an
Option and is not one here.

## 5. Options is Copy, so it cannot hold a str

`@derive(Copy, Show, Eq) pub struct Options { cpu: CpuId }` with `CpuId { vendor: str, ... }` is refused: a str field is
not Copy. Workaround: Options holds the numbers and a bool (`cpu_family`, `cpu_model`, `cpu_amd`), and open_topdown
rebuilds the CpuId from them.

## 6. A struct field read after the parse moves the name: use clone

`CpuId { vendor: vendor, known: family > 0u64 && vendor != "" }` is refused: `vendor` moved at the first field
(use_after_move). Workaround: `vendor: vendor.clone()`.

## 7. try with two failure kinds needs the Option form

`match try std.sys.Fs.read_text(path) { .Ok(t) => ..., .Err(_) => ... }` is refused: "try wraps exactly one failure into a
Result: this call names 2". Workaround: `let text: Option<str> = try std.sys.Fs.read_text(path)` and match on the Option.
