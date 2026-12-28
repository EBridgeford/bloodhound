# Blood friction (pkg/runlog)

Blood 0.0.25.

1. **Methods of a `priv struct` are not found from another file of the same namespace.** With `priv struct Cur` and
   `fn Cur.int(mut c: Cur)` in `a.blood`, `c.int()` in `b.blood` (same `namespace`) is refused as
   `dot_call: no method .int on Cur`, although the struct itself can be named there. The message does not say
   that visibility is the reason. The structs are left without `priv`.

2. **`errdefer` cannot guard a linear value that the success path consumes.**
   `let w = Writer.create(dir, meta)?; errdefer w.close(); w.work()?; w.finish(last)?` is refused with
   `use_after_move` at the `errdefer`. The code uses `let r = try w.work(); w.close(); r?`, or `defer` when the
   value is never moved otherwise.
