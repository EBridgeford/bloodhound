
# Blood friction (model)

Blood 0.0.23. Each entry is a compiler refusal that cost a rewrite (messages quoted from `blood check`).

1. `byte_at` is not in scope in a package that does not define it (`bh_demangle` and `bh_dwarf` each define their own).
   Writing `byte_at(s, i)` in bh_model is refused: `unbound_name: byte_at is not bound`. Fix: the string method
   `s.byte(i)` (a u8), widened with `.to_u64()`. Found in `stackhash.blood` (`hash_str`).

4. (locks.blood, blood 0.0.23) A `for` element is borrowed: `for r in all { v.push(r) }` is refused with `view_escapes:
   borrowed view`, and `move r` does not help. Fix: `for r in move all { ... }` takes the elements by value.
5. (locks.blood) A callee that writes an argument needs `mut` in its signature and at the call site:
   `wait_summary(slept)` with `fn wait_summary(mut slept: Vec<u64>)` is refused as `convention_mismatch`; write
   `wait_summary(mut slept)`. The same for `futex_analyze(mut spans)` from a caller's view.
6. (locks.blood) A local is mutable until it is borrowed, so `let mut` is refused (`old_syntax`). A parameter of a
   slice type `[T]` (`s: [FutexSpan]`) indexes as `s[i].field`; a `Vec` passed as `view_of()` is the same slice.
