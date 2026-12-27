# bh_capture

The capture and seal side of a run (docs/design.md "Physical layout"). Two phases:

- **Capture** (during the run, on the collector thread): `collect` polls the perf sessions and takes each ring's
  whole records into a spool buffer with no decoding (`bh_perf.Session.take`: framed as u32 ring, u32 length,
  record bytes). A spool file (`perf-<n>.bin`) is written at 256 KiB or at each counter tick, through a plain
  open/write/close (not `Fs.write`, which fsyncs). Counter reads (`Capture.tick`) run every counter_ms: the
  session counters, and `rss_kb` from `/proc/PID/statm`, which bloodhound reads. The counter log stays in memory
  and is written at the end (`counters.bin`, 40-byte `CounterRead` records: time, id, value, time_enabled, time_running; meta.txt says `counter_record 40`). A capture from before the times were kept has 24-byte records and no `counter_record` line, and seal reads them with both times 0.
- **Replay / seal** (after the target exits): `replay_live` runs on a second worker and decodes each spool file with
  `bh_perf.decode` as it is published, so only the last file is left at exit. `seal` then turns the decoded
  `Aggregates` and the symbolization into the star-schema tables under `runs/<run_id>/tables/*.arrow` (IPC file,
  zstd, dictionary strings, 64K-row batches) and `manifest.json`. Seal's tables are written by `tables.blood`.
  `functions` carries per-function self and total counts (on-CPU samples, off-CPU ns), computed by seal's trie walk
  (`function_stats`). After a successful seal, `remove_raw` deletes the capture (unless `--keep-raw`).

## API

- `Capture.new(dir, pid)`, `Capture.write_meta(c, phases)`, `Capture.finish_counters(c)`: the capture state.
- `collect(sessions, capture, stop, flushed, poll_ms, counter_ms) -> Collected`: the collector loop.
- `write_faults(dir, fault_ids)`: faults.txt, written before the live replayer starts.
- `replay_live(dir, flushed, finished) -> Replayed`: the live decoder (`Replayed.agg`, `stats`).
- `seal(capture, run_dir, agg, sym, phases) -> Sealed`: writes `<run_dir>/tables`, `sketches/` and `manifest.json`.
- `write_events(run_dir, agg, trie_of) -> TableStat` (events.blood): the events table, sorted by (tid, ts).
- `sketch_of(durs) -> Option<SketchOf>`, `encode_sketch`, `write_sketches(run_dir, kinds, names, durs) -> SketchTally`,
  `read_sketch(bytes) -> Option<SketchRead>`, `sketch_stats(total, kll) -> Option<SketchStats>`, `sketch_file(kind, name)`
  (sketches.blood).
- `phase_origin(phases)`, `sketch_inputs(phases, calls)`: the manifest's origin and the sketches' inputs.
- `write_file(path, bytes) -> bool`: create/truncate and write, no fsync.
- `read_rss_kb(pid)`, `parse_u64(s)`, `batch_count(n)`, `ROWS_PER_BATCH`.

## Run metadata

`meta.blood`: `RunMeta`, the comparability block of manifest.json ("meta"): the tier and collectors, the observation
settings, bloodhound's build-id, the target's path, build-id and size, argv and the host. `seal` takes it and writes it
as the manifest's `meta` (docs/tables.md, "Run metadata"). `plain_meta()` is the block of a plain (unobserved) set.

## Limits

- Sketches: one KLL per (kind, name) of the spans (phase, syscall, function); the sketch package keeps no sum, so the
  exact total is in each file's header (`docs/tables.md` "sketches").
- `--counter-ms` sets the counter period (`RunArgs.counter_ms`, default 100 ms).
- Replay is single-threaded: decoding one run's spool keeps pace with the collector at 999 Hz for the fixtures; it
  is not measured on a 16-CPU host under `threads 8` yet beyond the lost count (0 on rfx threads 8 20000).
- Events: switch-outs (with the preempt flag), forks, exits, execs and page faults (`events.blood`). Signals are not
  recorded.

