# bloodhound design

bloodhound observes a compiled program (Rust or Blood, built with debug symbols) from the outside. Each run
becomes a directory of Arrow IPC tables plus a compact JSON summary, so an agent can find bottlenecks,
excessive syscalls and unexpected behaviour, change the code, and rerun to compare.

## Principles

1. **Stay out of the target's way.** No ptrace, no injected code, no LD_PRELOAD. The target only pays for
   what the kernel does on its behalf: perf sampling interrupts, and eBPF programs at syscall and scheduler
   hooks. Decoding, sorting, symbolization, unwinding and analysis run on bloodhound's own threads, after the
   run or alongside it, never in the target.
2. **Zero non-Blood dependencies at runtime; Blood packages are welcome.** Reuse Blood std and first-party
   packages (`arrow`, `sketch`, `binfmt` where adequate, `std.compress`, `std.sys.Signals`, ...).
   Reimplement only what is feasible and high value, and what nothing in Blood covers:
   - the capture path and the perf/BPF readers and loader;
   - DWARF `.debug_info`/inline ranges and DWARF 5 line tables;
   - `.eh_frame` CFI unwinding;
   - demangling;
   - the trace data model, and analysis and agent commands.

   We don't reimplement the universe. No C (the old `bh_sys.c` shim goes: syscalls are std-style libc
   extern declarations, `= "syscall"`), no libbpf/libelf/libsqlite, and no LLVM at runtime: BPF programs
   come from a Blood BPF assembler. LLVM and other tools stay as *test oracles* only (`llvm-symbolizer`,
   `llvm-cxxfilt`, `strace`, `sqlite3`, pyarrow/polars).
3. **Degrade, never fail.** Each collector reports whether it ran and why not. Without privileges the perf
   tier still runs; with CAP_BPF + CAP_PERFMON the eBPF tier adds syscall spans, true off-CPU stacks and uprobes.
4. **Agent-first output.** Stable names and finding codes, a compact summary, drill-down IDs, and bloodhound's
   own query commands that return compact JSON. The tables stay readable by polars/pyarrow for ad hoc work.

## Tiers

| Tier | Needs | Gives |
|---|---|---|
| rusage | nothing | wall, user/sys CPU, maxrss, faults, context switches, block I/O (wait4) |
| perf | perf_event_paranoid <= 2 (default) | counters, on-CPU stack samples (frame pointers, or user regs+stack snapshots unwound with .eh_frame), mmap/comm/fork/exit, context switches (off-CPU durations) |
| eBPF | CAP_BPF + CAP_PERFMON (or root) | syscall spans (per event via ringbuf) plus exact in-kernel totals, true off-CPU stacks (sched_switch + BTF offsets), process-tree following (real_parent lineage), uprobe-timed functions |

Default eBPF mode records every syscall as a span (ringbuf) **and** keeps the in-kernel per-CPU totals, so
counts stay exact even when the ring drops events. Drops are reported in the manifest. `--aggregate-only`
skips per-event capture for the lowest overhead. Per-syscall costs are measured in docs/ebpf.md; the observer's own overhead, by tier, is in docs/overhead.md.

Notes from building the tiers:
- Perf tier off-CPU: exact blocked durations come from PERF_RECORD_SWITCH pairs, but the stack is the
  thread's last on-CPU sample stack (an approximation). Context-switch software events fire in kernel mode,
  which `exclude_kernel` (mandatory at paranoid 2) filters out, so the true blocked stack comes only from eBPF.
- NixOS has no `/bin/true`. bloodhound resolves the executable itself and execs it exactly once, keeping argv[0].
- eBPF tests run as root in a KVM VM: `scripts/vm-run -- CMD` (docs/vm.md). Host privileges are never needed
  for tests.

## Features

What the tiers add, and where each is described (docs/tables.md has every column):

- **Syscalls:** per-call spans and the exact in-kernel totals (eBPF); latency sketches for `hist`; the wait each blocked
  thread was in (the state, and the blocking syscall with its first two arguments).
- **Stacks:** on-CPU samples (perf, frame pointers or CFI with `--unwind cfi`) and off-CPU stacks (true blocked stacks with
  eBPF); `lines` gives a function's self samples by source line and by address, `disasm` its machine code, with the samples
  at each address.
- **Locks and causality:** futex spans feed `locks` (contention per lock word) and `links` (which release woke which
  wait); `top --kind locks` ranks them. Blocked time with no release is `unlinked`.
- **Block I/O:** the eBPF tier's block requests (`blockio`), with their latency sketch; `top --kind io`.
- **Processes:** process images with their exec, fork and exit lineage (`processes`); `top --kind processes`, and `--pid`/`--exe`
  filters on every query.
