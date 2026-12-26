# Blood friction: bpfc

Blood 0.0.23. Each item is a point where the language or stdlib cost time while writing bpfc.

1. `std.os.args()` begins at the first user argument; the program name is not included. The
   guide's example reads `a[0]` as the first argument, but the first version of `main` used `args[1]`
   for the subcommand and printed usage on every call. Repro: `pub fn main() { let a = std.os.args() }`
   run as `prog build x` gives `a[0] == "build"`.
2. Read parameters cannot be moved into an owned result (`moved_read_param`). A helper that
   returns its argument needs `move` on the parameter or `.clone()` at the return. This is the most
   common diagnostic in bpfc; with array literals it also needs a clone on every identifier, because
   an array literal moves its elements.
3. The string interpolation needs braces for field access: `"$s.name"` is refused, `"undefined"` works.
   A literal dollar sign in a string is `$$` (seen in test text that contains `blood$x`).
4. `?` must be propagated or caught at every fallible call; the diagnostic names the failure type
   and the two fixes, which is clear. Inside a test body no `fails` row is needed.
5. A callee's `fails` type must be listed in every caller that does not catch it: adding a new
   failure to a shared helper (here `Failure`) reaches every caller of it.
6. `let mut` is gone; plain `let` is mutable.
7. Operator precedence: `x ?? 0u64 + 7u64` parses as `x ?? (0u64 + 7u64)`. Parenthesise the `??`.
