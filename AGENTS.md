# bloodhound

A strace/perf-style observer for compiled Rust and Blood programs, written in Blood
(https://github.com/anomalyco/blood, pinned 0.0.23). Read docs/design.md first: principles, tiers,
data flow, package map and conventions.

## Rules

- Enter the toolchain with `nix develop` (Blood 0.0.23, clang/lld/LLVM 21 incl. llc for BPF, cargo,
  just, strace, sqlite3, jq, qemu). Install nothing; one-off tools via `nix shell nixpkgs#<pkg> -c ...`.
- Own the stack: no Blood package dependencies, no new C beyond `pkg/sys/bh_sys.c` (stateless syscall
  wrappers only). Reimplement in Blood instead.
- Stay out of the target's way: no ptrace, no code injection, nothing that makes the target do work.
- `blood check && blood test` must pass from the repo root; `just test` is the full gate.
- Rust (fixtures) builds with `forge`, cargo's command line (`forge build --release`).
- Before compiling, check `~/.local/state/btrfs-space-warning`; if it exists, stop and report its text.
- Blood friction goes in `pkg/<dir>/FRICTION.md` (version, minimal repro). Run `blood guide <topic>`
  before logging one; the guide often has the answer.
- Write idiomatic Blood (typed failures, services for effects, contracts, ownership), not
  transliterated Rust or C.
