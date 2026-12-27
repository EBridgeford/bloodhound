# bloodhound

One tool that shows as much as possible about where a compiled program spends its time.

This is an experiment I've been meaning to run:

1. Performance profiling is spread out across a series of standard tools (perf, strace, heaptrack, etc.).
2. Which makes it annoying, not difficult, just "not trivial", to get a full picture of what's going on.
3. The full picture changes how you optimize code.
   - fn A taking 10% of the time could be a symptom of 1) A being slow, 2) A being called more often than you expect, or 3) A waiting on something.

By making it trivial I hope to unlock the ability for agents to have a much easier time hill climbing performance problems.
```sh
out/bin/bloodhound run --label quick -- out/fixtures/rfx hot 100 > /dev/null
out/bin/bloodhound top last --by total -n 5 | jq -c '.rows[] | {name, value}'
```

## Features

- **Observation:** on-CPU and off-CPU stacks (perf tier, unprivileged), counters, rusage, memory and scheduling; with the
  eBPF tier (root or CAP_BPF and CAP_PERFMON) every syscall as a span with the exact in-kernel totals, true blocked stacks,
  process lineage and block I/O. The tiers and their limits: docs/design.md, "Tiers".
- **Blocking:** futex contention per lock word and the wake links between waits (`top --kind locks`, the `locks` and `links`
  tables); the wait state and the blocking syscall of each off-CPU sample.
- **Code:** per-line and per-address self samples (`lines`), machine code with its samples (`disasm`), inline chains,
  and a top-down level 1 block from the PMU (`run --topdown`, `topdown`).
- **Binaries:** identity, hardening and debug facts (`binary`), and the size accounting of one build or two (`size`, `size-diff`).
- **Agents:** the query commands return compact JSON with evidence ids that `explain` resolves (`on_cpu:N`,
  `finding:CODE:SUBJECT`), as MCP tools through `bloodhound mcp`. The facts only: no verdicts.
- **Comparison:** `bench --abba` runs two commands interleaved, with an A/A noise floor when asked; `diff` and `compare`
  report spreads, ratios, 95 % intervals and what differs between the sides.
- **Export:** pprof, speedscope and Chrome trace JSON (`export`, docs/export.md).
- **Overhead:** what observing costs, by tier and scenario, with intervals: docs/overhead.md.

Build and gate (in the devshell, `nix develop`):

```text
nix develop -c just test                      # the full gate: blood check, blood test, scripts/test.d/*.sh
nix develop -c just build                     # out/bin/bloodhound
```

For agents, the optimization loop (a plan, one change, one interleaved session per workload with its A/A floor, the facts
read on a held-out workload too, and the traps to avoid) and the drill-down recipes are in `skill/bloodhound/SKILL.md`.
bloodhound reports facts; the decision is the agent's.

The Blood compiler as a target (four frozen workloads, what bloodhound adds over `perf` and `blood profile`, the gaps): `docs/blood-compiler-analysis.md`.

## Commands

```text
bloodhound run [--out DIR] [--label NAME] [--baseline SUMMARY.json] [--hz N] [--counter-ms N]
               [--no-offcpu] [--cpu-clock] [--topdown] [--fault-stacks] [--keep-raw] [--quiet] [--no-ebpf] [--aggregate-only]
               [--syscall-stacks] [--probe F|BIN:F] [--unwind fp|cfi] [--stack-bytes N] -- CMD ARGS...
bloodhound seal CAPTURE [--out DIR] [--label NAME] [--binaries DIR]    # re-seal a capture kept with run --keep-raw
bloodhound bench [--runs N] [--warmup K] [--plain] [--abba] [--aa-rounds N] [--out DIR] [--label NAME]
               [run options] -- CMD ARGS [--vs CMD2 ARGS...]
bloodhound compare SESSION [SESSION...]
bloodhound top RUN [--kind function|on_cpu|off_cpu|syscall|fault|processes|locks|io] [--by self|total|count|time|syscall|syscall_stack]
               [--pid N] [--exe SUBSTR] [--stacks FUNCTION] [-n N] [--from-ms MS] [--to-ms MS]
bloodhound explain RUN ID [--kind on_cpu|off_cpu]      # ID: a stack_id, or an evidence id (on_cpu:N, off_cpu:N, syscall:N, finding:CODE:SUBJECT)
bloodhound lines RUN FUNCTION [--kind on_cpu|off_cpu] [-n N]    # a function's self samples by source line and address
bloodhound disasm RUN FUNCTION [--kind on_cpu|off_cpu] [--text] # a function's machine code, with its samples per address
bloodhound hot-path RUN [--kind on_cpu|off_cpu] [--min-pct P] [-n N] [--from-ms MS] [--to-ms MS]
bloodhound hist RUN NAME [--kind syscall|function|phase] [--from-ms MS] [--to-ms MS]
bloodhound report RUN [--pid N] [--exe SUBSTR]
bloodhound topdown RUN                 # the top-down level 1 block (needs run --topdown)
bloodhound diff BASE CURRENT
bloodhound binary FILE                 # a binary's facts: identity, hardening, debug info, CFI coverage
bloodhound size RUN | size-diff BASE CURRENT   # the section and symbol accounting of a build
bloodhound export RUN --format pprof|speedscope|chrome [--kind on_cpu|off_cpu|all] [--pid N] -o FILE
bloodhound doctor
bloodhound mcp                         # the query commands as MCP tools over stdio (see MCP)
```

