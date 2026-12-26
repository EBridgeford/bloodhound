# Blood friction: bh_symbolize

Blood 0.0.23. Entries are written as they were hit.

1. `let mut` is rejected (`old_syntax`): `let` is mutable until it is borrowed. Hit in `run.blood`.
2. `.to_owned()` on a `str` value is rejected (`dot_call`); use `.clone()`. `to_owned` is for a `view str`.
3. `try f()` names one failure type. A call with two (`Elf.open` fails `ElfError` and `std.sys.IoError`)
   needs `try { Option.Some(f()?) } catch { _ => Option.None }` (the wrapper form works; `match try` does not).
4. `std.sys.Fs.exists` raises `IoError`, so a bare call is `unhandled_failure`: write `(exists(p) ?? false)`.
5. There is no `SymbolTable.empty()`. Keep an `Option<SymbolTable>` where the table can fail to load.
6. Moving a field out of a read parameter is `moved_read_param`; a `match` on an owned `Option<Dwarf>` moves
   the Dwarf. Matching `dwarf` once and calling `lookup_many` on the binding works.
