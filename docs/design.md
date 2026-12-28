# bloodhound design

The profiler itself is specified in [profiler-spec.md](profiler-spec.md), its packages, files and commands in
[profiler-design.md](profiler-design.md), and the measurements behind them in [profiler-stage-a.md](profiler-stage-a.md).
This page has what holds for the whole repository. What the earlier profiler was made of, and what became of each part,
is in [profiler-replaced.md](profiler-replaced.md).

## Principles

1. **Stay out of the target's way.** No ptrace, no injected code, no LD_PRELOAD. The target only pays for what the
   kernel does on its behalf. Decoding, symbolization and unwinding happen on bloodhound's side.
2. **Zero non-Blood dependencies at run time; Blood packages are welcome.** No C, no libbpf, libelf or libsqlite, and no
   LLVM at run time: syscalls are libc extern declarations, BPF programs come from a Blood assembler. We reimplement only
   what nothing in Blood covers. LLVM, strace and perf are test oracles only.
3. **It measures; it does not interpret.** Exact and sampled numbers are told apart, and every loss or reduction is
   recorded and shown.
4. **Agents first.** Short summaries, stable IDs, read-only SQL.

## Packages

`pkg/<dir>`; the package is `bh_<dir>` except where noted.

| Dir | Package | Role |
|---|---|---|
| tool | bloodhound | the program: `run`, `show`, `around`, `diff`, `query` |
| record | bh_record | starts the target held, opens the kernel events, writes the run |
| runlog | bh_runlog | the run directory: writing, reading, recovery |
| names | bh_names | addresses to functions, lines and inlined frames |
| store | bh_store | `totals.db`, stable IDs, read-only SQL |
| remote | bh_remote | a blocked thread's stack read from outside |
| traceid | bh_traceid | the kernel's trace IDs for system calls |
| sys | bh_sys | libc extern declarations, held spawn, ring buffers, signals |
| elf | bh_elf | ELF symbols, build IDs, sections |
| dwarf | bh_dwarf | DWARF 4/5 subprograms, inline chains and line tables |
| unwind | bh_unwind | `.eh_frame` and `.debug_frame` unwinding |
| demangle | bh_demangle | Rust, Blood and a subset of Itanium C++ |
| disasm | bh_disasm | x86-64 text; not used by the program yet |
| bpf | bh_bpf | eBPF probes and session, kept for an admin helper ([ebpf.md](ebpf.md)) |
| bpfasm | bh_bpfasm | BPF instruction assembler and disassembler |
| model | bh_model | what the eBPF session hands back |
| runlog_tool | bh_runlog_tool | test tool: writes and reads run directories |
| record_tool | bh_record_tool | test tool over bh_record |
| names_tool | bh_names_tool | test tool over bh_names |
| remote_tool | bh_remote_tool | test tool over bh_remote |
| traceid_tool | bh_traceid_tool | test tool over bh_traceid |
| elf_tool | bh_elf_tool | test tool over bh_elf |
| dwarf_tool | bh_dwarf_tool | test tool over bh_dwarf |
| demangle_tool | bh_demangle_tool | test tool over bh_demangle |
| disasm_tool | bh_disasm_tool | test tool over bh_disasm |
| unwind_tool | bh_unwind_tool | test tool over bh_unwind, on real perf samples |
| bpf_tool | bh_bpf_tool | test tool over bh_bpf, run in the VM |
| dwarf_fixture | bh_dwarf_fixture | sources the dwarf tests read |
| demangle_fixture | bh_demangle_fixture | sources the demangle tests read |

`fixtures/known` holds programs with known answers, `fixtures/agents` programs with planted causes (tried by
`scripts/agent-test`), and `fixtures/rust` (rfx) and `fixtures/blood/bfx` one set of scenarios in two languages. The
agent skill is `skill/bloodhound/SKILL.md`.

## Conventions

- Blood 0.0.26 through the flake devshell (`nix develop -c <cmd>`). `blood check` and `blood test` from the repository
  root cover every member; `just test` is the full gate. Read `blood guide <topic>` before guessing syntax.
- Every package sets `caps` (least authority); tests get `test_caps`.
- Pure logic takes bytes and values and is tested with made-up inputs; only thin edges touch the system.
- Typed failures, never traps on bad input.
- Tests in `*_tests.blood`; shell checks in `scripts/test.d/<name>.sh`.
- Blood friction in `pkg/<dir>/FRICTION.md`.
- Rust builds use `forge`. Install nothing; use the devshell or `nix shell nixpkgs#<pkg> -c ...`.
