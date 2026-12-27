# bh_binfacts

Binary facts and size accounting for `bloodhound binary`, `size` and `size-diff` (docs/tables.md, "Query output").
Pure Blood over `bh_elf` (the ELF reader) and `bh_demangle`; `caps: [.Fs]` only for reading the file.
It reports facts and never grades them: each reading carries its basis, and each percentage names its base.

- `facts.blood`: `ElfFacts`, built by `elf_facts(e)`: the headers, hardening (RELRO, BIND_NOW, stack flags, PIE,
  __stack_chk_fail, FORTIFY imports, CET), debug info, .comment, Blood markers and the .dep-v0 inventory.
- `eh.blood`: the LEB128 readers, the .eh_frame walk (FDE count and pc_begin coverage) and the frame-pointer prologue sample.
- `dep.blood`: .dep-v0 (zlib via `std.compress`, then JSON via `std.json`).
- `size.blood`: the size rows by section, symbol, crate or file, and the diff of two of them.
- `read.blood`: opening a file (`open_elf`) and the entry points the CLI calls.

The CLI wiring is `pkg/cli/binfacts_cmd.blood`; the identity fields come from `binary_id` in `pkg/cli/fingerprint.blood`.
Tests: `binfacts_tests.blood` (pure readers), and `scripts/test.d/binfacts.sh` (the CLI on C fixtures, checked against
llvm-readelf, llvm-nm and python's zlib).
