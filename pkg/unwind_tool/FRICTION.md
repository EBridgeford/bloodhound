# FRICTION: bh_unwind_tool (Blood 0.0.23)

- **`let mut` is rejected.** `let mut n = 0` is an error; write `let n = 0` and pass `mut n` at the call that
  writes it. The callee must also declare the parameter `mut`. Mismatch error: "takes argument 1 by `mut`, but this
  argument is `view`", fixed by writing `mut` at the call site.
- **A live view blocks a later `mut` of the owner.** `let t = st.unw.maps[i].table` borrows `st` until its last use,
  so a later `report(mut st)` in the same function is rejected ("cannot mutate or move `st` while a view of it is still
  live"). Work around with `.clone()` or by ending the view.
- **`try` wraps one failure type.** Mixing `Option` and `Result` needed the annotation
  `let opened: Option<bh_elf.Elf> = try bh_elf.Elf.open(path)`.
- **`Stdio.println` does not exist.** Use `std.sys.Stdio.eprintln`; the error message for the missing name is not
  obvious.
- **`.None` needs a type annotation** in some matches, otherwise the arm types do not unify.
- **No `!` on u64.** Use XOR with all-ones (`x ^ 0xffffffffffffffffu64`).
- **Capabilities are checked at the innermost call.** Adding a `bh_sys.mono_ns()` call inside `on_sample` required
  `needs { bh_sys.Sys }` on the function that holds the call, not on its caller; the error points at the call expression.
