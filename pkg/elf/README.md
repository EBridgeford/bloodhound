# bh_elf

An ELF64 little-endian reader in pure Blood, `caps: []`. It depends on one first-party package, `binfmt`
(`blood pkg add binfmt`, 0.1.0), for the header, program-header and section-header decoding; everything else
is ours. It handles ET_EXEC, ET_DYN (PIE and shared libraries) and ET_REL on x86-64 and EM_BPF (247). It is used to
symbolize runtime addresses of Rust and Blood binaries, and to read BPF relocatable objects for the loader.
Corrupt input is an `ElfError`, never a trap: every offset and size read from the file is checked against the
buffer before it is used.

## API (unchanged by the binfmt rebase)

```
Elf.parse(move bytes: Vec<u8>) -> Elf fails { ElfError }
Elf.open(path: str) -> Elf needs { std.sys.Fs } fails { ElfError, std.sys.IoError }
Elf.kind(e) -> Kind                       // Rel | Exec | Dyn | Core | Other { value }
Elf.machine(e) -> u16   Elf.entry(e) -> u64
Elf.sections(e) -> Vec<Section>           // copies; Section { index, name, kind, flags, addr, offset, size, link, info, align, entsize }
Elf.section(e, i) -> Option<view Section>
Elf.section_by_name(e, name) -> Option<view Section>
Elf.section_data(e, i) -> Vec<u8> fails { ElfError }   // decompressed for SHF_COMPRESSED (zlib, zstd)
Elf.segments(e) -> Vec<Segment>           // { kind, flags, offset, vaddr, filesz, memsz, align }
Elf.vaddr_to_offset(e, addr) -> Option<u64>   Elf.offset_to_vaddr(e, off) -> Option<u64>   // PT_LOAD only
Elf.symbols(e) -> Vec<Symbol> fails      // .symtab; Elf.dynamic_symbols(e) for .dynsym
                                         // Symbol { index, name, value, size, kind, bind, visibility, shndx }
Symbol.type_name(s) -> str
SymbolTable.functions(e) -> SymbolTable fails { ElfError }
SymbolTable.lookup(t, vaddr) -> Option<view FuncSym>   // O(log n)
SymbolTable.len(t)   SymbolTable.get(t, i)   SymbolTable.funcs(t) -> Vec<FuncSym>
Elf.build_id(e) -> Option<Vec<u8>>        // NT_GNU_BUILD_ID
Elf.debuglink(e) -> Option<(str, u32)>    // (file name, CRC32)
Elf.relocations(e, i) -> Vec<Reloc> fails { ElfError }   // REL or RELA; Reloc { offset, kind, sym, addend, has_addend }
Elf.reloc_sections_for(e, target) -> Vec<u64>            // REL/RELA sections whose sh_info is target
```

`SymbolTable.functions` takes STT_FUNC and STT_GNU_IFUNC symbols with a section and a nonzero address,
from both .symtab and .dynsym. Sorted by address, one entry per address: GLOBAL/WEAK before LOCAL, then
sized before unsized, then by name. A size-0 entry extends to the next entry's address.
`lookup` returns the last entry starting at or before the address, if that entry is open-ended or the
address lies inside its size; otherwise `.None`.

For a file the caller has mapped, `image.blood` reads the headers without owning the bytes (`Layout.parse`,
`Layout.build_id`, `Layout.offset_to_vaddr`, `decompress`), and `func_index` lists the functions of .symtab (of
.dynsym when there are none) by address with names left in the file, choosing among aliases as llvm-symbolizer does.

## What comes from binfmt, and what is still ours

| piece | owner | why |
|---|---|---|
| `Elf64_Ehdr`, `Elf64_Phdr`, `Elf64_Shdr` decoding, the extended `e_shnum`/`e_phnum`/`e_shstrndx` (SHN_XINDEX) forms | binfmt `parse_elf64` | binfmt covers this and is bounds-checked. |
| the typed refusal when binfmt answers `None` (`table_error`) | ours | `parse_elf64` returns `Option`, with no reason. We name the table that does not fit so truncation stays `Truncated`. |
| ident and e_version checks (`check_ident`) | ours | Keeps `NotElf` and `Unsupported` as typed names. binfmt also checks EI_VERSION, which we now report too. |
| table strictness (`check_sizes`: 64-byte shdr, 56-byte phdr) | ours | binfmt accepts larger entry sizes and reads only the first 64 or 56 bytes. We keep the rule this reader always had. |
| section names (`read_sections`, our `cstr_at`) | ours | binfmt's `section_name` accepts a name with no terminating NUL (see FRICTION.md, entry B1). |
| section data-range checks (`Truncated`) | ours | binfmt does not validate section ranges. |
| `Elf.segments` (converted to our `Segment`) | ours, over binfmt's Phdr | Our Segment drops p_paddr. |
| `vaddr_to_offset` | ours | binfmt's version takes an owned `Elf64File` by value (see FRICTION.md, B3), so it cannot be called on a stored Elf. The semantics match: PT_LOAD, file bytes only. |
| `offset_to_vaddr` | ours | binfmt has none. |
| .symtab / .dynsym iteration, the sorted function table, lookup | ours | binfmt has no symbol-table iteration. |
| build-id and .gnu_debuglink | ours | binfmt has no note or debuglink reader (its PT_NOTE parsing is for GNU properties only). |
| SHF_COMPRESSED (zlib and zstd) | ours, over `std.compress` | binfmt does not decompress. |
| REL / RELA relocation tables | ours | binfmt has none. This stays until bpfasm lands. |
| EM_BPF | ours (constant and relocation reader) | binfmt has no BPF machine support in its ELF reader. |

