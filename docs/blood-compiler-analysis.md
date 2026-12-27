# Blood compiler analysis

Status: work in progress. This file holds the write-up of the round that points bloodhound at the Blood compiler
(`compiler/` and `std/` at v0.0.23). Each section is labelled with the piece that produced it. Facts are
measured here; readings of them are marked as the author's reading.

## Trial build

Piece `bloodc`. Scripts: `scripts/bloodc/build` (builds, idempotent), `scripts/bloodc/README.md` (layout),
`scripts/test.d/bloodc.sh` (gate). Everything lives outside the repository in `~/.cache/bloodhound/bloodc/`:
`src/` (the clone, read-only for us), `out/` (the build), `runs/` (observation runs). Host for every number below:
Linux 7.4.0 x86_64, 16 CPUs, 27 GiB RAM. Other workers were building and testing on the same machine during the
cold build, so its wall time and CPU share are not isolated.

### Source and toolchain

- `git clone https://github.com/anomalyco/blood` into `src/`, then `git checkout v0.0.23`. `v0.0.23^{commit}`
  is `f3fc22cb0beab5bef698feaf274a7d472deb61af`, as the brief says. HEAD is detached at the tag.
- `diff -rq --exclude=.git src /nix/store/0sr3msv2256z2pwsaiw2ikq2dv7087gd-source` prints nothing (exit 0): the
  clone and the nix-store copy are identical.
- Installed toolchain: `blood --version` prints `blood 0.0.23 (#304e45c1, store vintage #ce5d0f30)`. `blood` is a
  bash launcher (`/nix/store/8857rpf3...-blood-0.0.23/bin/blood`) that prepends clang-wrapper and lld to `PATH` and
  execs `libexec/blood/blood`.
- What the hashes are (read from `compiler/drive/cli.blood`, `render_version`): the first is the short hash of the
  compiler's own image (binary identity) of that build. The second is the store vintage: a digest of the identity
  domains and wire formats, which is the same for both builds. So `#304e45c1` names the installed binary, and
  `#c55d3b67` names the self-built binary from the same source; they differ because the binaries differ.
  `#ce5d0f30` says the on-disk formats are the same.

### Build

Command (recorded in `out/build.json`):

    blood --db $B/out/db build blood.drive.main --release --opt 3 --lto off --pgo off --symbols -o $B/out/blood
    env BLOOD_JOBS=2 BLOOD_CPU=x86-64-v3 BLOOD_OBJ_CACHE=0    (set around the build)

- The release script (`tools/build-linux-compiler-release.sh`) builds with a pinned v0.0.22 seed
  (`.github/release/seed.json`). The trial did not need a seed: the installed 0.0.23 builds `blood.drive.main`
  directly, so the seed path was not used and the release script itself was not run.
- Settings are the release script's codegen settings: LLVM `-O3` (`--opt 3`, `--release`), `x86-64-v3`, ThinLTO off,
  PGO off, `BLOOD_JOBS=2`, `BLOOD_OBJ_CACHE=0`, plus `--symbols`; no strip. The release script's other steps
  (glibc 2.28 sysroot, packaging, gate) are not part of this trial.
- `--db` points at `out/db`, so the clone gets no `.blood` store. The clone's `git status` stays clean.

Cold build (first build, empty `out/db`), GNU time `-v`:

| | value |
|---|---|
| wall | 6:35.30 |
| user / sys | 764.33 s / 32.81 s |
| CPU share | 201 % (2 jobs) |
| peak RSS | 11,522,672 KB (11.0 GiB) |
| minor faults | 10,911,594 |
| output | `out/blood`, 149,110,368 bytes, unstripped, build-id `a0cc8e87...` |

The release script's header keeps peak RAM "under ~8 GiB" for `BLOOD_JOBS=2`; this cold build peaked at 11.0 GiB
on this host, with one run and other load present.

