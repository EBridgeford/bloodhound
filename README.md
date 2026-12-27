# bloodhound

Passive, low-overhead observation of compiled Rust and Blood programs: syscalls, CPU and off-CPU stacks,
counters, scheduling and memory behaviour, and (where the host allows it) eBPF spans and in-kernel totals.
Written in Blood, with no runtime dependencies beyond Blood's std and first-party packages: no C, libbpf,
libelf, SQLite or LLVM at runtime. See docs/design.md.

```sh
out/bin/bloodhound run --label quick -- out/fixtures/rfx hot 100 > /dev/null
out/bin/bloodhound top last --by total -n 5 | jq -c '.rows[] | {name, value}'
```

Build and gate (in the devshell, `nix develop`):

```text
nix develop -c just test                      # the full gate: blood check, blood test, scripts/test.d/*.sh
nix develop -c just build                     # out/bin/bloodhound
```

For agents, the optimization loop (a pre-registered plan, one change, one interleaved session per workload, a verdict that
must hold on a held-out workload, and the anti-overfitting contract) and the drill-down recipes are in
`skill/bloodhound/SKILL.md`.

## Commands

```text
bloodhound run [--out DIR] [--label NAME] [--baseline SUMMARY.json] [--hz N] [--counter-ms N]
               [--no-offcpu] [--fault-stacks] [--keep-raw] [--quiet] [--no-ebpf] [--aggregate-only]
               [--syscall-stacks] [--probe F|BIN:F] [--unwind fp|cfi] [--stack-bytes N] -- CMD ARGS...
bloodhound bench [--runs N] [--warmup K] [--plain] [--abba] [--gate target_wall_ns|counter.cycles] [--out DIR] [--label NAME]
               [run options] -- CMD ARGS... [--vs CMD2 ARGS...]
bloodhound verdict MAIN_SESSION HELDOUT_SESSION
bloodhound top RUN [--kind function|on_cpu|off_cpu|syscall] [--by self|total|count|time] [-n N] [--from-ms MS] [--to-ms MS]
bloodhound explain RUN STACK_ID [--kind on_cpu|off_cpu]
bloodhound hot-path RUN [--kind on_cpu|off_cpu] [--min-pct P] [-n N] [--from-ms MS] [--to-ms MS]
bloodhound hist RUN NAME [--kind syscall|function|phase] [--from-ms MS] [--to-ms MS]
bloodhound report RUN
bloodhound diff BASE CURRENT [--metric NAME] [--force]
bloodhound doctor
```

- `run`: observes CMD (its output passes through) and writes `DIR/<run_id>/` (DIR defaults to `runs/`). Prints the
  summary unless `--quiet`, and exits with CMD's status. eBPF is on by default when the host allows it.
- `bench --abba --vs CMD2`: one interleaved session of two commands (A B, B A, ...), with an identical-code probe, an A/A
  noise floor (`measure.noise_floor`) and a verdict (`faster`, `slower`, `same`, or `inconclusive` with its reason) on one
  gate (`target_wall_ns`, the default, or `counter.cycles`). It writes `DIR/<session_id>/` (session.json, summary.json,
  a/, b/, aa/, diff.json) and prints the summary.
- `bench` without `--abba`: measures CMD `--runs` times (default 10, after `--warmup` 1), observed as `run` does, or with
  `--plain` (rusage only). Writes a set directory `DIR/<set_id>/` and prints its path.
- `verdict MAIN HELDOUT`: combines two sessions on one gate: `faster` only when both are `faster`.
- `top`, `explain`, `hot-path`, `hist`, `report`: the drill-down queries on one run (`RUN` is a run directory or `last`).
- `diff BASE CURRENT`: per-metric verdicts (`better`, `worse`, `same`, `inconclusive`) with 95 % intervals. Timing across two
  separate sets is `NotInterleaved` (no verdict); exact counts still compare exactly. Exit 2 when the observation settings
  differ (`--force` compares anyway, for looking only).
- `doctor`: which observation tiers work on this host, and why.

Run `bloodhound --help` for the full usage text.

## Run directory

```text
runs/<label>-<UTC>-<4 hex>/
  manifest.json      tables, row counts, the run's meta (tier, settings, target build-id, host)
  summary.json       the agent-facing summary: headline, hot functions, findings (first 5), next
  findings.json      every finding
  metrics.json       the flat metric table
  tables/*.arrow     star-schema tables as Arrow IPC files (readable with pyarrow, polars, DuckDB, ...)
  sketches/          latency sketches: phase.setup and phase.target; with eBPF also syscall.* and function.*
runs/last            the id of the newest run made by `run`
```

Bench sets are `runs/<set_id>/` with `set.json` and one run directory per measured run. The raw logs under `capture/`
are removed once the run is sealed, unless `--keep-raw` is given (the eBPF tier currently leaves `capture/bpf-*.bin`).

## Privilege tiers

The perf tier (on-CPU stacks, counters, off-CPU durations) works unprivileged. The eBPF tier (syscall spans and totals,
true off-CPU stacks, uprobes) needs CAP_BPF and CAP_PERFMON, or root. Without them it reports inactive with EPERM in the
run's summary, and the command still runs. `bloodhound doctor` says which tiers work here. This host is unprivileged;
the eBPF tests run in a KVM test VM (docs/vm.md).

## Tests

`just test` runs `blood check` and `blood test`, then every `scripts/test.d/*.sh`. `skill.sh` runs the runnable blocks
of this README, the skill and the docs as written (see the convention in `skill/bloodhound/SKILL.md`). `e2e.sh` runs the
eBPF scenarios in the KVM test VM (docs/vm.md) and needs `/dev/kvm`; it skips that part without it.