## Limits

- `sections()`, `segments()` and `SymbolTable.funcs()` return owned copies. Blood refuses a view of an
  owned field even with `from`, so the single-element accessors return views and the slice accessors clone.
- ELF32, big-endian files, and anything but ELFCLASS64 + ELFDATA2LSB + EI_VERSION 1 are `Unsupported`.
- A file with e_shentsize other than 64 (or e_phentsize other than 56, when it has program headers) is
  `Unsupported`. binfmt would accept larger entries; this reader does not.
- Only SHF_COMPRESSED is decompressed. The old GNU `.zdebug_*` form is not recognised.
- Build IDs come from SHT_NOTE sections; PT_NOTE-only files are not searched. Compressed notes are skipped.
- `vaddr_to_offset` uses PT_LOAD segments only, so it is `.None` for ET_REL (which has no segments) and
  for the .bss tail of a segment (memsz beyond filesz).
- Symbol names are decoded lossily (invalid UTF-8 becomes U+FFFD).
- `Elf.open` reads the whole file into memory.
- A file with section headers but e_shstrndx 0 (no name table) is `Corrupt`, as before.

## Tests

- `blood test -k bh_elf`: 12 tests. In-memory images built by a test builder (header-only, BPF ET_REL,
  bad magic, truncation, section-table and name/data corruption, function table with aliases and size rules,
  zlib-compressed section, RELA entries, build-id and debuglink notes), a sweep that truncates the image at
  every length and overwrites every byte with 0, 1, 127 and 255 (each outcome is a typed name, no trap), a
  test that an unterminated .shstrtab name is `Corrupt` (and that binfmt's `section_name` accepts it, which is
  why our name check stays), and this test binary's own `/proc/self/exe` (sections, function table, offset
  mapping round trip).
- `scripts/test.d/elf.sh` (`just test-scripts`): oracle against llvm-readelf, llvm-objcopy, gzip and the
  zstd CLI. Builds fixtures (pkg/elf/fixtures) and bh_elf_tool (pkg/elf_tool, a diagnostic CLI). Checks
  sections, LOAD segments, kind and entry, FUNC/IFUNC symbols and counts for .symtab and .dynsym, lookups at
  function addresses and at the last byte of sized functions, BPF relocations of .relclassifier,
  decompressed .debug_* bytes (zlib), the zstd section, build IDs, and debuglink CRC.
- Fixtures: PIE, -no-pie executable, shared object, zlib debug sections, stripped binary, BPF object.

## Toolchain notes

- `-gz=zstd` does not work in this devshell (ld.bfd and ld.lld are not built with zstd; llvm-objcopy
  cannot write it). The zstd fixture is therefore built by hand: a `zstd` frame (the zstd CLI) behind a
  hand-written Elf64_Chdr with ch_type 2, added with `llvm-objcopy --add-section`, and SHF_COMPRESSED set
  on its header with `dd`. The oracle checks that it decompresses to the source bytes.
- The Nix clang wrapper adds `-fzero-call-used-regs`, which breaks `-target bpf`, so the BPF object is
  built with `NIX_HARDENING_ENABLE=`.

## Performance

Measured with `bh_elf_tool bench` (parse + function table, `--release`, process start included; this machine),
five runs each, before the binfmt rebase (base commit 9940d22) and after:

| file | size | before | after |
|---|---|---|---|
| cargo's `.cargo-wrapped` (PIE) | 36 MB | 52–56 ms | 51–60 ms (35 sections, 37,088 functions) |
| `llvm-exegesis` | 80 MB | 69–79 ms | 67–70 ms (33 sections, 45,565 functions) |

No regression against the 1.5x limit. Header decoding was not timed on its own.

## Layout

- `elf.blood`: errors, header checks, binfmt-backed header and table decoding, sections, segments, data,
  notes, relocations, address mapping.
- `symbols.blood`: symbol tables, the function table and lookup.
- `elf_tests.blood`: unit tests (test builder inside).
- `fixtures/`: C and BPF sources for the oracle.
- `pkg/elf_tool/main.blood`: the diagnostic CLI (`info`, `syms`, `funcs`, `lookup`, `section`, `dump`, `relocs`, `notes`, `bench`).

## Section hashes (`hashes.blood`)

`Elf.section_hashes` gives every SHF_ALLOC section's name, size and xxh64 (seed 0); `Elf.section_hash_of` one section's hash by
name; `fingerprint_of` and `Elf.build_fingerprint` one xxh64 over the loadable sections, with `.note.gnu.build-id` left out (the
build fingerprint of a binary, bh_capture.BinaryId). Debug sections are not loadable and are not hashed.
