# bh_unwind

Pure-Blood CFI unwinder for x86-64 ELF modules: reads `.eh_frame` (CIE/FDE, the z/R/P/L/S augmentations and
pointer encodings), `.eh_frame_hdr` (the sorted search table) and `.debug_frame` as a fallback, runs the DW_CFA
rules and DWARF expressions for the CFA and the registers, and falls back to a frame-pointer step when a frame has
no usable CFI. No C, no libbpf, no runtime dependency outside Blood.

## API

- `UnwindTable.from_sections(eh_frame, eh_frame_addr, eh_frame_hdr?, hdr_addr, text_addr)` builds the table of one
  module from its section bytes and addresses (`.debug_frame` tables use the same entry point, see the tests).
- `Unwinder.new(maps)` and `Unwinder.add_map(mut u, Mapping { start, end, bias, table })` register the executable
  mappings of a process. A mapping's bias is the load bias: link address = runtime pc - bias.
- `Unwinder.unwind(mut u, regs, stack, stack_base) -> Vec<u64>` returns the return addresses of one sample, innermost
  first. `Unwinder.frames` also reports, per frame, whether CFI or the frame-pointer fallback produced it.
- `UserRegs` carries rip, rsp, rbp, rbx and r12–r15 with a `known` mask: an unknown register stays unknown.

- `record_row(cie, cie_rec, cie_addr, fde_rec, fde_addr, hdr_addr, pc)` and `hdr_search(hdr, hdr_addr, info, pc)`
  decode one frame description from its own two records, for a caller that holds only `.eh_frame_hdr`
  (`bh_remote`).

## Behaviour

- Parsed FDE rows are cached per table: a sorted index of FDEs (binary search) finds the FDE, and each computed CFI
  row is stored once by link pc (`row_index`), so a repeated pc costs one map lookup.
- A callee-saved slot that cannot be read (below the sampled rsp, e.g. the red zone of a leaf function) makes only
  that register unknown; it does not fail the whole CFI step.
- Bad or truncated data never traps: a parse failure means "no CFI for this pc" and the frame-pointer step is used.

## Measured

Replay of the real rfx samples (`out/unwind-tool`, release build, warm row cache): about 0.9 µs per unwind of
about 10 frames, roughly 0.09 µs per frame. The first pass over the samples, which fills the cache, cost about
1 µs per sample. 100 k samples of 30 frames therefore project to roughly 0.3 s, well under the 1 s target. This
projection is not a measured 30-frame run.

Unit tests: `blood test pkg/unwind` (11 tests: synthetic .eh_frame, .eh_frame_hdr and .debug_frame tables, DWARF
expressions, the red-zone case).

See `FRICTION.md` for Blood friction met while writing this package.
