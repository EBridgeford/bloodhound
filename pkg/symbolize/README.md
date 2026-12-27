# bh_symbolize

Turns the raw addresses of a run (`bh_model.Aggregates`) into the symbolized rows of a `bh_model.Report`:
frames (with inline chains), stacks, samples and mappings. It runs after the target exits. Depends on
`bh_model`, `bh_elf`, `bh_dwarf` and `bh_demangle`; caps `[.Fs]`.

## API

```
symbolize(agg: bh_model.Aggregates) -> Symbolized needs { std.sys.Fs }
Symbolized { frames: Vec<Frame>, stacks: Vec<StackRow>, samples: Vec<SampleRow>, mappings: Vec<MappingRow> }
NO_MAPPING                         // the sentinel for "no mapping" (u64::MAX), internal
load_module(path) -> Option<Module> needs { std.sys.Fs }   // ELF, function table, DWARF (or a separate debug file)
hex_of(bytes) -> str                // lowercase hex, as build ids print
symbol_name(funcs, vaddr) -> str    // symbol-table name containing vaddr, "" if none
```

## How an address becomes frames

1. **Pcs.** Each stack position gives a pc: the leaf keeps its address; every other position (a return
   address) uses `addr - 1`, so a call site gets the line of the call (llvm-symbolizer semantics). Each
   distinct pc is resolved once.
2. **Mapping.** The pc's mapping is the latest mapping of the stack's own process (pid) that contains it. A stack
   carries its pid (`Aggregates.intern_stack(pid, ips)`), so two processes that map different images at one address
   each name their own code. pid 0 (eBPF user stacks, which the kernel does not attribute) falls back to any process's
   mappings. A process with no mapping of the address gets a bare frame, never a sibling's name.
3. **Module.** File offset `pc - start + pgoff`, then the vaddr through the ELF's PT_LOAD segments
   (`offset_to_vaddr`). Each module file is opened once per call; its DWARF is looked up in one
   `lookup_many` batch.
4. **Frames.** The DWARF inline chain comes innermost first. Depth 0 is the innermost frame. The outermost
   (out-of-line) frame takes its name from the symbol table when there is one, since Blood's DWARF has no
   linkage name; otherwise from DWARF. Names are demangled (`bh_demangle`): `function` without the hash,
   `symbol` raw, `lang` from the symbol, else from the unit's DW_AT_language.
5. **Separate debug info.** A module with no `.debug_info` is looked up as a separate debug file: by build id
   under `/usr/lib/debug/.build-id/xx/yyyy.debug`, then by `.gnu_debuglink` next to the file, in its
   `.debug/` directory and under `/usr/lib/debug`. A candidate whose build id differs is skipped (when both
   have one). The debuglink CRC is not checked. With nothing found the frame has the symbol table alone.
6. **Unknown modules.** `[vdso]`, anonymous memory and deleted or unreadable files give a frame with
   `module` = the mapping path (possibly "") and an empty `function`. Nothing fails.

Frame ids are dense from 0. A frame is identified by `(addr, pc, inline depth)`: the same address used as a
leaf and as a return address can resolve differently, so it gets two sets of frames. Each frame row keeps the
original `addr`.

## Limits

- A frame's `file`/`line` is the DWARF line of its **pc**. That is where the code is, not where the function
  is declared. For a leaf whose hot instructions come from an inlined library body, the function's own
  file:line is the library line (`rfx::hot_spin` resolves to `uint_macros.rs:2747` in the fixture, where
  llvm-symbolizer agrees). Its declaration line (`main.rs:104`) is not stored. See the requests in the
  cli README.
- Inline frames exist only where DWARF has `DW_TAG_inlined_subroutine`. The fixture's hot leaf has none.
- Only the `.symtab`/`.dynsym` function table is used (no `.eh_frame` unwinding).
- Symbolizing a large module without a warm load costs a DWARF index build on first use (see the cli README's
  overhead breakdown).

## Performance

Measured with `BLOODHOUND_TIMING=1` on the release CLI (`rfx hot`, 1 s at 999 Hz): symbolize 3 to 5 ms
(before the warm pass and the line-sequence index: 24 to 27 ms). `warm_all(paths)` runs in a pool worker during the
run: it loads the target's real path and every `.so` in bloodhound's own map, and parses their DWARF.
`symbolize_warm(agg, Vec<Warm>)` takes those loads, so a warm module is not loaded twice. See the cli README.

## Tests

`blood test -k bh_symbolize` (4 tests): an address in no mapping, a module that is not on disk (path and
offset kept), dedup of frame ids, and `hot_spin` in `out/fixtures/rfx` resolved through its file offset to
`main.rs` (the test builds the fixtures first, else it returns early). `scripts/test.d/cli.sh` checks the
end-to-end symbolization of `rfx` and `bfx`.

## Cost (seal)

- A mapping is found through the index of its pid (`MapIndex`): the mappings of one process, latest first. The answer is the
  same as a scan of every mapping, which took half of the W3 seal's time.
- A slot's frame template depends only on its image and file offset, so the slots of one image at one offset (the same code
  mapped by several processes) share one template: `rep_of` names each slot's template, and only those are resolved.
  The output is unchanged (the frames table is the same bytes).
