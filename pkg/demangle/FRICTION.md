# Blood friction: bh_demangle

Blood 0.0.23 (`blood 0.0.23 (#304e45c1, store vintage #ce5d0f30)`). Each entry was checked with `blood check` on
the repro shown.

1. **No byte literals.** Matching on bytes is written as `match b { b'a' => … }` in Rust. Blood rejects it:
   `syntax_error: a string takes double quotes; single quotes hold one character`. Workaround: match on the
   `u32` char value, `match c { 'a' => … }` after `.to_u32()`. The demangler's scanner works on `u32` codes
   (`byte_at`) for this reason.

   ```blood
   pub fn byte_lit(b: u8) -> u64 { match b { b'a' => 1u64, _ => 0u64 } }
   ```

2. **Checked arithmetic is a failure, not an `Option`.** `x.checked_add(1u64)` raises `std.Overflow`, so it must
   be handled with `try`/`catch` or `??`, and a function that returns `Option` cannot use it directly.
   Arithmetic that overflows traps. Workaround: explicit bounds (`MAX_NUM`, or
   `x > (u64::MAX - d) / 62`) before each operation, as in `v0.blood` and `punycode.blood`.

   ```blood
   pub fn checked(x: u64) -> Option<u64> { x.checked_add(1u64) }
   ```
   Result: `unhandled_failure: std.u64.checked_add raises std.Overflow`.

3. **A view of a `Vec` element cannot be returned.** `v[i]` on a `Vec<str>` gives a borrowed view, and returning
   it from a method is refused. Workaround: `v[i].clone()`.

   ```blood
   pub struct Holder { items: Vec<str> }
   pub fn Holder.first(h: Holder) -> str { h.items[0u64] }
   ```
   Result: `view_escapes: borrowed view … (friction:friction.Holder.first)`.

4. **A slice of a local cannot be stored.** `body[a..b]` is a view of `body`, so putting it in a struct or
   returning it is refused, even though a slice of a parameter is an owned `str`. Workaround: `.clone()` each
   slice that is kept (every `let x = y[a..b]` that escapes in `legacy.blood`, `v0.blood`, `itanium.blood`).

   ```blood
   pub struct Wrap { s: str }
   pub fn wrap_suffix(sym: str) -> Wrap {
       let body = sym.clone()
       let suffix = body[1u64..body.len()]
       Wrap { s: suffix }
   }
   ```
   Result: `view_escapes: borrowed view … (friction.wrap_suffix)`.

5. **`$` in a string literal is interpolation.** Symbol names are full of `$` (`_ZN4$RP$E`, `blood$…`). Each
   literal `$` must be written `$$`; a `$` before a letter is an unbound name. The message says so, but test
   and symbol sources must escape every `$`.

   ```blood
   pub fn dollar_in_string() -> str { "a$LT$b" }
   ```
   Result: `unbound_name: `$LT` in a string interpolates LT: write $$ for a literal $`.

8. A `$` in a string literal interpolates the name after it: `"blood$bfx_bfx.warm_spin$94565…"` is refused
   (`unbound_name: $bfx_bfx in a string interpolates bfx_bfx: write $$ for a literal $`). Write `$$` for each
   literal `$` in a symbol name in a test. Found in `identity_tests.blood`.
