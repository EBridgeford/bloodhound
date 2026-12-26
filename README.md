# bloodhound

Passive, low-overhead observation of compiled Rust and Blood programs: syscalls, CPU and off-CPU stacks,
counters, scheduling and memory behaviour, and (where the host allows it) eBPF spans and in-kernel totals.
Written in Blood, with no runtime dependencies beyond Blood's std and first-party packages: no C, libbpf,
libelf, SQLite or LLVM at runtime. See docs/design.md.

```sh
nix develop -c just test                      # the full gate: blood check, blood test, scripts/test.d/*.sh
nix develop -c just build                     # out/bin/bloodhound
out/bin/bloodhound run --out runs -- ./my-program args
out/bin/bloodhound top last --by total -n 5
```

## Commands

- `bloodhound run [--out DIR] [--label NAME] [--baseline SUMMARY.json] [--hz N] [--counter-ms N] [--no-offcpu]
  [--fault-stacks] [--keep-raw] [--quiet] -- CMD ARGS...`: observes CMD (its output passes through) and writes the
  run directory `DIR/<run_id>/` (DIR defaults to `runs/`). Prints the summary on stdout unless `--quiet`, and exits
  with CMD's status. eBPF is on by default; `--no-ebpf`, `--aggregate-only` (in-kernel totals, no per-call
  events), `--syscall-stacks`, `--probe FUNCTION` or `BINARY:FUNCTION` (a uprobe, repeatable), `--unwind fp|cfi`
  (CFI unwinding for binaries without frame pointers) and `--stack-bytes N` tune it.
- `bloodhound top RUN [--kind function|on_cpu|off_cpu|syscall] [--by self|total|count|time] [-n N]`: the hottest
  rows of a run, as compact JSON.
- `bloodhound report RUN`: the run's `summary.json`.
- `bloodhound diff RUN_A RUN_B`: metric deltas between two runs, worst regression first.
- `bloodhound doctor`: which observation tiers work on this host, and why, as JSON.

RUN is a run directory, or `last`: the newest run under `runs/` (named in `runs/last`).

## Run directory

```
runs/<label>-<UTC>-<4 hex>/
  manifest.json      the run's inputs, collectors, spool and probe counts (the e2e checks read these)
  summary.json       the agent-facing summary: findings, hot rows, next hints
  tables/*.arrow     star-schema tables as Arrow IPC files (readable with pyarrow, DuckDB's Arrow extension, ...)
  sketches/          empty until the sketch piece lands
runs/last            the id of the newest run
```

The raw logs under `capture/` are removed once the run is sealed, unless `--keep-raw` is given.

## Privilege tiers

The perf tier (on-CPU, off-CPU, counters) works unprivileged. The eBPF tier (syscall spans, in-kernel totals,
uprobes) needs privileges: without them it reports inactive with EPERM in the run's summary, and the command
still runs. `bloodhound doctor` says which tiers work here.

## Tests

`just test` runs `blood check` and `blood test`, then every `scripts/test.d/*.sh`. `e2e.sh` runs the eBPF scenarios
in the KVM test VM (docs/vm.md) and needs `/dev/kvm`; it skips that part without it.
