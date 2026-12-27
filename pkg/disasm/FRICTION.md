# Blood friction: bh_disasm

Blood 0.0.23. Entries are as they were hit.

1. **binfmt's `decode_instruction` is a length decoder, not a disassembler.** It returns `Instr { len, kind, opcode }`:
   the length; an ISA class (`Option<IsaKind>`, set only for the flagged extensions); and `opcode`, the first opcode byte
   after the prefixes, or for a 0F escape the byte after 0F. It gives no mnemonic, no operands, no ModRM or SIB fields, no
   immediates, and no prefix flags (its `X86Prefixes` is internal). So `pkg/disasm` takes the length from it and the
   text from its own table. Repro: `binfmt.decode_instruction([0x0F, 0x1E, 0xFA, ...], 0)` gives opcode 0x1E and no way to
   tell endbr64 from nop; `[0x48, 0x89, 0xF8]` gives `len 3, kind None, opcode 0x89`, no `mov rax, rdi`. The lengths agree
   with llvm-objdump on every address of bfx, of bloodhound's own functions and of a release build of bfx (EVEX included),
   so the length is the part to keep. Suggested: a text decode (mnemonic, operand kinds, immediate size) next to the length.
2. `try` wraps exactly one failure type. `match try table_batches(dir, "frames", whole_run())` is refused
   (`type_mismatch`: `try` wraps one failure, the call names two: `IoError` and `arrow.Error`). Written as
   `let batches: Option<Vec<arrow.RecordBatch>> = try table_batches(...)`, the checker accepts it. The same for
   `bh_elf.Elf.open` (`ElfError` and `IoError`).
3. A read parameter moved into a struct literal needs `.clone()` or `move`: `fn two(mnemonic: str, ...) -> Two { mnemonic: mnemonic }`
   is refused (`moved_read_param`). Harmless, but every helper that returns a struct built from its string arguments hits it.
4. Fixed-size array literals have no `.view_of()`: `let code = [0xF3u8, 0x0Fu8]; decode_text(code.view_of(), ...)` is refused
   (`dot_call`); the array passes as a `[u8]` argument directly.