- `run`: observes CMD (its output passes through) and writes `DIR/<run_id>/` (DIR defaults to `runs/`). Prints the
  summary unless `--quiet`, and exits with CMD's status. eBPF is on by default when the host allows it.
- `bench --abba --vs CMD2`: one interleaved session of two commands (A B, B A, ...). It records whether the two sides are
  the same code, and with `--aa-rounds N` an A/A block gives each metric's noise floor. It writes `DIR/<session_id>/`
  (session.json, summary.json: the facts of every metric, a/, b/, aa/, diff.json) and prints the summary.
- `bench` without `--abba`: measures CMD `--runs` times (default 10, after `--warmup` 1), observed as `run` does, or with
  `--plain` (rusage only). Writes a set directory `DIR/<set_id>/` and prints its path.
- `compare SESSION...`: the sessions' facts side by side (ratios, intervals, n, noise floors, comparability), no combined judgement.
  `verdict` is removed: it prints a deprecation note and runs `compare`.
- `top`, `explain`, `lines`, `disasm`, `hot-path`, `hist`, `report`, `topdown`, `binary`, `size`: the query commands on one
  run (`RUN` is a run directory or `last`); each prints compact JSON.
- `diff BASE CURRENT`: the facts of two sets or runs: each metric's spread, ratio and 95 % interval (its basis says whether
  the sides were paired in one session), the comparability (every setting that differs, both values), and the functions.
  It exits 0 whenever both sides can be read.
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

## MCP

`bloodhound mcp` serves the query commands to an MCP client over stdio (JSON-RPC 2.0, one message per line; methods
`initialize`, `ping`, `tools/list` and `tools/call`). There is one tool per query command (`bloodhound_top`, `bloodhound_explain`,
`bloodhound_lines`, `bloodhound_disasm`, `bloodhound_hot_path`, `bloodhound_hist`, `bloodhound_report`, `bloodhound_topdown`,
`bloodhound_diff`, `bloodhound_compare`, `bloodhound_doctor`, `bloodhound_binary`, `bloodhound_size`, `bloodhound_size_diff`). Its
description is the command's USAGE line, its arguments are the command's operands and options, and its result is the command's
JSON. `run`, `bench`, `seal` and `export` are not tools: they start programs or write files.

Configure it in an MCP client as a stdio server. The runs are read from `runs/` under the server's working directory, so set
the working directory to the project (or pass run directories by path). For Claude Code, in `.mcp.json` at the project root:

```json
{
  "mcpServers": {
    "bloodhound": {
      "command": "/path/to/bloodhound/out/bin/bloodhound",
      "args": ["mcp"]
    }
  }
}
```

Build the binary first (`just build`). Any MCP client that starts a stdio server takes the same command and arguments. The
evidence ids (`on_cpu:N`, `finding:CODE:SUBJECT`) that `top` and `summary.json` print are arguments of `bloodhound_explain`
(docs/tables.md, "Evidence ids"). `scripts/test.d/mcp.sh` drives the server with a scripted session and checks the answers.

## Tests

`just test` runs `blood check` and `blood test`, then every `scripts/test.d/*.sh`. `skill.sh` runs the runnable blocks
of this README, the skill and the docs as written (see the convention in `skill/bloodhound/SKILL.md`). `docs.sh` checks docs/tables.md, docs/design.md and this README against the code. `e2e.sh` runs the
eBPF scenarios in the KVM test VM (docs/vm.md) and needs `/dev/kvm`; it skips that part without it.