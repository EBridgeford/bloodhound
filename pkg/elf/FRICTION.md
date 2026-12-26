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
