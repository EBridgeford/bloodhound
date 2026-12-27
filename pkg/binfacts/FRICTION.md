# Blood friction (pkg/binfacts)

Blood 0.0.23. Each entry is a refusal met while writing bh_binfacts, with a minimal repro.

1. **Ownership of an `if` expression that yields clones.** `let key = if by == "symbol" { dname.clone() } else if by == "crate" { crate_of(dname.clone(), b) } else { cur_file.clone() }`
   is refused: `unsupported ownership: a value that is kept ... must be owned`, reported at the `let`. What compiled:
   assign `key` in each branch, or `push` in each branch (`recs.push(x.clone())`). The error names the wrong spot.

2. **A slice of a `str` parameter cannot be returned.** `fn f(name: str) -> str { name[a..b] }` is refused as a view
   escaping its parameter. `name[a..b].clone()` is accepted.

3. **A fixed array has no `.view_of()`.** `let d = [0xe5u8, 0x8eu8]; uleb_at(d.view_of(), 0u64)` is refused: `no method .view_of on [u8; 2]`.
   Passing `d` to a `[u8]` parameter works.

4. **A `mut` parameter needs `mut` at the call too.** `fn eh_walk(d: [u8], pcs: Map<u64, u64>)` that inserts into `pcs`
   needs `mut pcs: Map<u64, u64>` in the signature and `eh_walk(d, base, mut pcs)` at the call. The first alone is refused
   with `convention_mismatch`. Both messages say what to do.

5. **`try` on a `Result`-returning function that does not `fails`.** `match try open_elf(p)` where `open_elf` returns
   `Result<T, str>` is refused: `this call does not fail: drop the try`. Correct, but easy to write by reflex.

Not friction, but worth knowing: `std.json.decode<T>(text)` with an explicit type argument works, and so does a struct field
default of a nested `@derive(std.Json)` struct (`fp: FpSample = FpSample { ... }`).
