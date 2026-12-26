# Blood friction: bh_bpfasm

Blood 0.0.23. Items met while writing the assembler (none blocked it; each has a minimal repro).

1. A package refers to another package's items with its full path only (there are no imports). In
   bh_bpf, `Asm.new()` and `r0()` are `unbound_name` until written `bh_bpfasm.Asm.new()` and
   `bh_bpfasm.r0()`. The hint (`did you mean bh_bpfasm.Asm?`) helps, but a 450-reference rewrite was
   needed; a `use` form would make a builder-style package cheaper to consume.
2. A `mut` parameter needs `mut` at every call site, including when the argument is a plain local. An
   emitter written as `fn hist_step(mut a: Asm, ...)` and called as `hist_step(a, ...)` is refused with
   `convention_mismatch`. Dot receivers are automatic, which is why the methods read cleanly.
3. A `try` wraps one failure type. `match try run(...)` where `run` fails with both `SysError` and
   `BpfError` is refused (`type_mismatch`). The fix used here: one failure per function, with `?? default`
   at the call that may fail for the other reason.
4. A read parameter cannot be moved into a result: `report(..., spans: str)` returning
   `cat([..., spans, ...])` is `moved_read_param`; `spans.clone()` at the call is the fix.
5. `Result` has no `unwrap_or`; `expr ?? fallback` is the form that works.
