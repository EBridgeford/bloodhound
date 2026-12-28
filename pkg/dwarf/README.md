# bh_dwarf

A pure-Blood DWARF reader. It symbolizes addresses to function, file, line, column and inline
frames. It reads DWARF 4 and DWARF 5 from the `.debug_*` sections of an ELF file, which the caller
extracts. The package has no Blood package dependencies and no ELF dependency, and declares
`caps: []`.

## API

```
Dwarf.load(move s: DwarfSections) fails { DwarfError }   // index the units, lazily parsed
d.lookup(vaddr: u64) -> [Location]                       // innermost frame first; empty if unknown
d.lookup_many(addrs: [u64]) -> [[Location]]              // answers in input order
d.language(vaddr: u64) -> Option<u64>                    // DW_AT_language of the covering unit
```

`Location { function, name, file, line, column, inline_depth }`:

- `function` is `DW_AT_linkage_name` if present, else the plain name.
- `name` is the plain name.
- `file` is the joined path (comp_dir / directory / file) from the line table.
- `inline_depth` is 0 for an out-of-line function. Deeper inlining gives a larger value, so the
  innermost frame has the deepest value.

`DwarfSections` holds the raw bytes of `info`, `abbrev`, `line`, `str`, `line_str`,
`str_offsets`, `addr`, `ranges`, `rnglists`, `aranges` and `loclists`. Sections a unit does
not need may be empty.

`compact.blood` is a second reader for `bh_names`: it works on a mapped file, reduces one unit at a time
(`reduce_unit`) to segments, inlined-call nodes and line rows without a string copied per DIE, and can run on
several threads. Unlike `Dwarf.lookup` it keeps line 0 as it is and ends the inline chain at the first
subprogram, as llvm-symbolizer does.

## Behaviour

- Every DWARF 4 and DWARF 5 form is decoded. Line programs are read for versions 2 to 5.
- Ranges come from `.debug_ranges`, `.debug_rnglists` or the unit's `low_pc`/`high_pc`.
  `.debug_aranges` is used when present to find units.
- Each compilation unit is parsed on first use. `Dwarf.load` only indexes the units.
- Cross-unit `DW_FORM_ref_addr` abstract origins are resolved by parsing the referenced unit.
- Units with no root ranges (rustc code-generation units) are indexed from their line-program sequences
  (`sequence_ranges`, via `UnitIndex.stmt_list`), not by parsing the unit. `Dwarf.warm` parses every unit ahead of
  a lookup; bloodhound calls it from a pool worker while the target runs.
- Corrupt or truncated input returns a `DwarfError` or yields no frames. It never traps.

## Limits

- 64-bit DWARF (initial length `0xffffffff`) is refused with an error.
- Blood's DWARF has no `DW_AT_linkage_name`. Outer Blood frames therefore get their function name
  from the ELF symbol table, not from DWARF. The package does not read the symbol table.
- `dwz` and references into unseen supplementary files are not followed.
- Location lists (`.debug_loclists`) are not read.
- VLIW `op_index` in line programs is ignored.
- Partial and skeleton units are indexed as ordinary units.

## Verification and performance

Checked by `scripts/test.d/dwarf.sh` against `llvm-symbolizer`. Addresses come from each
binary's `.text`.

| binary | addresses | frames with line info | function agreement | file:line agreement |
|---|---|---|---|---|
| C, `-gdwarf-4` | 598 | 721 | 100.00% (721/721) | 100.00% (721/721) |
| C, `-gdwarf-5` | 598 | 721 | 100.00% (721/721) | 100.00% (721/721) |
| Rust | 10296 | 1265 | 100.00% (1265/1265) | 100.00% (1265/1265) |
| Blood | 2964 | 3187 | 100.00% (3187/3187) | 100.00% (3187/3187) |

Function agreement counts exact matches (1203 on Rust, 1158 on Blood). It also counts two accepted
spellings: LLVM's `.llvm.N` suffix (62 on Rust) and Blood's `blood$` symbol form (2029 on Blood).
Frames where llvm reports line 0 count as "no DWARF" and the tool also reports unknown.

Performance: 10,000 lookups on the Rust binary (addresses at stride 28 bytes) take about 8 ms in
`dwarf_tool`, including load, well under the 1 s target.

Unit tests (`pkg/dwarf/dwarf_tests.blood`, helpers in `enc_tests.blood`) build DWARF 4 and DWARF 5
sections byte by byte. They cover LEB128, fixed reads, forms, abbreviations, range lists, DWARF 4 and
5 units with inlining, `lookup_many` order, 64-bit refusal, and every truncation and every
single-byte corruption of the sample sections.

## Line 0 and declarations (locations)

- A frame's `line` is the line-table row at the pc. When that row has line 0 (a compiler artefact), `line_approx` is
  true and the line is the nearest non-zero row of the same function (within 64 rows each way, in its sequence). When
  the innermost frame has no such row, the line is the call site of its inlined callee (`DW_AT_call_file`/`call_line`),
  or its declaration when the function is not inlined. Outer frames keep the call-site lines they had before.
  `scripts/test.d/locations.sh` checks this against `llvm-symbolizer --inlining` on bloodhound's own release build: every
  llvm line agrees with ours, and every llvm line 0 is either approximate here or 0 here too.
- `def_file`/`def_line` are the function's `DW_AT_decl_file`/`DW_AT_decl_line`, followed through
  `DW_AT_abstract_origin` and `DW_AT_specification` (a few levels). A helper with no declaration in DWARF has `""` and 0.

## Scale: the Blood compiler (piece `scale`)

Measured on the self-built Blood compiler (v0.0.23, 149 MB unstripped, 63,928 compilation units, 20.97 MB `.debug_info`),
host load about 2 of 16 CPUs. `Dwarf.load` now parses each abbreviation table once: the 256 tables serve all units, and
before this the load re-parsed a unit's table for each of its units. Output is unchanged: seal's functions, frames, stacks,
samples, threads, spans, counters and events tables are byte-identical to the previous code (`cmp`), and `scripts/test.d/scale.sh`
checks eager (warm) against lazy symbolization on bloodhound's own binary.

| seal of a capture | before (1c209b7) | after |
|---|---|---|
| bfx check, 1.0 s run, 457 samples (wall, RSS) | 0.66 s, 251 MB | 0.36 s, 256 MB |
| 1.9 s run of `check .`, 7,101 samples | 1.37 s, 262 MB | 1.04 s, 266 MB |

The 69 s run (30 fresh checks, 106 MB capture) seals in 12.0 s and 1.02 GB RSS with the new code. The pinned profile of that seal
puts 73 % of samples under `write_run` and 62 % under `bh_analyze.summarize` (39 % `finding_rows`, with `std.text.find`/`contains`
under `is_user_file`); `bh_symbolize` is 14 % and the DWARF index is not in the top rows. So at this size the DWARF walk is no longer
the cost; the analysis and write are. Units parsed on demand were not counted: the package does not expose the count.