A second build of the same key (the compiler's own db warm) took 18.2 s wall and 5.3 GB RSS; `out/build.json` holds
this second record, since the script overwrites its compile stage. Its numbers are warm-cache numbers, not cold ones.

Std-store, built with the new compiler (`blood build --std-store out/std-store`): 23.8 s wall, 73.8 s user,
1.36 GB RSS, 383 source files sealed into `sysroot.k2` plus `k2-std/` (36 files, 196,474,042 bytes).

### Things that broke, and the fix

1. **Link fails without `BLOOD_CC`.** The self-built binary, run from the devshell, fails both the std-store seal
   (`dev runtime: ... provider link`) and `build` of a program with `ld.lld: error: cannot open crtendS.o` and
   `crtn.o`, and `-lgcc_s`. The dev link runs with the inherited environment minus `CC_SCRUBBED_ENV` (`compiler/drive_core/toolchain/link_toolchain.blood`, `cc_scrubbed_env`),
   so the nix clang wrapper loses its `NIX_*` setup and the unwrapped `clang-21` cannot find glibc's crt files.
   Setting `BLOOD_CC=$(command -v clang)` (the nix clang wrapper) fixes both. The installed launcher links without
   it; I did not find out why (its package may bake in the wrapper path). The script sets `BLOOD_CC` for the std-store
   step and records it.
2. Running the self-built binary outside the devshell fails with `could not start clang`: it needs clang on `PATH`
   (`BLOOD_CC` also fixes this).
3. The first std-store attempt wrote into `std-store.new` and left it behind; the script removes it on each run.

### Checks

- `out/blood --version` → `blood 0.0.23 (#c55d3b67, store vintage #ce5d0f30)`.
- Own store: `BLOOD_STD_STORE=out/std-store out/blood --db out/db-fix check fixtures/blood/bfx` → `ok: check`.
- Build: `BLOOD_CC=<clang> BLOOD_STD_STORE=out/std-store out/blood --db out/db-fix build fixtures/blood/bfx --release --symbols -o out/bfx-selfbuilt` → ok; the output is **byte-identical** to the same command run with the installed `blood` (`cmp`: 0 differing bytes).
- No `BLOOD_STD_STORE`: `check` → `ok: check`. `strace -f -e trace=openat` shows the self-built binary opens
  `out/std-store/sysroot.k2` by default (the store next to the binary). The installed launcher did not open
  `~/.cache/blood` std-store files in the same strace, so its store is elsewhere (not traced further).

### Coverage and size

| | self-built `out/blood` (unstripped) | installed `libexec/blood/blood` (stripped) |
|---|---|---|
| file size | 149,110,368 B (142.2 MiB) | 52,804,456 B (50.4 MiB) |
| `.text` | 40,363,872 B (0x267e760) | 46,033,032 B (0x2be6888) |
| `.eh_frame` / `.eh_frame_hdr` | 1,968,980 B / 386,924 B | 264 B / 76 B |
| `.debug_*` total | 86.8 MB (info 20.97 MB, line 17.95 MB, loc 28.83 MB, ranges 17.25 MB, str 1.5 MB, abbrev 0.29 MB) | none |
| `.symtab` / `.strtab` | 4,034,928 B / 8,906,984 B | none |
| FUNC symbols | 55,365 (`llvm-readelf -sW`) | 0 in `.symtab`; 148 FUNC in `.dynsym` |
| DWARF functions | 49,620; 49,617 with a location (99.99 %) | none |
| DWARF line entries | 2,456,758 (1,184,094 is_stmt) | none |
| `.text` covered by DWARF function bytes | 41,387,332 B = 102.5 % of `.text` (over 100 % because `llvm-dwarfdump --statistics` counts function bytes, which overlap; reading: use the function count, not this ratio) | 0 |

Share of FUNC symbols that have DWARF lines: 49,617 / 55,365 = 89.6 % (the two counts come from different tables,
so this is indicative).

### Stack completeness

- **Frame pointers.** Self-built: of 48,422 symbol-labelled code blocks (`llvm-objdump -d`, labels from `.symtab`),
  38,484 (79.5 %) start with `push %rbp; mov %rsp,%rbp` in their first two instructions, 9,938 do not, and none
  push `%rbp` without the `mov`. Installed (stripped, no labels, so this is over all `push %rbp` sites): 47,144 of
  47,585 (99.1 %) are followed by `mov %rsp,%rbp`. Method differs, so the two shares are not directly comparable.
- **`.eh_frame` FDEs.** Self-built: 48,364 FDEs (one CIE) whose PC ranges cover 39,203,139 of 40,363,872 bytes of `.text`
  (97.1 %), by `llvm-dwarfdump --eh-frame` ranges merged. Installed: **8 FDEs**, so its CFI covers almost nothing; unwinding
  of the installed binary has to rely on frame pointers.

### Observations (`bloodhound run`)

Built `out/bin/bloodhound` in the worktree with `blood build bloodhound.main --release --symbols` (installed blood).
Each target: `check fixtures/blood/bfx` with a fresh `--db`, observed with `bloodhound run --out $B/runs`:

| | self-built `out/blood` | installed `blood` |
|---|---|---|
| run id | bloodc-self-check-20261227T055126-d2ae | bloodc-installed-check-20261227T055128-938a |
| exit | 0 | 0 |
| bloodhound wall / target wall | 1060.7 ms / 456.2 ms | 376.4 ms / 372.3 ms |
| on-CPU samples | 493 | 434 |
| unnamed on-CPU leaf share (`blood+0x...` or hex) | **0 %** | **87.1 %** (378 of 434) |
| stack depth p50 / p90 / p99 / max | 31 / 45 / 62 / 75 | 22 / 35 / 56 / 68 |
| stacks reaching `main` | 38.7 % | 0.2 % |
| stacks reaching a thread start (`start_thread`, `clone3`, PoolTasks) | 70.8 % | 59.2 % |
| stacks reaching `main`, `_start` or a thread start | 100 % | 59.5 % |
| drops | 0 | 0 |

Notes on these numbers, as facts: one run each, 0.4–0.5 s long, so 430–500 samples and no repeat, which is far too few
for a comparison. The unnamed share for the release binary (87 %) is in line with the 54 % selfobs saw on its own
release, but these are different targets. On the self-built binary the top self-time functions are named
(`std.hash.g4_mix` 9.3 %, `__memcpy_avx512_unaligned_erms`, `std.hash.g8`, `bind.Pack_for_u64`). Thread frames
on the self-built binary include `std.tasks.PoolTasks_*`, so the check runs part of its work on pool workers.

### Self-profiling (`blood check --self-profile*`)

Run on `check fixtures/blood/bfx` (fresh db each time, `BLOOD_STD_STORE` set). Wall of the check about 400–444 ms.

- `--self-profile` (text, stderr): a header line (`profile: wall 444.171 ms, stages 443.092 ms, 355 calls in 17 stages, unattributed 1.079 ms`),
  `asks`, `rss` per stage, a table (`stage ms % calls avg max hits/misses MiB rss`), the query counters
  (`query check (ms): pool=39.283 ...`), and `slowest 8`. Aggregates only, no time axis.
- `--self-profile-json` (stderr): one JSON object, keys `profile, mode, top_k, wall_ns, stage_ns, unattributed_ns, stages,
  query, asks, alloc, peak_rss_bytes, slowest`. `stages` holds `stage, calls, total_ns, max_ns, hits, misses, bytes, rss_delta_bytes,
  rss_peak_bytes, allocs, alloc_bytes`. Aggregates per stage; no timestamps, no thread id.
- `--self-profile-trace FILE`: Chrome trace JSON (`{"traceEvents": [...], "metadata": {...}}`), 14 `X` complete spans,
  19 `C` counter events (RSS MiB), 2 `i` instants (`cli.start`). Example: `{"name":"discover","cat":"stage","ph":"X","ts":51,"dur":271,"pid":1057819,"tid":1,"args":{"rss_mib":15.8,...}}`.
  Only `tid` 1 appears, so it is one logical thread. The file is written mode 0600. Spans are disjoint or nested
  (0 partial overlaps across the 14 `X` events), so the stage sub-spans nest in time.
- **Clock.** Timestamps are integer microseconds relative to `RunProfile.origin_ns`, which is `std.perf.now_ns()`
  (`CLOCK_MONOTONIC` on Linux, the same clock family bloodhound's samples use: its `ts_ns` values are about 46,944 s,
  i.e. time since boot). The trace does not write `origin_ns` itself, so it is relative only.
- **Aligning with bloodhound samples.** Possible, but not from the files alone. It needs the absolute `origin_ns`
  (one `u64`), which would be added to the trace metadata or to the JSON, plus `tid` mapping to OS threads (the trace uses
  a logical tid). With the origin, each `X` span becomes a bloodhound span on the CLOCK_MONOTONIC timeline next to
  `samples`; the stage names are compiler stages, not symbols, so they would need the same `stage` vocabulary in
  bloodhound. Not built here (as the brief asks).

### Build of the observed binary, what it means for the analysis

- Stacks are complete through frame pointers on the self-built binary (79.5 % of blocks by the prologue test above),
  with DWARF for names and lines. The stripped installed binary gives 87 % unnamed leaves and almost no `main`.
  Reading (the author's): profile with `bloodc`'s self-built binary, not the installed one, for names.
- The `.eh_frame` of the installed release has 8 FDEs. A CFI-based unwinder cannot be used on it; frame pointers are the only route.

## Reproduce

    nix develop <worktree> -c scripts/bloodc/build           # clone, build, std-store, out/build.json
    nix develop <worktree> -c scripts/test.d/bloodc.sh       # gate: syntax, hash of out/blood, --version

## Workloads

Piece `workloads`. Scripts: `scripts/bloodc/inputs` (the frozen set), `scripts/bloodc/common.sh`, `scripts/bloodc/w1` to `w4`
(prep and run), `scripts/test.d/bloodc-workloads.sh` (gate). Pin: `scripts/bloodc/inputs.pin`. Host for every number: Linux
7.4.0 x86_64, 16 CPUs, 27 GiB RAM. Load is given beside each series (`/proc/loadavg`, 1 minute, before the run); other
workers were building on the same host.

### Frozen inputs

Content-sha `47175141fba263faff11bc760968e2346e81b470501392295b4c130c7834cb43` (`inputs.pin`), in
`~/.cache/bloodhound/bloodc/inputs/<sha>/`, read-only, 272 source files and 473 package files, MANIFEST 786 lines.

- `compiler/blood`: the trial build, copied (149,110,368 bytes, sha256 `fa6abb6a…`). `compiler/build.json`: the trial record, copied unchanged.
- `compiler/std-store/`: **built by the frozen compiler** into the set (`blood --db <scratch> build --std-store`, from the
  clone at v0.0.23, `BLOOD_CC` = the devshell clang). 188 MB.
- `bloodhound/`: `git archive 1c209b79395dfaccbb7cf77a81a943d2071fb0d5` (no `.git`).
- `pkg-cache/`: the vendored Blood package cache: `~/.cache/blood/v1/pkgs` at creation minus `ffi-symbols`, 30 MB. It
  holds the four official packages `package.lock` names (arrow, binfmt, lz4, sketch, from `anomalyco/blood` at v0.0.23)
  and their Git mirror (`pkgs/git`). No member imports them. Every workload runs `BLOOD_OFFLINE=1`.
- `w2/edit.patch`: one line, `pkg/elf/elf.blood:107`, `in_range`: `off <= len` becomes `off < len`. `in_range` is a leaf
  (one expression, calls nothing) in `elf` (1,137 lines), and `le_at`, the note parser and the section reader call it. A
  one-line change to a leaf body is what a developer makes most often, and a check after it is the warm loop.
- `workloads.json`: the verbs, targets and reasons. W4 is `pkg/analyze`, the package with most tests of those timed (57).

**Provenance, resolved by a re-freeze.** The first set (`7382b88e…`, kept read-only under
`~/.cache/bloodhound/bloodc/inputs-superseded/`) froze an `out/blood` (`9424f8f8…`, 149,108,360 bytes) that someone had
rewritten at 01:00:17, after the trial record (00:50:39, `47e28a25…`). No record explains the rewrite. The trial's
`out/std-store` would not load with it (`the K2 sysroot manifest does not match this compiler at byte 0`). The lead then
rebuilt with `scripts/bloodc/build --force`, giving `fa6abb6a…` (149,110,368 bytes, build-id `f410d141…`). The set was
re-made from that build, with `record_matches_copy: true` in `compiler/provenance.json`. The build script now leaves
`out/blood` read-only.

Self-builds of one source with one command are **not byte-reproducible**: three builds gave three sha256s. The loaded
code is identical, though. Between the superseded copy and the current one, `.text`, `.rodata`, `.data.rel.ro`, `.data`
and `.eh_frame` are byte-identical, and the build-id note and the non-loaded sections differ. The std-store accepts only
the exact binary that sealed it, so every rebuild needs its own store. The bare numbers below were measured on the
superseded copy, which has the same loaded code.

### Cache state of each workload

Every workload sets these in its env file (written by `prep`, sourced by `run`), so no compiler cache is shared with the
host or another run. A "cold" scratch has every cache empty except the store and the vendored packages.

| Cache or store | Env / flag | Default (global) location, and source | Workload setting |
|---|---|---|---|
| Workspace state (incremental query cache under `v1/ws/<key>`, `v1/locks`, `v1/tmp`, `v1/bin-id`) | `BLOOD_CACHE_DIR` (highest precedence) | `$XDG_CACHE_HOME/blood` or `$HOME/.cache/blood`: `compiler/host/cache_paths.blood:150` (`CacheEnv.select`); `compiler/drive_core/paths.blood:1223` (ws), `:1412` (locks), `:1414` (tmp) | `$DIR/cache` (empty) |
| Package cache (official packages and receipts, Git mirror, `ffi-symbols`) | `BLOOD_PKG_CACHE` | `v1/pkgs` under the cache root: `compiler/host/cache_paths.blood:197` (`PACKAGE_CACHE_SUBDIRS`), `compiler/drive/cache/roots.blood:554`; `ffi-symbols` at `compiler/drive_core/workspace/pkg_mount.blood:40` | `$DIR/pkgs`: a writable copy of the vendored set |
| Object cache (`build`: provider and object files) | `BLOOD_OBJ_CACHE` | `~/.cache/blood/objs`: `compiler/emit/dev/runtime.blood:78`, `:79` (`dev_provider_cache_dir`); `roots.blood:553` | `$DIR/objs` (empty; 40 MB after one cold build) |
| Verdict cache (test results, in the db) | `BLOOD_NO_VERDICT_CACHE=1` | `compiler/drive/test_run/verdicts.blood:872-874` | disabled in all four |
| Per-project store (`--db`) | `--db DIR` | `.blood/store-main` beside the working copy: `compiler/drive/cli/resolve.blood:230`; flag `compiler/drive/cli_parse.blood:1722` | `$DIR/db` (empty) |
| std-store | `BLOOD_STD_STORE` | the store beside the binary (`lib/blood/std-store` for the installed release): `compiler/drive/cli/resolve.blood:981` | the frozen store; `--store -` leaves it unset |
| Telemetry | none | `~/.blood/calls.jsonl`: `compiler/diag/telemetry.blood:10`, `:23`, `:560-562` | not written (see the audit below) |

Notes, as facts:

- `BLOOD_CACHE_DIR` moves the package cache as well. With only `BLOOD_CACHE_DIR` set, `check` on this repo fails:
  `error: package.lock: official dependency arrow path cannot be verified against repository workspace.blood; run blood pkg fetch`
  (reproduced: `compiler/drive_core/workspace/locked_cache.blood:299-301`). `blood pkg fetch` needs the network. Setting
  `BLOOD_PKG_CACHE` to a copy of the global `v1/pkgs` fixes it (a copy with `ffi-symbols` removed also passes; a copy of
  the four locked hash directories alone does not). The `prep` step does this.
- A cache directory inside the checkout is refused: `compiler/drive_core/paths.blood:375`, `cache directory ... is inside checkout`.
  The scratch therefore lives outside the worktree on the host, and in the VM under `/tmp`.
- `check` writes no `.blood/` into the source copy (strace and `ls`). `build` and `test` write nothing into the source copy
  either, with `--db` set.
- Write audit (`strace -f -e trace=openat,mkdir,mkdirat,rename,renameat2,unlink,unlinkat,creat,symlink,link`, one run of each,
  after `prep`): W1 writes only `/dev/tty`. W3 writes `/dev/null`, `/dev/tty`, and clang-wrapper temporaries under
  `/tmp/nix-shell.*/cc-params.*`. W4 writes the same kinds, plus the compiler's `/tmp/nix-shell.*/.k2-batch.*` and
  `.k2-cohort.*` temporaries. No write reached `~/.cache/blood`, `~/.blood`, or the frozen set. The devshell sets
  `TMPDIR=/tmp/nix-shell.*`; that is the only shared temporary state left, and it is not a cache.

### Workload commands

Each `wN` takes `--bin B`, `--store S|-`, `--inputs DIR`, `--dry`, `--print`, `--warm`/`--cold`, `--release` (see `bc_usage`).
`wN prep DIR` makes a fresh scratch (`DIR/src`, `DIR/pkgs`, empty `cache`, `objs`, `db`, `out`, and `DIR/env`); `wN run DIR`
sources `env` and `exec`s the one command, so the observed process tree is the compiler and what it starts.

- **W1** (cold `check`): `blood --db DIR/db check`, in `DIR/src`. Prep does nothing else.
- **W2** (warm `check` after the edit): prep runs one unobserved `check` (fills the incremental state), then
  `patch -p1 < w2/edit.patch`. Run is the second `check`. A control confirms the second check sees the edit: with a type
  error added to `in_range`, it refuses (`error: 1 definition(s) refused`).
- **W3** (cold build, default): `blood --db DIR/db build bloodhound.main --release --symbols -o DIR/out/bloodhound`.
  `--warm` runs the same build once unobserved first. The build spawns `clang` (152 object compiles, and the link's
  `-print-prog-name` probes), `ld.lld` (one direct link), the nix clang wrapper's `mktemp`, `rm` and
  `expand-response-params`, found with `strace -f -e trace=execve`. Cold is the default: a fresh checkout pays it, and
  the warm variant is the same command on warm caches.
- **W4** (`test`, one package): `blood --db DIR/db test pkg/analyze` (`--release` for the release profile). Prep leaves
  every cache empty and the verdict cache off.

### Bare numbers

Three rounds each, each round a fresh `prep` (not timed) then `run` under GNU `time -v`. Spread is max minus min. "CPU" is
user plus system. Peak RSS is the largest single process in the tree, as `wait4` reports it for the direct child (its
waited descendants are folded in as a maximum, not a sum).

| Workload | Wall (s), 3 rounds | Spread | CPU (s) | Peak RSS | Load (1 min) before | Output and artefact |
|---|---|---|---|---|---|---|
| W1 cold `check` | 1.93, 1.87, 1.83 | 0.10 s (5 %) | 8.43, 8.39, 8.36 | 1,132, 1,106, 1,029 MiB | 1.0-1.1 | `ok: check`, sha `6df7c4d4...` in all 3 |
| W2 warm `check` after edit | 0.06, 0.06, 0.06 | 0.00 s | 0.03 | 53 MiB | 1.1 | `ok: check`, same sha |
| W3 cold `build` | 24.56, 24.73, 24.72 | 0.17 s (0.7 %) | 55.9, 56.1, 55.9 | 731, 721, 731 MiB | 1.1-1.8 | stdout `07ff611e...`, artefact `afcc3a4a...` in all 3 |
| W4 `test pkg/analyze` | 2.78, 2.80, 2.70 | 0.10 s (4 %) | 6.40, 6.43, 6.44 | 415, 416, 425 MiB | 3.1-3.3 | `ok listed=0 picked=57 executed=57 passed=57 ...`, sha `06e93680...` |

- A busier W3 series, earlier and in fresh scratch dirs (load 2.2-3.4), took 47.4, 46.8 and 44.9 s. The quiet series above
  is the one to compare against; the gap is load, not the compiler (reading: the author's).
- **Parity** (`--bin` = the installed release's `lib/blood/blood` with its own `lib/blood/std-store`, stripped; load 2.1-2.7):
  W1 wall 1.69, 1.66, 1.58 s; peak RSS 1,007, 1,059, 1,077 MiB; stdout sha identical to the frozen compiler's W1. The installed
  launcher (`bin/blood`) sets `BLOOD_CC` to the clang wrapper itself; the workloads set it explicitly.
- **Determinism.** Stdout and stderr hash the same in every round of every workload, and across the installed and frozen
  compilers for W1. The W3 artefact is byte-identical across rounds in the same scratch path, and differs across scratch
  paths: three builds at three paths differ in 59,400 bytes and have different build ids, and the binary contains the build
  directory path (16 occurrences). Two builds at the same path (`/tmp/opencode/bhw/det/x`) are byte-identical. So the W3
  artefact compares only between runs that use the same `DIR`; the measurements fix `DIR` per workload.
- **W4 length.** No one package reaches the brief's 10 to 60 s on this host. Cold `blood test` per package: dwarf 1.4 s,
  elf 1.3, demangle 0.8, analyze 2.5 (dev) and 4.6 (`--release`), cli 1.2, perf 1.9, bpf 0.7, capture 1.2, unwind 0.8,
  symbolize 1.3 (all 0 failed). The whole workspace is not timed here. The workload keeps `pkg/analyze` and reports the length.

### VM fit

`scripts/vm-run` (`docs/vm.md`): 2 vCPU and 2048 MiB by default, a 1 GiB tmpfs root, `/nix/store` read-only, and the
worktree shared at its own path. The frozen set is staged with `scripts/bloodc/inputs --stage out/bloodc/inputs` (verified
on the copy). Run in the VM with `BLOODC_INPUTS` pointing at it:

| Workload | Peak RSS (host) | In a 2048 MiB VM | Measured in the VM |
|---|---|---|---|
| W1 | 1,132 MiB | fits, ~900 MiB spare | `ok: check`, rc 0; VM total 27.9 s with the set's verification over 9p |
| W2 | 53 MiB | fits | not run (same binary and path as W1) |
| W3 cold | 731 MiB | fits | rc 0, 62.4 s wall, 49.6 s user, 5.9 s sys (2 vCPU) |
| W4 | 415 MiB | fits | rc 0, 10.3 s wall (2.7 s on the host, 16 CPUs) |

Reading (the author's): RAM is not what limits these. The limit is the root: the caches cannot sit inside the checkout
(`paths.blood:375`), so the runs put them in `/tmp`, which is the 1 GiB tmpfs. W3's scratch is about 260 MB and fit, but
a larger build or the whole-workspace test would not have room with `TMPDIR` there. The option that would fix it is a
second 9p share outside the checkout, for `BLOOD_CACHE_DIR` and `TMPDIR`, in `vm-run` (a request, not made here).

### Requests and friction

- Shared, not changed: `docs/vm.md` and `scripts/vm-run` (the cache-outside-checkout limit and the `/tmp` root);
  `scripts/bloodc/build` and `out/` (the record and the rewrite above; the trial owner's decision).
- Packages (not this piece's): `package.lock` names four official packages no member imports. Their FRICTION would say:
  `BLOOD_CACHE_DIR` relocates the package cache, and the check then asks for `blood pkg fetch`, which needs the network.