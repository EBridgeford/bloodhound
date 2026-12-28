# Blood friction (pkg/elf)

Blood 0.0.23 throughout. Each entry is a refusal or gap met while writing bh_elf, with a minimal repro.

1. **`let mut` is refused.** `let mut at: u64 = 0u64` -> `old_syntax: let mut was removed; write let instead`.
   Every `let` is mutable until it is borrowed, which reads fine but is easy to get wrong near views.

2. **A view of an owned field cannot be returned, even with `from`.**
   `pub fn Elf.sections(e: Elf) -> view [Section] from { e } { e.secs.view_of() }` -> `view_escapes`.
   The same `from { e }` works for `e.secs.get_view(i)` (returns `Option<view Section>`). bh_elf returns
   owned copies (`Vec<Section>`) from the slice accessors and uses `get_view` for single elements.

3. **`for` does not walk a `view [T]`.** `let ss = e.sections(); for s in ss { .. }` with `ss: view [Section]`
   -> `type_mismatch: a for walks an array, a slice, a Vec or an Iter`. Index loops (`for i in 0u64..v.len()`
   with `v[i]`) work.

4. **`?` on an `Option` inside a `test` body.** `let i = e.section_by_name(".x")?.index` in a test ->
   `type_mismatch: x? returns the empty variant early, so the function must return the same enum`.
   Use `let .Some(s) = e.section_by_name(".x") else { assert false; return }`.

5. **A fresh temporary cannot go to a `mut` parameter.** `append(Vec.new(), move st)` where `append` takes
   `mut out: Vec<T>` -> `convention_mismatch: argument 1 by mut, but this argument is view`. The parameter was
   changed to `move out: Vec<T>` instead.

6. **Struct shorthand from a read parameter needs `move`.** `fn sec(name: str, ..) -> TSec { TSec { name, .. } }`
   -> `moved_read_param: cannot move out of read parameter name`. Write `move name: str` at the signature.

7. **Parameters of a `fails` function that are called from a plain function need `fails` propagated.**
   `fn f(...) -> Vec<T> { g(x) }` where `g` has `fails { E }` -> `unhandled_failure`; the error is easy to lose
   when a `match` arm returns the value of a failing call. `read_symbols(e, i)` inside a `match` needs a `?`.

Not Blood, but hit while testing (recorded in pkg/elf/README.md): the toolchain here cannot write zstd
debug sections (`clang -gz=zstd`: ld.bfd and ld.lld are not built with zstd; llvm-objcopy lacks
LLVM_ENABLE_ZSTD), and the Nix clang wrapper injects `-fzero-call-used-regs`, which breaks `-target bpf`.

## binfmt 0.1.0 (first-party package, Blood 0.0.23)

Found while rebasing the header, section and program-header decoding onto binfmt (`parse_elf64`). Each
entry: what binfmt does, why it matters here, and what this reader did instead.

**B1 (fixed in 0.0.25). `section_name` accepted a name with no terminating NUL.** `binfmt.section_name` reads through
`endian.blood`'s `cstr(bytes, at, cap)`, which answers the whole window when no NUL is found within `cap` instead
of refusing. Repro (`elf_tests.blood`, "binfmt.section_name accepts the unterminated name"): an image whose
.shstrtab's final NUL is overwritten with `X` gives `section_name(.., 2) == .Some(".shstrtabX")`. This reader
refuses that name as `Corrupt` with its own `cstr_at`; binfmt's name is not used.

**B2. `parse_elf64` answers only `Option`.** The refusal carries no reason, so a truncated section table and a
bad magic look the same. This reader keeps its typed refusals: the ident checks run first, and `table_error`
names the table that does not fit when binfmt says `None`.

**B3. `vaddr_to_offset` takes `Elf64File` by value.** A stored `Elf` cannot call it without moving or cloning
its tables. This reader keeps its own `vaddr_to_offset` over its Segment list (same semantics: PT_LOAD, file
bytes only). Request: a `view` parameter, or a `file.phdrs`-only overload.

**B4. Looser than this reader on table sizes.** `parse_elf64` accepts e_shentsize > 64 and e_phentsize > 56 (it
reads only the first 64 or 56 bytes). This reader refuses them as `Unsupported`, as it always has (`check_sizes`).
Not a bug in binfmt; a policy difference.

**B5. Does not check e_version (u32 at offset 20).** Read from the source, not run: only EI_CLASS, EI_DATA and
EI_VERSION (ident byte 6) are checked. This reader checks e_version itself (`check_ident`).

**B6. No section-range validation.** `parse_elf64` does not check that section data lies inside the file (only
`section_bytes` does, when asked). This reader checks every section with data and reports `Truncated`.

Not an inadequacy: the corruption sweep (every truncation and every byte overwrite of an image) produced only typed
outcomes; binfmt did not trap on any of them, so the parse path is safe to keep.

## Fingerprint block (run metadata v2)

8. **`.unwrap()` is refused in code and tests (`dot_call: unwrap`).** `assert ta.unwrap() != tc.unwrap()` in a test is rejected at check time; write `let ta = Elf.section_hash_of(a, ".text")? ?? 0u64` and assert on the value. Blood 0.0.23.
