# bh_bpfasm

A BPF instruction builder and assembler in Blood, with no LLVM and no C. It replaces `bpfc` and `llc` for
bloodhound's probes: a probe is a function that calls `Asm` methods, and `encode` returns the bytes that
`BPF_PROG_LOAD` takes. The package has no dependencies.

## API

```
Asm.new() -> Asm                                   an empty program (mut methods below)
Asm.label(mut a) -> Label                          a new, unbound label (Label is Copy)
Asm.bind(mut a, l)                                 binds l to the next slot (forward or backward jumps both work)
Asm.slot(mut a, size) -> i64                       a stack slot of size bytes (8-aligned), as a negative offset from r10
Asm.pc(a) -> u64                                   the slot index of the next instruction
Asm.encode(a) -> Vec<u8> fails { AsmError }        the bytes; checks every offset and immediate, labels and helper names
AsmError.message(e) -> str
disasm(code: [u8]) -> Vec<str>                     one line per instruction, in llvm-objdump's text (no offsets or symbols)
```

Registers: `r0()` .. `r10()` (r10 is the frame pointer), or `Reg.new(n) -> Option<Reg>`.

Instructions (all `mut a` methods):

| Group | Methods |
|---|---|
| ALU64 / ALU32 | `alu64_imm(op, dst, imm)`, `alu64_reg(op, dst, src)`, `alu32_imm`, `alu32_reg`, `neg64(dst)`; `AluOp` is `Add Sub Mul Div Or And Lsh Rsh Mod Xor Mov Arsh`; shorthands `mov64_imm`, `mov64_reg`, `mov32_imm`, `add64_imm`, `add64_reg`, `sub64_reg`, `and64_imm`, `lsh64_imm`, `rsh64_imm` |
| Constants | `ld_imm64(dst, v)` (two slots), `ld_map_fd(dst, fd)` (BPF_PSEUDO_MAP_FD), `ld_map_value(dst, fd, off)` (BPF_PSEUDO_MAP_VALUE) |
| Memory | `ldx(size, dst, src, off)`, `stx(size, dst, off, src)`, `st_imm(size, dst, off, imm)`; `Size` is `B H W DW` |
| Atomics | `atomic(size, op, fetch, dst, off, src)`; `AtomicOp` is `Add Or And Xor Xchg Cmpxchg` |
| Jumps | `ja(l)`, `jmp_imm(op, dst, imm, l)`, `jmp_reg(op, dst, src, l)`, and the `jmp32_*` forms; `JmpOp` is `Jeq Jgt Jge Jset Jne Jsgt Jsge Jlt Jle Jslt Jsle` |
| Calls | `call_helper(name)` (by name, from `helper_id`), `call_id(id)`, `call_local(l)` (a BPF-to-BPF call), `exit()` |

Helpers for common sequences (helpers.blood):

- `lookup(map_fd, key_off)` and `lookup_or_jump(map_fd, key_off, miss)`: the key is stored on the stack
  first, and the value's address comes back in r0 (null when absent, which the jump tests).
- `update(map_fd, key_off, val_off, flags)` and `delete(map_fd, key_off)`.
- `zero_slot(off, size)`, and a counted loop: `let top = loop_top(ctr)` … `loop_end(ctr, count, top)`.
- `helper_id(name) -> Option<u64>`: the ids bloodhound uses (listed in helpers.blood, from linux/bpf.h).

## Encoding and checks

Each slot is 8 bytes: code, `(src << 4) | dst`, off (i16), imm (i32), little-endian. `ld_imm64` is two slots.
`encode` refuses (with `AsmError`) a jump whose offset does not fit 16 bits (`OffRange`), an immediate
outside i32 (`ImmRange`, except the two slots of a ld_imm64), a label never bound (`UnboundLabel`), an
unknown helper name (`UnknownHelper`), and a stack frame over 512 bytes (`StackTooBig`). The verifier's
checks (types, bounds, helper signatures) are not repeated here: the kernel runs them at load.

## Tests

`asm_tests.blood` checks encodings against bytes that llvm-objdump shows for the same instructions in the
old probes (pkg/probes/objects/*.lst, removed with bpfc). They cover moves, ALU, stores and loads, calls,
ld_imm64, atomics, forward and backward labels, the error cases, and the disassembler's text for those forms.

## Limits

- Only the instruction forms above. No BTF or CO-RE relocation: field offsets are immediates the caller
  computes (bh_bpf reads them from BTF at open).
- No verifier-log or source map; a refused program comes back with the kernel's log from bh_bpf.
- The disassembler prints what this package emits (and the common forms around them), not every opcode.
- Helper ids are a table of the ones bloodhound uses; `helper_id` returns none for the rest.
- x86_64 pt_regs offsets are the caller's business (bh_bpf reads syscall arguments from them).