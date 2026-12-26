# bloodhound design

bloodhound observes a compiled program (Rust or Blood, built with debug symbols) from the outside and
writes everything it saw to one SQLite file plus a short JSON summary, so an agent can find bottlenecks,
excessive syscalls and unexpected behaviour, change the code, and rerun to compare.

## Principles

1. **Stay out of the target's way.** No ptrace, no injected code, no LD_PRELOAD, no signals. The target
   only ever pays for what the kernel does on its behalf (perf sampling interrupts, eBPF programs that run
   at syscall/scheduler hooks and aggregate in kernel maps). All decoding, aggregation, symbolization and
   analysis happens in bloodhound's own threads, after or alongside the run.
2. **Own the stack.** Everything is Blood except a thin stateless C syscall shim (`pkg/sys/bh_sys.c`) and
   LLVM's `llc` as the BPF backend. No Blood package dependencies (no binfmt, no bsqlite): our own ELF,
   DWARF, demangler, SQLite writer and BPF loader. No libbpf, no libelf, no libsqlite.
3. **Degrade, never fail.** Each collector reports whether it ran and why not (`Collector.detail`). Without
   privileges the perf tier still runs; with CAP_BPF + CAP_PERFMON the eBPF tier adds syscall and
   scheduler detail.
4. **Agent-first output.** Stable snake_case names; one SQLite DB per run; a JSON summary on stdout with
   headline metrics, top syscalls, hot functions and findings with stable `code`s; `--baseline` diffs
   against an earlier summary.

## Tiers

| Tier | Needs | Gives |
|---|---|---|
| rusage | nothing | wall, user/sys CPU, maxrss, faults, context switches, block I/O (wait4) |
| perf | perf_event_paranoid <= 2 (default) | counters (task-clock, ctx switches, migrations, page faults, cycles/instructions/cache/branch misses where the PMU allows), on-CPU stack sampling with user callchains, mmap/comm/fork/exit records, context-switch records |
| eBPF | CAP_BPF + CAP_PERFMON (or root) | per-syscall counts, errors, latency histograms and bytes (raw_tracepoint sys_enter/sys_exit, aggregated in kernel), off-CPU time by stack (sched_switch), process tree following (sched_process_fork), uprobes on named functions |

Privileges on this NixOS host: `kernel.unprivileged_bpf_disabled=1`, `perf_event_paranoid=2`,
`ptrace_scope=1`, tracefs not readable. The eBPF tier therefore attaches by name with
BPF_RAW_TRACEPOINT_OPEN (no tracefs) and is tested as root inside a KVM VM (`just vm-run`).

Notes from building the tiers:
- Perf tier off-CPU: exact blocked durations come from PERF_RECORD_SWITCH pairs, but the stack is the
  thread's last on-CPU sample stack (an approximation). Context-switch software events fire in kernel
  mode, which `exclude_kernel` (mandatory at paranoid 2) filters out, so the true blocked stack comes
  only from the eBPF `sched` probe. Samples carry PERF_SAMPLE_IDENTIFIER so several events share a ring.
- NixOS has no `/bin/true`; fixtures exec `true` from PATH, so PATH-search `openat` counts vary.
- The Nix clang wrapper adds x86 hardening flags that break `clang -target bpf`: use the unwrapped clang
  (`nix/vm.nix` exposes it as `clang-bpf`) or `NIX_HARDENING_ENABLE=`. bloodhound's own probes go
  through bpfc and `llc`, which are unaffected.
- eBPF tests run as root in a KVM VM: `scripts/vm-run -- CMD` (docs/vm.md).

## Data flow

