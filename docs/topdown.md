# Top-down level 1 (TMA) in counting mode

`bloodhound run --topdown` counts one PMU group of five events for the whole run (the target and its children, as the
other counters are), and the run summary gets a `topdown` block. `bloodhound topdown RUN` prints it with each formula.
Facts only: the fractions, their counts and each count's mux ratio. The reader decides what they mean.

## The formulas (AMD Zen 4, level 1)

All counts are user-mode (`:u`). Dispatch width is 6 macro-ops per cycle, so the slots of a run are 6 x cycles.

| metric | formula | events (AMD PPR Family 19h core PMC) |
|---|---|---|
| slots | 6 x td_cycles | LsNotHaltedCyc: event 76h |
| frontend_bound | td_frontend_stalls / slots | DeNoDispatchPerSlot 1Ah, umask 01h (NoOpsFromFrontend) |
| bad_speculation | (td_dispatch_ops - td_retired_ops) / slots | DeSrcOpDisp AAh, umask 07h (all sources); ExRetOps C1h |
| backend_bound | td_backend_stalls / slots | DeNoDispatchPerSlot 1Ah, umask 1Eh (BackendStalls) |
| retiring | td_retired_ops / slots | ExRetOps C1h |
| sum | the four above | a fact: 1 minus what the counts leave out |

The base of every fraction is the slots (6 x user cycles of the run), stated in the block's `base` field. `bad_speculation`
can be negative in principle (more retired than dispatched would mean a count skew); the block reports it unclamped.

## Provenance of the tables

- `pkg/perf/pmu_tables.blood` holds the table. The codes are AMD PPR Family 19h values as listed in its header comment.
  They were checked against perf 7.4's own resolution of the same names on the host (`perf stat -vv -M PipelineL1`,
  AuthenticAMD family 25 model 117), and the formulas match perf's PipelineL1 metric. The PPR itself was not re-read for
  this piece: verify the numbers against it before using the table on another model.
- No pmu-tools code or table was copied (it is GPL-2).
- Which CPUs get the table: AMD family 25 (Zen 4) models 16-31 (10h-1Fh) and 96-127 (60h-7Fh). Other AMD models get
  the fallback with the reason "no top-down table for AMD family F model M". Zen 3 and earlier are not covered.

## Intel (not shipped)

No Intel table is shipped, so an Intel run falls back with the reason "no Intel top-down table is shipped". The method
is Intel's (Yasin's top-down method, as Intel documents it), and the formulas for a 4-wide core are:
slots = 4 x CPU_CLK_UNHALTED.THREAD; retiring = UOPS_RETIRED.RETIRE_SLOTS / slots;
bad speculation = (UOPS_ISSUED.ANY - UOPS_RETIRED.RETIRE_SLOTS + 4 x INT_MISC.RECOVERY_CYCLES) / slots;
frontend = IDQ_UOPS_NOT_DELIVERED.CORE / slots; backend = 1 - the other three. Newer cores (Ice Lake and later, 6-wide
from Golden Cove) count slots in a fixed counter and need their own widths. The event codes and the license of Intel's
perfmon event files were not checked in this piece, so no Intel table is shipped. Not run here.

## The PMU budget on this host

Zen 4 has six core PMCs here, and the NMI watchdog takes one (`/proc/sys/kernel/nmi_watchdog` is 1). Measured with
`perf stat`: five events in one group count with no multiplexing, and a six-event group counts nothing
(`<not counted>`). So the top-down group is exactly five events and nothing else can hold a PMC while it runs.

Under `--topdown`:
- the group is open with its leader pinned, so it keeps its five PMCs for the whole run (one group, one mux ratio: 1);
- the cycles and instructions pair is not opened (its PMCs are the group's); the collector says so;
- the on-CPU sampling event is `cpu-clock:u`, not `cycles:u`, because cycles:u would need a PMC the group holds. The
  summary's `run.sampling` names the event; the sampling rate is a time rate, as `--cpu-clock` gives;
- other hardware counters get no PMC and are absent from the counts (software counters and the off-CPU spans are
  unchanged);
- IPC is not in a `--topdown` block (instructions are not counted); the fallback block of a plain run has it.

A plain run (no `--topdown`) keeps the default sampling (`cycles:u`, pinned) and the cycles and instructions pair, and its
`topdown` block is the fallback: `cycles`, `instructions`, IPC, and the reason (`not requested (run --topdown)`).

## Modes of the block

- `level1`: the five counts were read and non-zero. The fractions, the slots, the sum, the counts and their mux.
- `fallback`: not level 1, but cycles or instructions were counted. Those counts, IPC (`instructions / cycles`), and the
  reason (the perf.topdown collector's detail: not requested, the CPU has no table, the group was refused, or the group read
  nothing).
- `absent`: neither was counted; the reason only.

The reason names the cause; the fallback never invents a level 1 value.

## Per process

The counts are per target tree (the pid and its children, by inherit), as every counter of the run is. There is one group
per run, not one per thread, so there are no per-thread top-down values.

## Checks and what they show

`scripts/test.d/tma.sh` runs three scenarios (`scripts/test.d/tma-scenarios.rs`, built with rustc: spin, a dependent
load walk over 256 MiB, and a data-dependent branch with its two arms in calls that are not inlined). Each run's
level 1 is checked against `perf stat -M PipelineL1` on the same program, within 0.02 of the slots (perf multiplexes its
groups, so its values are estimates; in the first comparison the largest difference was 0.004, on spin's retiring).

- spin: retiring about 0.99 (mostly retiring, as expected).
- chase: backend_bound about 0.98 (memory bound, as expected).
- branch: NOT the shape the brief expected. bad_speculation about 0.15 (a minority), frontend_bound about 0.6. The
  script asserts this recorded shape. The reason on this host: the formula counts dispatched-but-not-retired ops as bad
  speculation, and the empty dispatch slots of the refill after a flush are the front end's (no_ops_from_frontend). The
  accounting is perf's, and it is what the counts say; a reader who wants the flush cost as bad speculation needs a
  different count, which this block does not have.

## Commands

```
bloodhound run --topdown -- CMD ARGS      # the counted block (the run's sampling is cpu-clock:u)
bloodhound topdown last                   # the block: mode, reason, the six formulas with values, the counts and their mux
```
