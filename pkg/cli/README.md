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

Measured on this host (16 CPUs, kernel 7.4, perf_event_paranoid 2), `rfx hot`, release, `scripts/overhead-bench -n 7`.
Before and after the polish work, per phase (`BLOODHOUND_TIMING=1` prints them to stderr):

| phase | before | after |
|---|---|---|
| setup (child release to first drain) | 2.5 ms | 2.4 to 2.8 ms (one 8 ms outlier after a build) |
| target wall time under observation | 1030 ms | 1031 to 1037 ms |
| collector tail after exit | not timed | 0.4 to 0.8 ms |
| symbolize, after exit | 24 to 27 ms | 3 to 5 ms |
| analyze | not timed | 0.12 ms |
| store and write (DB + summary) | not timed | 0.4 to 0.8 ms |
| overhead (median of 7, bare vs `run --quiet`) | 5.98 % (cli.sh, 5 runs) | 2.3 to 3.7 % across runs |

What changed: the DWARF line-sequence index (`sequence_ranges`) replaces the parse of every rangeless unit, and a
pool worker loads the target's ELF and DWARF and every `.so` of bloodhound's own map while the target runs
(`bh_symbolize.warm_all`). Then `symbolize` takes a few ms. The default DB name is found by doubling and
bisecting (about 2 log2 n existence checks, not n); with 160 old DBs in `out/bloodhound` a default-name run
took 60 ms, now 28 ms. The summary and `--json` writes are plain writes: the atomic, durable write
(`fsync` twice) cost about 50 ms per run.

**Noise.** The same bench on this host gave 2.3 to 3.7 % in separate runs; one `cli.sh` run measured 5.5 %
while the host was busy. The 3 % gate in `cli.sh` is therefore close to the noise floor. What is left is
mostly the 999 Hz sampling itself (`scripts/test.d/perf.sh` measures about 1.8 % for the perf session alone).
A run that fails the gate should be re-measured before it is read as a regression.

## Signals

`run` blocks SIGINT, SIGQUIT, SIGTERM and SIGHUP in its main thread and reads them from a signalfd
(`bh_sys.SignalForwarder`). The collector polls that descriptor with its perf fds, so forwarding adds no wakeups: the
main thread just blocks in `wait4`. A signal a process sent to bloodhound (kill, a script, a job control signal with
a sender pid) is passed to the held child. A terminal ^C is not forwarded: the foreground group already delivered it to
the target. bloodhound then keeps collecting until the child exits, writes the DB and the summary (`run.signalled = 1`),
and exits with 128 + signal: 130 for INT, 143 for TERM. Checked by `cli.sh`: `sleep 5` with INT or TERM after 0.5 s
exits in about 540 ms with a valid DB and about 515 ms of off-CPU time. A signal already ignored when bloodhound
starts (a background job) is not blocked and stays ignored. Blocking is per thread: the forwarder opens before the
collector thread exists, so the collector inherits the block.

## Tests

## Tests

- `blood test -k bloodhound`: 7 argument-parser tests (`args_tests.blood`).
- `scripts/test.d/cli.sh` (run by `just test-scripts`): builds bloodhound and the fixtures, then checks
  `rfx hot` and `bfx hot`, `sleepy 5 40` (off-CPU and voluntary switches), `faults 64` (minor faults), `threads
  4 2000` (five threads), `PRAGMA integrity_check`, every SQL block of `docs/schema.md` against a real run, a
  baseline diff of two `rfx hot` runs (at least 60 % of metrics `same`), exit status 3 from `sh -c 'exit 3'`,
  `report`, `doctor`, `--help`, SIGINT and SIGTERM to bloodhound (exit 130 and 143 within about 1 s), one execve
  for a PATH program and its `run.exe`, exit 127 for a missing program, the user location and `by_physical` for
  `rfx hot` and `bfx hot`, and the overhead (median of 5, gated at 3 %).

## Results against the spec

- `rfx hot`: the top self function is `rfx::hot_spin` at 70.1 %, then `warm_spin` and `cold_spin`. Pass.
- `bfx hot`: the three spin functions split 69.9 / 19.8 / 10.3 by total share. **Not as specified:** `spin` is
  inlined into `hot_spin`, so the self share goes to the innermost inlined function `bfx.spin` (99.9 % self), and
  `hot_spin` is its inline caller. The check therefore uses the `functions` table's total shares.
- The `cpu.hot_function` finding for `hot_spin` has a file:line, but it is `uint_macros.rs:2747` (the pc's line in
  core's code), not `main.rs:104` (where `hot_spin` is declared). The check requires only a file:line.

## Limits

- `spawn_held` then `release` consumes the child; a failing release leaves the child held forever. Not
  covered; `release` failures are ignored.
- The perf tier only: no syscall data, no uprobes (`probes` is empty), and off-CPU stacks are approximate.
- Stacks carry no pid, so when two processes map the same address the latest mapping wins.
- `run` writes a summary even when the command could not start (exit 127); `report` then shows it.

## Requests (changes to shared files, not made here)

1. **`bh_sys` (done):** signals are blocked and read from a signalfd (`SignalForwarder`); the collector polls it. No polling loop.
2. **`bh_dwarf` (partly done):** rangeless units are indexed from their line sequences, and the warm pass runs during
   the target. A span index from `.debug_aranges` or a DIE-only scan would remove the warm pass's parse entirely.
3. **`bh_analyze`:** the `file/line` of a function should come from where it is declared (its entry, or
   `DW_AT_decl_file`/`decl_line`) when the hottest frame is inlined library code. Today `rfx::hot_spin` is
   reported at `uint_macros.rs:2747`. Also decide whether self time belongs to the innermost inlined function (as now)
   or to the physical function that contains it (what perf reports); `bfx` shows the difference.
4. **`bh_model`:** if (3) needs the declaration location, `Frame` needs `decl_file` and `decl_line`.
5. **`bh_analyze`:** `data.collector_missing` produces one finding per absent counter, which is noise on every run.
   A single finding listing the missing counters would be clearer.
