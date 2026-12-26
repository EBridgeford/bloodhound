# bloodhound (pkg/cli)

The `bloodhound` program: `run`, `report`, `diff` and `doctor`. Build with `just build` (writes
`out/bin/bloodhound`, release with symbols); `just bloodhound run -- out/fixtures/rfx hot` builds and runs.
Package `bloodhound`, entry `bloodhound.main`. Depends on `bh_sys`, `bh_model`, `bh_perf`, `bh_symbolize`,
`bh_analyze` and `bh_store`.

## Commands

```
bloodhound run [--db PATH] [--json PATH|-] [--baseline SUMMARY.json] [--label NAME] [--hz N]
               [--no-offcpu] [--fault-stacks] [--quiet] -- CMD ARGS...
bloodhound report DB            # the summary of a run, from DB.summary.json
bloodhound diff BASE.json CUR.json
bloodhound doctor               # which tiers work here, as JSON
bloodhound --help
```

- `run`: spawns CMD held before exec, opens the perf session on it, releases it, and blocks in `wait_child`
  while a pool worker polls and drains. Afterwards: final drain, symbolize, build the report, `bh_analyze.derive`,
  `summarize` (with `--baseline` if given), `bh_store.write_report`, then the summary to stdout (`--json -`) or to
  PATH. The exit status is CMD's (128 + signal when killed; 127 when it cannot start; 70 when the DB cannot be
  written). `--quiet` prints no bloodhound messages and no summary to stdout; the files are still written.
- `--db` defaults to `out/bloodhound/<label>-<n>.db` (the first unused n). `--label` defaults to CMD's basename.
- `<db>.summary.json` is written next to every DB, so `report` and `diff` need no SQLite reader.
- `--hz N` sets the on-CPU sampling rate (default 999). `--no-offcpu` drops the switch records.
  `--fault-stacks` adds a page-fault sampling event (stacks for each minor fault).
- `doctor`: kernel release, `perf_event_paranoid`, whether a sampling session opens on a held child, and the
  eBPF tier (reported as `not integrated`).

## The collector

`collect.blood` owns the collector loop. One pool worker opens the perf session(s) on the held child (a linear
session cannot cross the fork), publishes `state` (1 open, 2 failed) and loops until `stop`: it polls the fds of
**every** session in one `bh_sys.poll` call (at most 64 fds, `POLL_MS` = 50 ms, sleeping when there are none),
drains each into one `Aggregates`, and does one final drain after `stop`. Then it reads the counters and the
collector list, and closes every session. The main thread blocks in `wait_child` and sets `stop`.

The eBPF tier slots in as another session of the same shape (fds, drain, read counters, collectors, close),
joining the same poll list. Until it is integrated, `collect.blood` appends `ebpf` as inactive with detail
`not integrated` (`ebpf_seam`). A failed perf open is not fatal: the child is released anyway, and the
collector list says why perf did not run.

## Output

The summary (`bloodhound.summary.v1`) and the DB (`bloodhound.db.v1`) are documented in `docs/schema.md` and
`docs/findings.md`. For agents: `skill/bloodhound/SKILL.md`.

## Overhead

Measured on this host (16 CPUs, kernel 7.4, perf_event_paranoid 2), `rfx hot`, release:

| | median | notes |
|---|---|---|
| bare `rfx hot` | 1027 ms | `scripts/overhead-bench -n 5 -- out/fixtures/rfx hot` |
| `bloodhound run --quiet` | 1094 ms | `--under out/bin/bh-quiet` (5 runs); overhead **5.98 %** in the last `cli.sh` run |

Where the ~65 ms goes (`BLOODHOUND_TIMING=1` prints the phases to stderr):

- **Target perturbation: about 3 ms.** The target runs 1030 ms with observation against 1027 ms bare: the
  999 Hz sampling interrupts and their callchains are cheap.