```
bloodhound run -- prog args
  main thread:     spawn prog held before execve (bh_sys.spawn_held) -> open perf events on its pid
                   (enable_on_exec, inherit) -> load+attach eBPF probes filtered to its tgid tree ->
                   release -> wait4 (blocks; gets rusage)
  collector thread: poll perf/BPF ring fds -> drain (bh_sys.*_ring_drain) -> decode records ->
                   bh_model.Aggregates (interned stacks, per-thread, per-syscall)
  after exit:      final drain + read BPF maps -> symbolize unique addresses (bh_elf + bh_dwarf +
                   bh_demangle) -> bh_model.Report -> bh_analyze (functions, metrics, findings)
                   -> bh_store (SQLite) + summary JSON (stdout or --json PATH)
```

## Packages (`pkg/<dir>`, package and namespace `bh_<dir>` unless noted)

| Dir | Package | Role |
|---|---|---|
| sys | bh_sys | C syscall shim + `shareable extern service Sys`: perf_event_open, bpf, mmap, ring drains, held spawn, wait4, poll, clocks |
| model | bh_model | Shared types: `Aggregates` (what collectors write), `Report` and its rows (what everything downstream reads), syscall table |
| elf | bh_elf | ELF64 reader: headers, sections (incl. SHF_COMPRESSED), symbols with address lookup, program headers, vaddr/offset, notes (build-id), relocations |
| dwarf | bh_dwarf | DWARF 4/5 from raw section bytes: line tables (address -> file:line), subprograms and inlined subroutines (address -> inline chain), CU language |
| demangle | bh_demangle | Rust legacy and v0, Blood (`blood$pkg_ns.fn$hash`), plain C; language guess |
| perf | bh_perf | perf_event attr builder, per-CPU sampling + counter sessions on a pid, ring record decoding into Aggregates |
| sqlite | bh_sqlite | Write-only SQLite 3 file writer (tables, views, indexes) in pure Blood |
| store | bh_store | Report -> SQLite schema (one table per Report row type, plus views for agents) |
| analyze | bh_analyze | Derives functions, metrics, findings; builds the summary JSON; diffs against a baseline summary |
| bpfc | bpfc | Blood-to-eBPF compiler driver: `blood build --emit ir` -> extract probe functions -> rewrite helpers, maps, sections, traps -> `llc -march=bpf` -> BPF ELF object; embeds objects as Blood source |
| probes | bh_probes | The eBPF programs, written in the restricted Blood subset bpfc accepts |
| bpf | bh_bpf | BPF loader in Blood: parse BPF ELF (bh_elf), create maps, relocate, load, attach (raw tracepoints, uprobes), read maps and ring buffers |
| symbolize | bh_symbolize | Address -> Frame: mappings + ELF + DWARF + demangle, with per-module caches |
| cli | bloodhound | The `bloodhound` program: run, report, diff, doctor |

Fixtures: `fixtures/rust` (cargo crate, debug symbols, scenario binaries) and `fixtures/blood/*`
(Blood packages with the same scenarios). The agent skill lives in `skill/bloodhound/SKILL.md`.

## Conventions

- Blood 0.0.23 via the flake devshell: `nix develop -c <cmd>` (or direnv). `blood check` and `blood test`
  from the repo root cover every member. Read `blood guide <topic>` before guessing syntax.
- Every package sets `caps` (least authority); tests get `test_caps`. Packages using `bh_sys` depend on
  it with `Dep { name: "bh_sys", source: .Path { path: "../sys" }, allow_ffi: true }`.
- Pure logic (parsers, encoders, analysis) takes `[u8]`/values and is tested with synthetic inputs;
  only thin edges touch the system.
- Typed failures (`fails { ... }`), no panics/traps on bad input: a corrupt ELF or a short ring record is
  a failure or a skip, never a trap.
- Tests: `*_tests.blood` next to the code. Shell-level checks a package needs go in
  `scripts/test.d/<package>.sh` (run by `just test`), never edits to the justfile.
- Friction with Blood (missing features, workarounds, compiler bugs): `pkg/<dir>/FRICTION.md`, one entry
  each with the Blood version and a minimal repro.
- Rust builds use `forge` (cargo's command line). Install nothing; use the devshell or
  `nix shell nixpkgs#<pkg> -c ...`.