## eBPF and CFI (ebpf-run)

- **eBPF spool** (`bpf_spool.blood`): `collect` also drains each BpfSession's ringbuf during the run, raw
  (`BpfSession.drain_raw`), into `bpf-<n>.bin` at 256 KiB. Nothing is decoded during the run. The session's drops,
  the bpf stack id to aggregate stack map (`BpfCapture.stacks`) and the off-CPU source are read after the target exits,
  before the session closes (`finish_ebpf` in pkg/cli/collect.blood). `supersede_offcpu` removes the perf tier's
  off-CPU records before the eBPF ones are added.
- **Seal** decodes the spool into the `spans` table (kind `syscall`, nested per thread: `parent_span_id`, `depth`),
  writes `syscall_totals` (the in-kernel counters), labels eBPF off-CPU rows `off_cpu_bpf` and writes the manifest's
  `bpf` and `probes` blocks.
- **CFI** (`cfi.blood`): with `--unwind cfi` the replay thread handles the on-CPU samples itself: each one's registers
  and stack snapshot go to bh_unwind, with the module tables from MMAP2 (one unwinder per pid). The manifest's `unwind`
  block tallies the frames by how they were found. Samples without registers keep their callchain.

## Re-sealing a kept capture (bloodhound seal)

`run --keep-raw` leaves capture/ whole, and `bloodhound seal CAPTURE` rebuilds the run from it into a new run
directory (the same tables, manifest, summary, metrics, findings and sketches, except run_id and the seal time). The
capture is only read. Two files make it self-contained:

- `binaries.txt` (binaries.blood): one line per absolute path the run mapped, `bin <build-id or -> <xxh64 of the file or -> <path>`,
  written before the seal (observe, and a re-seal of a capture that lacks it). `seal --binaries DIR` finds a missing one under
  DIR by build-id, or by content hash when it has none; the content hash is the file's whole-file xxh64.
- `run.json` (`RunFacts`, facts.blood): what the spool does not hold: the run's id, label, argv, cwd, exe, hz, wall
  time, exit status and wait4 rusage, kernel, the final counter reads, the collectors and the run's RunMeta. observe
  writes it before sealing.
- `meta.txt`: the pid, fault ids, counter names, phases and spool totals (as before).

`open_capture` reads both; `replay_capture` decodes the whole spool on the calling thread, with the same decoder and
order as `replay_live`. The re-seal's meta is the capture's, with `resealed_from` set to the original run id.

Refusals are typed (`SealError`, reseal.blood), and each names the piece: a mapped binary that is gone
(`MissingBinary`), a binary whose build-id changed since the run (`Changed`), a capture without run.json or with no
spool line (`NoCapture`), and what cannot be rebuilt (`Unsupported`). A run with the eBPF tier active is refused:
its in-kernel totals, stack map and probes are not kept in the capture (the perf tier and --unwind cfi are kept).

`remove_raw` now deletes run.json and the bpf-<n>.bin eBPF spool with the perf spool, so a normal run leaves no capture/.
Tests: scripts/test.d/reseal.sh (two seals byte-identical, re-seal equal to the run with pyarrow, the refusals, the time).

## Run metadata v2 (`meta.blood`)

`RunMeta` (`bloodhound.meta.v2`) gained `binaries` (BinaryId: the target and each --binary, with their section hashes and build
fingerprint), `inputs` (InputId), `tracepoints` (TracepointId: the format hashes of the eBPF tier's tracepoints) and `env`
(EnvMeta: CPU, governors, turbo, SMT, isolation, affinity, kernel, load, and `env_hash`). `same_code(a, b)` is the verdict piece's
test for "unchanged code": true when every binary's build fingerprint is equal, in the same roles. The manifest's top level has
`schema_version` (`MANIFEST_SCHEMA`, `bloodhound.manifest.v1`) and `throttled`. Collection is in pkg/cli/fingerprint.blood.