- **Top-down level 1:** `run --topdown` counts one PMU group (docs/topdown.md); `topdown` prints the four fractions with
  their formulas and mux ratios.
- **Binary facts:** `binary FILE` (identity, hardening, debug info, the frame-pointer and CFI coverage), `size` and
  `size-diff` (the section and symbol accounting of two builds).
- **Evidence and agents:** `explain` takes evidence ids (on_cpu:N, off_cpu:N, syscall:N, finding:CODE:SUBJECT) and
  returns the hashes, the reproduce commands and the lines and disasm views; `bloodhound mcp` serves the query commands
  as MCP tools (README.md, "MCP").
- **Exporters:** `export` writes pprof, speedscope or Chrome trace JSON (docs/export.md), read only.
- **Re-seal:** `seal CAPTURE` seals a capture kept with `--keep-raw` again, with the same content as the run's own seal.
- **Facts across runs:** `bench --abba` interleaves two commands (with an A/A block for the noise floor when asked);
  `diff` and `compare` report each metric's spread, ratio, interval and comparability.

## Data model: a columnar star schema

**One clock.** CLOCK_MONOTONIC everywhere, stored as ns from run start (`runs.clock_base_ns` holds the
absolute base).

**Fact tables**, each sorted by (tid, ts):
- `spans`: anything with a duration (syscalls, uprobe-timed functions, test cases, run phases).
  Columns: span_id, tid, start_ns, dur_ns, kind, name_id, parent_span_id, depth, stack_id, plus args (a0..a3, ret).
  Spans nest per thread, so "events in span" is a merge of two sorted lists.
- `samples`: perf on-CPU and off-CPU samples. Columns: ts_ns, tid, cpu, stack_id, weight, event.
- `events`: instants (page faults, context switches, signals, allocations). Columns: ts_ns, tid, kind,
  stack_id, a0..a3.
- `counters`: true time series (RSS, hardware counters, /proc polls). Columns: ts_ns, counter_id, value.

**Dimension tables**, interned once per run:
- `strings`.
- `modules`: build_id, path, load_bias.
- `functions`: mangled and demangled name, and Blood's content hash where it has one.
- `frames`: frame_id → function_id, module_id, file, line, inline_depth.
- `stacks`: a prefix trie of (stack_id, parent_id, frame_id), so a stack is one integer and "all samples
  under F" is a filter on one integer column.
- `threads`.
- `runs`: commit, build_id, argv, environment, kernel, clock base.

**Cross-run diffs** join on stable keys (function name or content hash, syscall number), never on per-run IDs.

## Physical layout: one directory per run

```
runs/<run_id>/
  manifest.json   tables, row counts, per-batch min/max ts (the Arrow footer has no stats, so
                  time-range queries skip batches with this)
  summary.json    headline metrics and findings with stable codes and drill-down IDs
  tables/*.arrow  facts and dimensions: ~64K-row record batches, zstd-compressed, dictionary-encoded kinds
                  and names (Blood `arrow` package, IPC file format)
  sketches/       serialized KLL latency sketches per syscall and function (Blood `sketch` package)
  capture/        raw per-CPU append logs; deleted after sealing unless --keep-raw
```

**Two phases.**
1. **Capture** writes raw append-only logs with no indexes, so the collector thread never falls behind:
   perf ring records, BPF ringbuf records and periodic counter reads, appended per source.
2. **Seal** runs after the run, or in the background during it. It sorts, interns, symbolizes and unwinds,
   encodes the Arrow tables, computes sketches, the manifest and the summary, and runs analysis (findings).

## Querying

Agents query through bloodhound's commands, each returning compact JSON:
- `bench`: N measured runs of a command as a set (per-run metric vectors and per-function shares);
- `top`: hot functions, syscalls and off-CPU, with filters and time windows;
- `diff`: two runs or sets, joined on stable keys (`functions.key`), with each metric's spread, ratio and 95 % interval and
  the comparability (every setting that differs, with both values). It reports facts and decides nothing;
- `explain <stack_id>`: a stack as frames, with file:line and user-code location;
- `hist`: a latency distribution from the KLL sketches;
- `hot-path`: the dominant subtree;
- `report`: the summary;
- `doctor`: which observation tiers work on this host.

These use `arrow`'s readers and filter kernels where they fit. For ad hoc work, polars and pyarrow read the
tables natively (DuckDB through its Arrow extension). There is no database: the run directory and the bench set directory are the output. The optimization loop and the drill-down recipes are in `skill/bloodhound/SKILL.md`.

