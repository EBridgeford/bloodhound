# Blood friction: bh_sqlite

Blood 0.0.23 (`blood 0.0.23 (#304e45c1)`). Each entry: what happened, and the workaround in this package.

1. **`Bytes` is not in scope without its path.** `fn f() -> Bytes` is refused: `unbound_name: Bytes is not
   bound; did you mean std.bytes.Bytes?`. Workaround: write `std.bytes.Bytes` everywhere.

2. **`mut` is written at every call, even for a local.** `put_varint(out, v)` with `fn put_varint(mut out: ...)`
   is refused: `convention_mismatch ... write \`mut\` at the call`. Workaround: `put_varint(mut out, v)`.

3. **String interpolation takes a plain name.** `"[$p[0]] $p[1]"` does not index `p`; the text after
   `$p` is literal. Workaround: bind `let nm = p[0].clone()` and write `"[$nm] $ty"`.

4. **`$` in a string is always interpolation.** `"blood$app.parse"` is refused: `unbound_name: \`$app\` in a
   string interpolates \`app\``. Workaround: `$$` for a literal dollar.

5. **Unicode escapes are braced.** `"\u00e9"` is a `syntax_error: expected braced Unicode scalar`. Write
   `"\u{e9}"`.

6. **A `catch` must cover every variant of the error enum.** `try { ... } catch { SqliteError.Arity { .. } => ... }`
   is refused with `non_exhaustive_match`. Workaround: add `_ => ?` to pass the rest on.

7. **A `catch` is a statement, not a value of a test expression.** `let r = f() catch { E => true }` is
   refused: `expected (), found bool`. Workaround: `let r = false`, then assign in the arm.

8. **Returning a field of a borrowed parameter is refused.** `fn PageBuf.finish(p: PageBuf) -> Bytes { p.data }`
   gives `view_escapes`. Workaround: take `move p` and destructure: `let PageBuf { kind, base, n, top, data } = move p`.

9. **Storing a read parameter moves or clones it.** `pages.push(page)` with a read `page` is
   `convention_mismatch: the callee keeps this argument`. Workaround: `move page` in the signature and
   `pages.push(move page)`; `.clone()` for `str` fields (`name: name.clone()`).

10. **Fallible std calls need a `fails` row or `?`.** `std.bytes.Bytes.into_str` raises `Malformed`
    (use `into_str_lossy` for generated text), and `std.sys.Fs.write_atomic` raises `IoError` (`?` with
    `fails { std.sys.IoError }` on the caller).

11. **Dependencies need caps on the Dep.** A package that depends on a writer needing `std.sys.Fs` is refused
    unless its `Dep` lists `caps: [.Fs]`: `dependency 'bh_sqlite' requires capability .Fs, not granted`.

12. **`os.args()` leaves out the program name.** `blood run pkg.main -- a b` gives `["a", "b"]`, not the
    binary's path as `argv[0]`.
