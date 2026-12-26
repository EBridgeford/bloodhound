# FRICTION: bh_unwind (Blood 0.0.23)

- **`let mut` is rejected** (see pkg/unwind_tool/FRICTION.md). Mutable state is passed as `mut x` at the call site.
- **Map API naming.** The map type's insert is `std.Map.insert(mut m, k, v)` (a free function that takes the map),
  while `lookup(m, k)` returns `Option<V>`; `Map.new()` needs the value type from the context. Not an error, but the
  two styles sit side by side and are easy to confuse.
- **`try` wraps one failure type**: `let x: Option<T> = try f()` is needed when `f` returns a different error type.
- **No `!` on u64**: use XOR with all-ones for bitwise not.
- **`.None` needs a type annotation** in some match arms.