- **Setup: 2.5 ms.** From the release of the child to the first drain; the perf rings are mapped then.
- **Symbolize: 24 to 27 ms, after exit.** Of which about 18 ms is the DWARF lookup of 19 pcs in `rfx`: the first
  miss in `bh_dwarf` parses every rangeless (code-generation) unit, which rustc puts in most of `rfx`'s
  code (`index_rangeless`; not instrumented inside `bh_dwarf`, but the timing is in those calls). Loading the
  rfx ELF and its symbol table is 4.3 ms, libc 2.6 ms.
- **Fixed cost: about 15 ms.** A trivial target (`true`) takes 16 to 18 ms wall under bloodhound, so the
  process start, session open and close, store and exit cost about that much.

That is above "a few %". The biggest cut is in `bh_dwarf`: a span index that does not parse every rangeless
unit would take most of the 18 ms (see the requests). Symbolization could also move onto the collector thread
during the run (the design allows "alongside the run"); that is not done, because it would need the module
cache to cross the fork.

## Tests

- `blood test -k bloodhound`: 7 argument-parser tests (`args_tests.blood`).
- `scripts/test.d/cli.sh` (run by `just test-scripts`): builds bloodhound and the fixtures, then checks
  `rfx hot` and `bfx hot`, `sleepy 5 40` (off-CPU and voluntary switches), `faults 64` (minor faults), `threads
  4 2000` (five threads), `PRAGMA integrity_check`, every SQL block of `docs/schema.md` against a real run, a
  baseline diff of two `rfx hot` runs (at least 60 % of metrics `same`), exit status 3 from `sh -c 'exit 3'`,
  `report`, `doctor`, `--help`, and the overhead (gated at 15 %).

## Results against the spec

- `rfx hot`: the top self function is `rfx::hot_spin` at 70.1 %, then `warm_spin` and `cold_spin`. Pass.
- `bfx hot`: the three spin functions split 69.9 / 19.8 / 10.3 by total share. **Not as specified:** `spin` is
  inlined into `hot_spin`, so the self share goes to the innermost inlined function `bfx.spin` (99.9 % self), and
  `hot_spin` is its inline caller. The check therefore uses the `functions` table's total shares.
- The `cpu.hot_function` finding for `hot_spin` has a file:line, but it is `uint_macros.rs:2747` (the pc's line in
  core's code), not `main.rs:104` (where `hot_spin` is declared). The check requires only a file:line.

## Limits

- Ctrl-C reaches the target (same process group), but bloodhound has no signal handler, so it dies too and
  writes nothing. Std cannot set a signal disposition; a `bh_sys` no-op catch is needed (see the requests).
- `spawn_held` then `release` consumes the child; a failing release leaves the child held forever. Not
  covered; `release` failures are ignored.
- The perf tier only: no syscall data, no uprobes (`probes` is empty), and off-CPU stacks are approximate.
- Stacks carry no pid, so when two processes map the same address the latest mapping wins.
- `run` writes a summary even when the command could not start (exit 127); `report` then shows it.

## Requests (changes to shared files, not made here)

1. **`bh_sys`:** a call to install a no-op handler for SIGINT (and SIGQUIT, SIGTERM) in bloodhound. Handlers reset to
   the default on exec, so the target still gets the default signal. Needed for "Ctrl-C reaches the target and
   bloodhound still writes its results".
2. **`bh_dwarf`:** `index_rangeless` parses every rangeless unit on the first miss: about 18 ms on `rfx`, which is
   most of bloodhound's overhead. A span index from `.debug_aranges` or a DIE-only scan would avoid it.
3. **`bh_analyze`:** the `file/line` of a function should come from where it is declared (its entry, or
   `DW_AT_decl_file`/`decl_line`) when the hottest frame is inlined library code. Today `rfx::hot_spin` is
   reported at `uint_macros.rs:2747`. Also decide whether self time belongs to the innermost inlined function (as now)
   or to the physical function that contains it (what perf reports); `bfx` shows the difference.
4. **`bh_model`:** if (3) needs the declaration location, `Frame` needs `decl_file` and `decl_line`.
5. **`bh_analyze`:** `data.collector_missing` produces one finding per absent counter, which is noise on every run.
   A single finding listing the missing counters would be clearer.
