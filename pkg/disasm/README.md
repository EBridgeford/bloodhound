# bh_disasm

The x86-64 text of instructions, and loops. `bh_store` uses it for `show --code` and to say whether a call is in a loop. Pure Blood, no capabilities. It reads no file:
the caller hands it the function's bytes, and `source_of` reads the DWARF of an ELF it is given.

- `x86.blood`: `decode_text(code, at, base) -> Insn` decodes one instruction; `disassemble(code, base) -> Vec<Insn>` walks a
  whole symbol. `Insn` has `offset`, `len`, `decoded`, `bad`, `len_mismatch`, `mnemonic`, `operands`, `flow`
  (`call`, `jmp`, `jcc`, `ret`), `target_kind` (`branch` for a direct call or jump, `rip` for a rip-relative operand)
  and `target` (the absolute address).
- `loops.blood`: `jumps_around` gives the backward jumps an address lies between, `comes_back` whether execution can return to it.
- `source.blood`: `source_of(e, addrs)`: the innermost DWARF file and line of each address (the first location
  `bh_dwarf.Dwarf.lookup_many` gives), `("", 0)` where DWARF has none. A separate debug file is not followed.
- `x86_tests.blood`: encodings with their mnemonic, operands, length and target.

## Where each fact comes from

- **Length**: `binfmt.decode_instruction` (the instruction boundaries). The text decoder reads its own length and must
  agree with binfmt's: a disagreement is `decoded = false` with `len_mismatch = true`.
- **Mnemonic and operands**: this package. binfmt returns no mnemonic, operands, ModRM or immediates (FRICTION.md), so
  the table here is the decoder's, checked against `llvm-objdump -d -M intel` by `scripts/test.d/disasm.sh`.
- **Bytes it cannot decode**: a byte binfmt reads as length 0 is `bad` (mnemonic `(bad)`, 1 byte). An instruction it
  reads but has no text for is `decoded = false`, mnemonic `(unknown)`, with binfmt's length: never a guess.

## Coverage (Intel syntax, llvm-objdump's mnemonics)

- One-byte: the ALU group, push and pop, movsxd, imul, jcc and jmp (rel8 and rel32), the group 1, 2, 3, 4 and 5 forms,
  test, xchg, mov (all forms, movabs), lea, nop, cdq and cqo, the string moves, compares and stores (with rep and repe,
  repne), ret, leave, int3, hlt, call.
- 0F map: syscall, ud2, cpuid, endbr64 and endbr32, the nop forms, cmovcc, setcc, bt, imul, movzx, movsx, popcnt, tzcnt,
  lzcnt, bsf, bsr, bswap, cmpxchg, xadd, the prefetch hints, fences, fxsave, xsave and clflush, the SSE scalar and packed
  moves and arithmetic (movss, movsd, movups, movaps, movd, movq, movdqa, movdqu, addps and its family, cvt* scalar,
  ucomis, comis, and, andn, or, xor, unpckl, shufps, pshufd), the SSE2 packed-integer ops (pcmp*, p*sub, p*add, pand,
  por, pxor, punpck*, pack*, shifts by immediate, pmovmskb, pminub, pmaxub, pavg*, pmuludq, movntdq), movlps, movhps and
  their pd and sd forms.
- VEX (C4, C5): the 0F map with a v prefix (three-operand forms get their vvvv register); vzeroupper and vzeroall;
  BMI1 and BMI2: andn, blsr, blsmsk, blsi, bzhi, bextr, pext, pdep, mulx, shlx, sarx, shrx, rorx.

Not decoded (`(unknown)`, binfmt's length kept): EVEX (AVX-512, 62), the VEX map 0F38 and 0F3A forms other than BMI,
and the AVX-512 mask instructions (kmov, kortest and the rest, under VEX 41..4B and 90..93, 98..99). A legacy 0F 38 or 0F 3A
opcode is not decoded either.

## Conventions that differ from llvm

- Only mnemonics are checked against llvm; the operand text is this decoder's (Intel order, sizes as `qword ptr`).
  Vector operands print as xmm even for a 256-bit VEX form (L = 1).
- `66 90` is `nop` (llvm's name for the encoding); `lock` and `rep` are part of the mnemonic (`lock or`, `rep movsb`).
- A branch's operand is its absolute target. A rip-relative operand is `[rip + disp]`, with `target` the address it names.

## Tests

`blood test -k disasm` (the decoder: `x86_tests.blood`). `scripts/test.d/disasm.sh` compares every function of three
binaries with `llvm-objdump` through `bh_disasm_tool`.