## Packages (`pkg/<dir>`; package and namespace `bh_<dir>` unless noted)

| Dir | Package | Role | Status |
|---|---|---|---|
| sys | bh_sys | std-style libc extern declarations (syscall, mmap, fork/execve, wait4, ...), ring drains, held spawn (exec path separate from argv), resolve_exe, signal forwarding via std.sys.Signals | done: pure Blood, no C |
| model | bh_model | Capture records, star-schema row types, stack trie, interning, summary types | done |
| elf | bh_elf | ELF symbols (address lookup), build-id, debuglink, compressed sections; header, section and phdr layer from `binfmt` | done (pkg/elf/README.md lists what binfmt lacks) |
| dwarf | bh_dwarf | DWARF 4/5 `.debug_info` (subprograms, inline chains) and DWARF 5 line tables (binfmt only reads lines up to v4) | kept |
| unwind | bh_unwind | `.eh_frame`/`.eh_frame_hdr`/`.debug_frame` CFI unwinding of user register and stack snapshots | done; capture uses it (`--unwind cfi`, docs/ebpf.md) |
| demangle | bh_demangle | Rust legacy and v0, Blood, Itanium subset | kept |
| perf | bh_perf | perf_event attrs and sessions, ring record decoding | kept |
| bpfasm | bh_bpfasm | BPF instruction builder/assembler (typed insns, labels, map refs, helpers), disassembler | done; bpfc + llc deleted |
| bpf | bh_bpf | Probes assembled in memory with bh_bpfasm (no ELF, no llc), maps, BTF offsets, attach, ringbuf syscall spans + exact per-CPU totals | done |
| capture | bh_capture | Raw append logs per source, and the seal pipeline to the Arrow tables, manifest and sketches | done: replaces sqlite + store |
| symbolize | bh_symbolize | Address → frames with elf + dwarf + demangle, per-module caches | kept; mappings are keyed by address alone (a per-process gap, docs/self-observation.md) |
| analyze | bh_analyze | Metrics, findings (stable codes), summary, the facts of diffs, sessions and bench sets, never a judgement | done |
| binfacts | bh_binfacts | Binary facts and size accounting (`binary`, `size`, `size-diff`) over bh_elf and bh_demangle; reads only the file | done |
| disasm | bh_disasm | x86-64 text for `disasm`: the CLI hands it the bytes, DWARF gives the source lines; no capabilities | done |
| bpf_tool | bh_bpf_tool | developer CLI over its package (`out/bpf-tool`), not part of bloodhound | tool |
| elf_tool | bh_elf_tool | developer CLI over its package (`out/elf-tool`), not part of bloodhound | tool |
| dwarf_tool | bh_dwarf_tool | developer CLI over its package (`out/dwarf-tool`), not part of bloodhound | tool |
| demangle_tool | bh_demangle_tool | developer CLI over its package (`out/demangle-tool`), not part of bloodhound | tool |
| unwind_tool | bh_unwind_tool | developer CLI over its package (`out/unwind-tool`), not part of bloodhound | tool |
| dwarf_fixture | bh_dwarf_fixture | the sources the dwarf tests read (built by the scripts, not a package API) | fixture |
| demangle_fixture | bh_demangle_fixture | the sources the demangle tests read (built by the scripts, not a package API) | fixture |
| cli | bloodhound | `run`, `bench`, `top`, `explain`, `hot-path`, `hist`, `report`, `diff`, `doctor` | done; the agent loop is in skill/bloodhound/SKILL.md |

Fixtures: `fixtures/rust` (rfx) and `fixtures/blood/bfx` share scenario names and have strace-measured
expectations. The agent skill lives in `skill/bloodhound/SKILL.md`.

## Conventions

- Blood 0.0.25 via the flake devshell (`nix develop -c <cmd>`). `blood check` and `blood test` from the repo
  root cover every member; `just test` is the full gate. Read `blood guide <topic>` before guessing syntax.
- First-party Blood packages via `blood pkg add`, pinned in `package.lock` at the 0.0.25 tag. Record any
  inadequacy found in a package in `docs/blood-packages.md` with specifics.
- Every package sets `caps` (least authority); tests get `test_caps`.
- Pure logic takes `[u8]`/values and is tested with synthetic inputs; only thin edges touch the system.
- Typed failures, never traps on bad input.
- Tests in `*_tests.blood`; shell-level checks in `scripts/test.d/<name>.sh`.
- Blood friction in `pkg/<dir>/FRICTION.md`.
- Rust builds use `forge`. Install nothing; use the devshell or `nix shell nixpkgs#<pkg> -c ...`
  (Python only through `uv` inline script metadata).
