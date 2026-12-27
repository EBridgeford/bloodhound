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

## W1 (cold `blood check` of bloodhound)

Piece `analysis-w1`. Scripts: `scripts/bloodc/analyze-w1-runs` (the measurements), `analyze-w1-digest` (one line of facts per
run), `analyze-w1-threads.py` (thread balance, pyarrow through `uv`), `analyze-w1-stages` (trace alignment),
`analyze-w1-strace` (file traffic, from an strace oracle log). The observer is the pin `9d3e4ab` (`scripts/pinned-bloodhound`;
`scripts/test.d/selfobs.sh` and `selfopt.sh` both pass on it). Host: Linux 7.4.0, 16 CPUs, 27 GiB. The VM: kernel 6.18.68,
2 vCPU, 2048 MiB. Load before the host runs was 1.1 to 1.3 (1 min); the W1 scratch is fresh (`prep`) for every run, so the
caches are cold as the Workloads section defines them. Frozen set `47175141…`, compiler `fa6abb6a…`, output `ok: check`
every time.

### Commands

    scripts/bloodc/inputs --check                                  # every file matches the pin
    scripts/bloodc/analyze-w1-runs host w1-host-rN                 # perf tier, default BLOOD_JOBS, --hz 999 --fault-stacks --keep-raw
    scripts/bloodc/analyze-w1-runs jobs w1-jobs1-rN                # the same with BLOOD_JOBS=1
    scripts/bloodc/analyze-w1-runs trace w1-trace-r1               # + blood check --self-profile-trace (kept as selfprofile-trace.json)
    scripts/bloodc/analyze-w1-runs vm w1-vm-rN                     # eBPF tier in the VM (vm-run; inputs staged under out/bloodc/inputs)
    scripts/bloodc/analyze-w1-runs oracle-perf | oracle-strace     # perf record (flat), strace -f, one cold W1 each
    scripts/bloodc/analyze-w1-digest RUNDIR...                     # the facts of each run as JSON lines
    scripts/bloodc/analyze-w1-stages RUNDIR                        # the trace's spans, each with its window's top on-CPU functions

Runs are under `~/.cache/bloodhound/bloodc/runs/w1/` (the VM runs were copied there from `out/vm-runs/w1/`, the worktree's
only shared path). Nothing ran at the same time as another measurement.

### Run ids

| Set | Runs (run dir names under `runs/w1/`) |
|---|---|
| Host, perf tier, default jobs | `w1-host-r1-20261227T070610-6475`, `…r2-…070617-13bd`, `…r3-…070624-117a`, `…r4-…071014-4156` |
| Host, `BLOOD_JOBS=1` | `w1-jobs1-r1-20261227T070948-760d`, `w1-jobs1-r2-20261227T070958-0010` |
| Host, `--self-profile-trace` | `w1-trace-r1-20261227T071007-b618` (with `selfprofile-trace.json`) |
| VM, eBPF tier | `w1-vm-1-20261227T070826-1449`, `w1-vm-r2-20261227T071054-6955`, `w1-vm-r3-20261227T071132-464c` |

The host runs were 4 default and 2 single-job, so the spreads below are over 4 and 2 runs. The VM spread is over 3.

### Numbers and spread (bloodhound's own headline; min to max)

| | host, default jobs (4) | host, `BLOOD_JOBS=1` (2) | VM, eBPF (3) |
|---|---|---|---|
| wall (ms) | 1984 to 2048 (median 2011; spread 64, 3.2 %) | 5397, 5682 | 13306 to 13775 (median 13349; spread 3.5 %) |
| target wall (ms) | 1967 to 2035 | 5376, 5669 | 13104 to 13576 |
| user / sys (ms) | 6669 to 6728 / 2241 to 2615 | 4979 to 4980 / 917 to 948 | 5469 to 5538 / 4531 to 4898 |
| CPU utilisation (user+sys over wall) | 4.46 to 4.66 | 1.04 to 1.10 | 0.75 to 0.76 |
| max RSS (MiB) | 1006 to 1082 | 450, 451 | 430 to 434 |
| minor / major faults | 297k to 317k / 2 | 147,030, 147,052 / 2 | 144.5k to 145.2k / 6,196 to 6,201 |
| on-CPU samples | 6812 to 6852 (spread 0.6 %) | 4975, 4986 | 5547 to 5593 |
| off-CPU, all threads (s) | 22.99 to 24.59 | 82.4, 83.1 | 27.8 to 28.9 |
| threads on CPU / share of busiest / threads for 90 % | 19 (20 in r4) / 16.6 to 17.5 % / 10 to 11 | 18 / 91.2 to 91.3 % / 1 | 3 to 5 of 7 / 97.0 to 97.3 % / 1 |
| events lost (drops) | 79, 0, 0, 13 | 0, 0 | 15,795, 20,218, 20,534 |
| eBPF syscalls (count / errors / time summed over threads) | n/a (perf tier) | n/a | 27,369 / 644 / 31.7 s; 23,170 / 791 / 30.7 s; 30,735 / 667 / 30.8 s |

Two comparisons, each one set, not a controlled test: the Workloads section's GNU-time W1 median (1.87 s wall, 1,029 to 1,132
MiB) against the observed host median 2.01 s (+7 %), and the trace run (2.11 s, with the trace file written) against it (+5 %).
The observed runs' user+sys is 8.9 to 9.3 s against 8.4 s in the GNU-time series (`time -v`, no observer). Reading (the author's): the 5 to 8 % gap may be the observer's cost or run-to-run noise; this set cannot separate the two.

`--hz 999` gives about 6,800 on-CPU samples per host run (6.7 s of CPU, so about 1,000 per CPU-second).
That is enough for the top ten (each about 1 to 4 %, so 70 to 270 samples), and too few for the long tail.

### Facts: on-CPU hotspots (host, default jobs, median of 4 runs unless stated)

Top self functions, with the user location that bloodhound gives (`top --kind on_cpu --by self`, a call site where the
function is called from user code, otherwise its definition). Each user line was read in `~/.cache/bloodhound/bloodc/src`.

| self % (r1) | function | user location | the line |
|---|---|---|---|
| 4.5 | `__memcpy_avx512_unaligned_erms` | `std/bind/pack.blood:367` (call site) | `impl<T: Pack> Pack for Vec<T>` … `Vec { items: unpack_buf(bytes, mut r)? }` |
| 2.5 | `blood.comptime.nondet_op` (inlined into `NondetScan.drain`) | `compiler/comptime/nondet.blood:7` | `.CpuHas => .Some("op CpuHas: runtime CPU feature probe …")` |
| 2.1 | `BirIds_for_Vec` | `compiler/bir/operands.blood:666` | `for item in x { BirIds.push_operands(item, mut out) }` |
| 1.6 | `bind.enter_record` (inlined into `bind.enter`) | `std/bind/pack.blood:85` | the record decode |
| 1.5 | `std.compress.zstd.find_sequences_nodict_fast` | `std/compress/zstd/encode/match_find.blood:486` | the match finder |
| 1.4 | `std.hash.g4_mix` | `std/hash.blood:92` | the mix round |
| 1.2 | `bind.unpack_buf_…` | `std/bind/pack.blood:341` | the buffer unpack |
| 1.2 | `_int_malloc` | `std/rt/buf.blood:3252` | the buffer's realloc |
| 1.1 | `bind.charge_empty_item` | `std/bind/pack.blood:327` | |
| 1.1 | `blood.comptime.scan_function` | `compiler/comptime/nondet.blood:171` | |

The flat profile is spread out: the ten above sum to about 18 %, and most of the rest is in functions under 1 % each.
The top-ten shares were read from r1 only; the other host runs were not tabulated per function, so their spread is not stated.

Two facts that disagree, and a third that needed the call chain:

- `summary.json` `hot_functions[0]` gives `__memcpy` at `compiler/resolve/resolve.blood:1207` for stack 57346. `top --kind
  on_cpu` gives `std/bind/pack.blood:367` for the same stack. `explain RUN 57346` resolves the chain
  `blood_compiler.read_function` (`compiler/bir/bir.blood:827`) → `stream_packed_function` (`compiler/bir/stream_frames.blood:208`)
  → `Pack_for_BirFunction` (`std/bind/pack.blood:87`) → `Pack_for_Vec` (`pack.blood:367`) → `memcpy`. The `top` answer agrees
  with the chain; the summary's line does not match it. Gap G3.
- `__memcpy` is also the largest page-fault site after `sysmalloc` (below).
- `NondetScan.drain` is 3.7 % by function (`by_physical`), of which `nondet_op` is 2.5 % by its own inline frame.

Stage alignment (trace run `w1-trace-r1`, `analyze-w1-stages`; origin taken as the compiler image's start, 3.07 ms on the run clock;
windows rounded outward to whole ms). Time is on-CPU self of the window's samples:

| stage (trace span) | window (ms) | dur (ms) | top on-CPU in the window |
|---|---|---|---|
| `read` | 32 to 63 | 29.7 | `std.hash.g8` 100 % |
| `open_store` | 62 to 95 | 31.8 | `std.hash.g8` 85 %, `zip32_pair_x8` 12 % |
| `stage` | 94 to 218 | 123.1 | `std.hash.g8` 33 %, `extract_stage_code_hashes` 9.5 %, `pkg_join` 9.5 % |
| `prepare` | 217 to 229 | 11.2 | `std.hash.g4_mix` 62 % |
| `select` | 228 to 239 | 9.7 | `g4_mix` 36 %, `mix_round` 18 %, `StdIndex.range` 18 % |
| `dispatch` | 238 to 1869 | 1629.9 | `memcpy` 4.3 %, `nondet_op` 2.6 %, `BirIds_for_Vec` 2.5 % (flat) |
| `checkout_publish` | 1868 to 1898 | 29.5 | `partition_ends` 37.5 %, `seek` 12.5 % (few samples) |
| `render` | 1897 to 1910 | 12.0 | no samples |

`dispatch` is 1.63 s of the 1.91 s the trace's stage spans cover (85 %), and it has no hot function above 5 %. The first
61 ms (`read` plus `open_store`) is almost all `std.hash.g8`. Reading (the author's, a hypothesis to check): the cold identity
cache (`compiler/emit/stage_ids.blood:477`, `resolve_image_identity_cached`) reads the whole 149,110,368-byte image and hashes it;
the strace below shows exactly that one read, and 149 MB in 30 ms is about 5 GB/s, the speed of `g8`. A warm run should skip it
(the stamp cache), which W2 can show. The offset between the origin and the process start is not measured (gap G16).

### Facts: per-process split

W1 is one tree: `bash` wrapper (1.0 ms on CPU), coreutils (`dirname` and the like, 0 ms), and the compiler (`blood`, 6.86 s on
CPU, 22.95 s blocked, 1.63 s preempted, 247,814 faults; run `w1-host-r1`). `check` starts no clang and no lld, so the
blood-vs-clang-vs-lld split is 100 % blood here. The `processes` table had 8 rows. Its `threads` column reads 0 for the
compiler's image while 19 of its threads ran on CPU (gap G8).

### Facts: off-CPU (perf tier, r1, summed over threads)

- Blocked 22.95 s, preempted 1.63 s: blocked is 14 times preempted. The counts are per switch-out, not per wait.
- Top functions by blocked time: `__mprotect` 2.84 s (546 switches, blocking syscall `unknown`), `_int_malloc` 1.19 s,
  `bind.enter_record` 1.15 s, `op_bounds_ok_with` 1.09 s (`compiler/bir/bir.blood:904`), `Pack_for_BirTerminator` 0.80 s,
  `unpack_buf` 0.75 s, `memcpy` at `compiler/query/session.blood:121` 0.71 s, `std.rt.monotonic_ns` 0.50 s.
- Reading (the author's): `__mprotect` at 546 switches while the eBPF tier counts only 36 ms in all 15,022 `mprotect`
  calls (VM) suggests the switch happens in the page-fault or mm-lock path that the glibc wrapper leads to, not in the syscall.
  `monotonic_ns` cannot block on a vDSO clock read, so some of "blocked" is not waiting in the kernel. This is the classification
  the perf tier gives (a voluntary switch while the thread is not runnable); I did not separate faults from locks.

The VM run (eBPF tier) splits the same time better: 25.37 s in a `syscall` bucket whose innermost user frame is
`std/rt/sync.blood:9746` (`pool_park_on`), i.e. parked pool workers, not blocked I/O; `__read` 1.36 s at
`std/os/fd.blood:176`; `__libc_pread` 0.27 s; `__syscall_cancel_arch` 0.18 s; `sysmalloc` 0.10 s. Reading (the author's): most of
the VM's off-CPU time is idle workers; the 1.4 s in `read` is file reads, probably over the 9p share, since the frozen set sits in
the worktree (not checked: staging the set on the tmpfs would tell).

### Facts: syscalls and I/O

eBPF tier (VM, run `w1-vm-1`, exact in-kernel totals): 27,369 syscalls, 644 errors. `mprotect` 15,022 calls (0 errors, 35.9 ms),
`newfstatat` 1,587 (198 errors, 117.0 ms), `openat` 1,426 (195 errors, 56.3 ms), `brk` 1,413, `close` 1,249. The totals
differ run to run (23,170 to 30,735), though the same command ran. The five rows share one stack id (72332), so the table
cannot say which code made the calls (G5), and it has no byte counts (G6).

strace oracle (one cold host run, `strace -f`, timing overhead excluded, `analyze-w1-strace`, `out/bloodc/analysis/w1-strace.tsv`):

| category | successful opens | reads (calls, bytes) | writes (calls, bytes) |
|---|---|---|---|
| source copy, cwd-relative paths | 545 | 2, 8,715 | |
| source copy, absolute (scratch `src`) | 216 | | |
| scratch `--db` | 56 | | 15, 15,021,159 |
| scratch pkg cache | 106 | | 6, 12 |
| scratch `BLOOD_CACHE_DIR` | 5 | | 1, 864 |
| frozen `compiler/blood` (the image) | 3 | 2, **149,110,368** (one `read` of 149,110,369 requested) | |
| frozen std-store | 24 | not attributed (below) | |
| nix store, `/proc`, `/sys` | 24, 164 | 35, 77,272; 324, 49,778 | |
| unattributed reads (fd opened before the trace or not resolved) | | 1,207, 96,983,973 | |

There were 422 failed opens (ENOENT; the examples read are library search paths such as `glibc-hwcaps`), and 256 `mmap` calls. The 97 MB of
unattributed reads is most likely the std-store and the db, but this pass did not resolve the fds (G16). The write path is
15 MB into the scratch db in one cold check. W2 may avoid that write (not checked).

### Facts: page faults and RSS

- Perf tier, host, r1: 297,392 minor faults, 2 major; the blood image took 247,814 of them. Peak RSS 1,006 MiB (bloodhound) and
  1,029 to 1,132 MiB (GNU time, Workloads). Faults by site (`top --kind fault`): `sysmalloc` at `std/rt/buf.blood:3252`
  114,644; `__memcpy` at `std/bind/pack.blood:295` 53,957; `_int_malloc` at `std/rt/buf.blood:78` 25,154; `_int_realloc` at
  `buf.blood:3252` 14,429. Fresh pages for growing buffers are the largest fault site (39 % of the minor faults).
- VM: 145k minor and 6.2k major faults; RSS 430 MiB. The VM's RSS is less than half the host's, and I did not find the cause.
  Reading (hypothesis): glibc creates arenas per thread, and the host ran 19 threads against the VM's 3 to 5.
- BLOOD_JOBS=1: 147k minor faults and 450 MiB, so the parallel default adds about 150k faults and 560 MiB.

### Facts: thread balance under BLOOD_JOBS (`analyze-w1-threads.py`, pyarrow through `uv`)

- Default: 19 threads ran (20 in r4), the busiest carries 16.6 to 17.5 % of the on-CPU samples, and 10 to 11 threads make 90 %.
  Mean 360 samples per running thread. The `comm` of 17 of the 19 is empty (G8).
- `BLOOD_JOBS=1`: 18 threads ran, one carried 91 % of the samples, and it made 90 % alone. Wall 2.7 to 2.8 times the default (the default is 37 % of it);
  user time 26 % lower (4.98 s against 6.71 s), so the default spends 1.7 s more user CPU, and wall falls by about 3.5 s.
- Reading (the author's): the single-job run puts 91 % of its samples on one thread. The default finishes in 37 % of the single-job wall
  and costs about 1.7 s of extra CPU. The extra CPU is the pool's spin and park traffic plus the duplicated per-worker work; the
  perf tier cannot split those. The VM (2 vCPU) keeps 97 % of its samples on one thread.

### Oracles

`perf record -F 999` (flat, cycles:u, 11k samples, `out/bloodc/oracles/perf-self.txt`) against bloodhound's host r1 (6.9k
on-CPU samples, same command):

| rank | perf (flat, self %) | bloodhound r1 (self %) |
|---|---|---|
| 1 | `__memmove_avx512_unaligned_erms` 3.92 | `__memcpy_avx512_unaligned_erms` 4.50 |
| 2 | `NondetScan.drain` 3.28 | `nondet_op` 2.51 (inlined into `NondetScan.drain`, `by_physical` 3.66) |
| 3 | `bind.unpack_buf_…` 2.11 | `bind.unpack_buf_…` 1.24 (a different monomorph name) |
| 4 | `comptime.push_function_refs` 2.11 | not in its top ten |
| 5 | `zstd find_sequences_nodict_fast` 1.80 | 1.53 |
| 6 | `std.rt.buf_free_bytes` 1.78 | not in its top ten |
| 7 | `BirIds_for_BirOp` 1.73 | `BirIds_for_Vec` 2.12 (a different monomorph) |
| 8 | `bind.enter` 1.60 | `bind.enter_record` 1.62 (inlined into `bind.enter`) |
| 9 | `_int_malloc` 1.11 | 1.23 |
| 10 | `std.hash.compress_8chunks_x8_blocks` 1.04 | `std.hash.g4_mix` 1.43 (a different leaf) |

Of perf's top ten, four (`memcpy`, zstd `find_sequences`, `bind.enter`, `_int_malloc`) are in bloodhound's top ten within about a point. The others differ because of the
monomorph names and because perf reports the enclosing symbol while bloodhound reports the inlined frame. The sample counts
differ (11k against 6.9k), so the shares are not on one base; these are the flat shares, each against its own total.

`blood profile` (`--bin BIN --runs 1 --warmup 0 -- --db DB check`, cold scratch): the sampler got 35 samples in a 2.6 s run, after
perf fell back to `--all-user` (`perf_event_paranoid=2`). Its top ten are not usable (for example `_dl_start` at 14 %). Oracle
limit, not a bloodhound result.

`perf record -g` (fp or dwarf) fails on this host with `Failure to open any events` (EACCES) at paranoid 2 even with `:u`,
though bloodhound records call chains with its own perf events on the same host. So the perf oracle is flat only.

What bloodhound showed that these oracles did not:
- Per-function user location with call-site versus definition and the inlined frame, on the same table as the shares. `perf`
  flat gives symbols only; `blood profile --lines` gives lines only with a sample count that is too small here.
- Blocked versus preempted per function (off-CPU). `perf record` has no off-CPU view without scheduler tracepoints, which
  paranoid 2 denies here (not tried: the error is the expected EACCES; unverified).
- The process tree with exe and argv (the processes table), and per-process on-CPU and off-CPU.
- Page-fault sites with user lines (`top --kind fault`). `perf record -e page-faults` gives symbols only (not run).
- Stage alignment with the compiler's own spans (`analyze-w1-stages`). Neither `perf` nor `blood profile` does this.
- Exact eBPF syscall counts in the VM (strace gives them too, with overhead and no caller).

Where bloodhound was at parity or worse:
- On-CPU shares: parity with `perf` flat on the top ten, within about a point for the same function (section above).
- Sample completeness on the eBPF tier (VM): 15.8k to 20.5k events lost against 5.5k samples. `perf` on the host lost none.
- `summary.json` disagrees with `top` for `hot_functions` (G3).
- Syscall callers and bytes: worse than strace, which has both (and costs overhead).
- The eBPF capture cannot be re-sealed (G10); `perf` data can be re-processed.

### Seal cost (W1)

Re-seal of the host run's capture (95.7 MB, `bloodhound seal`): 2.17 s wall to write `summary.json`, tables and sketches, which is
about the observed run's own length. The VM capture cannot be re-sealed (G10). Peak RSS of the seal was not measured (no
`/usr/bin/time` on this host; not timed further).

### Candidate optimization targets (changing nothing; the author's readings)

1. **The cold identity hash of the compiler image**, `compiler/emit/stage_ids.blood:477` (`resolve_image_identity_cached`): one
   read and hash of the 149 MB image in the `read` and `open_store` stages, about 61 ms of about 1.9 s (3 %), `std.hash.g8` 85 to
   100 % there. Only the cold cache pays it. Check: W2 (warm) should show no 149 MB read.
2. **Buffer growth**: `sysmalloc` at `std/rt/buf.blood:3252` is 39 % of minor faults (114,644 faults) and `_int_realloc` adds
   14,429. A size hint or a pre-sized buffer on the BIR read path would cut the faults. Evidence: `top --kind fault`.
3. **BIR decode copies**: `memcpy` (4.5 %, the largest self) reached through `read_function` (`compiler/bir/bir.blood:827`) →
   `stream_packed_function` → `Pack_for_Vec` (`std/bind/pack.blood:367`), plus `bind.enter_record` (1.6 %) and
   `bind.charge_empty_item` (1.1 %). Evidence: the chain from `explain`, and the off-CPU sites at `pack.blood:85` (1.15 s blocked).
4. **Comptime scan**: `nondet_op` (2.5 %, `compiler/comptime/nondet.blood:7`, inlined into `NondetScan.drain`) and `scan_function`
   (1.1 %, `nondet.blood:171`). The scan calls a per-op refusal lookup that returns strings; a check on the op kind without the
   text would avoid the work on the accept path. Evidence: bloodhound and perf agree on `NondetScan.drain` (3.3 to 3.7 %).
5. **Operand walk**: `BirIds_for_Vec` (2.1 %, `compiler/bir/operands.blood:666`, a `for` over items with a call per item).
   Evidence: the top self list and the perf list (`BirIds_for_BirOp` 1.7 %).
6. **Cold-only store write**: 15 MB into the scratch db, with `zstd` match finding at 1.5 to 1.8 % of samples. If the store
   writes go through zstd at its default level, a lower level for the cold path would trade size for time. (Not checked.)
7. **Parallel overhead**: the default costs 1.7 s more user CPU than `BLOOD_JOBS=1` for 2.7 times less wall, and the
   VM's 97 % single-thread share says the dispatch is serial there. The spin and park cost in `pool_park_on`
   (`std/rt/sync.blood:9746`) is the place to look.
8. **Dispatch**: 1.63 s (85 % of the stages) with no function above 5 %. No single target; the work is spread across the BIR
   pipeline. A per-stage profile of `dispatch` would need the compiler's own spans below the stage (not in the trace file).

### Gaps found (bloodhound)

Format: gap, impact, example, workaround. Entries kept from earlier pieces are not in this list; none were listed before this one.

- **G1. Windows take whole milliseconds.** `top --from-ms/--to-ms` rejects `3.130` ("needs whole milliseconds"). Impact: spans under
  1 ms (`discover`, `receipt_read`) cannot be windowed exactly. Example: the trace's 0.04 ms `receipt_read`. Workaround: round the
  window outward (`analyze-w1-stages`).
- **G2. `last` reads only `runs/`.** `bloodhound top last` fails for a run under `runs/w1/`. Impact: every query needs the path.
  Workaround: pass the run directory.
- **G3. `summary.json` and `top` disagree on a function's user location.** For stack 57346 `hot_functions` says
  `resolve.blood:1207`; `top` and `explain` say `std/bind/pack.blood:367` (call site). Impact: an agent acting on the summary
  edits the wrong line. Workaround: use `top` or `explain`.
- **G4. The off-CPU blocking syscall is unknown.** `blocking_syscall` is null on the perf tier and `unknown` on the eBPF tier.
  On the VM, 25.4 s sits in a `syscall` bucket at `pool_park_on` (idle workers, not I/O). Impact: blocked I/O and idle parking look
  the same. Workaround: read the user frames by hand.
- **G5. eBPF syscall rows have no callers.** All five rows of `top --kind syscall` carry stack id 72332 and no user location.
  Impact: 15,022 `mprotect` calls cannot be traced to code. Workaround: none found in bloodhound; a stack-keyed syscall table is needed.
- **G6. No byte counts and no paths for syscalls.** The eBPF table has calls, errors and time only. Impact: store and cache I/O
  volume (this piece's question) is not measurable by bloodhound. Workaround: strace (`analyze-w1-strace`), with overhead.
- **G7. The syscall table lists five names.** `top --kind syscall -n 40` returned five rows, while the trace has `read` and
  `pread` calls. Impact: unclear whether the table is complete. Workaround: none; reported as unresolved.
- **G8. `processes.threads` is 0 for the compiler image; worker `comm` is empty.** 19 threads ran for the image; 17 have an empty
  `comm`. Impact: per-process thread counts and thread names are not available. Workaround: count `threads` by pid in the table.
- **G9. Events lost are not corrected.** The eBPF runs lost 15.8k to 20.5k events against 5.5k samples; the shares are not
  adjusted and the summary shows only `drops`. Impact: the VM's shares are biased by an unknown amount. Workaround: use the perf
  tier's shares on the host (0 to 79 lost).
- **G10. An eBPF capture cannot be re-sealed.** `bloodhound seal` on `w1-vm-1`'s capture: "this capture cannot be sealed: the
  eBPF tier ran; its in-kernel totals, stack map and probes are not kept in the capture". Impact: a later bloodhound cannot
  re-read a VM run; the run must be sealed by the binary that observed it. Workaround: keep the run directory, not only the capture.
- **G11. The perf tier's blocked time includes non-waits.** `std.rt.monotonic_ns` shows 0.50 s blocked (a vDSO read cannot block).
  Impact: "blocked" mixes page-fault sleeps and other involuntary waits. Workaround: none; an unverified reading.
- **G12. Perf oracle callchains fail here.** Not a bloodhound gap: `perf record -g` gives EACCES at paranoid 2 even with `:u`,
  while bloodhound's own call chains work. Workaround: flat perf only.
- **G13. Trace alignment needs the compiler's origin.** The trace has integer microseconds from an origin that it does not write,
  and one logical thread (`tid` 1). Impact: the window's start can be off by the unmeasured exec-to-origin gap. Workaround:
  use the process start (`analyze-w1-stages`). A fix: write `origin_ns` into the trace's metadata.
- **G14. The exec probe (eBPF) is not built, so argv is 1 ms procfs.** Short-lived processes show `argv_source: none` (the
  coreutils rows). Impact: the processes table misses argv for short processes. Workaround: none.
- **G15. `--pid` and `--exe` on explain and report are not built.** Not needed here (`top --kind processes` gave the split).
  Impact: none found for W1.
- **G16. Fd attribution in the strace oracle is partial.** 1,207 reads (97 MB) were not attributed to a file. This is the
  oracle's problem (fds inherited or not traced in the log), not bloodhound's.

### Reading (the author's)

W1 spends most of its samples on one thread at `BLOOD_JOBS=1`; the default jobs setting cuts the wall to 37 % of that, at 1.7 s of extra CPU. The compiler's own
startup is cheap (61 ms for `read` and `open_store`, about 3 %), and the bulk is the 1.63 s `dispatch`, which is flat. The best
measured candidates are in the BIR decode path (`memcpy`, `Pack_for_Vec`, buffer faults) and the comptime scan. The
cold-only identity hash is real but small. The VM tier is not a fair measure of this workload: it has 2 vCPU, its inputs probably sit on
a 9p share (not checked), and its eBPF capture loses events and cannot be re-sealed. The host perf tier is what to use for W1.

## W2 (warm `blood check` after the one-line edit)

Piece `analysis-w2`. Scripts: `scripts/bloodc/analyze-w2-runs` (the measurements: `host`, `jobs`, `trace`, `vm`, and the oracles
`oracle-perf`, `oracle-blood`, `oracle-strace`, `oracle-strace-t`), `analyze-w2-digest` (one line of facts per run),
`analyze-w2-pool` (on-CPU or off-CPU self and total time pooled over runs), `analyze-w2-stages` (the trace's spans across
runs, exact durations), `analyze-w2-strace` (file traffic, pid-aware), `analyze-w2-syscall-time` (blocking calls, `strace -T`),
`analyze-w2-oracle-pool` (perf and blood profile, pooled). Reused without change: `analyze-w1-stages` (the window top
functions per span) and `analyze-w1-threads.py` (thread balance). The observer is the pin `9d3e4ab`
(`scripts/pinned-bloodhound`), unchanged. Frozen set `47175141…` (`scripts/bloodc/inputs --check`: every file matches), compiler
`fa6abb6a…`. Output `ok: check` in every run. Host: Linux 7.4.0, 16 CPUs, 27 GiB; load (1 min, at each host run's start) 0.92 to 1.03.

### Commands

    scripts/bloodc/inputs --check
    W2_HZ=4999 scripts/bloodc/analyze-w2-runs host w2-host-rN          # perf tier, default BLOOD_JOBS, N = 1..10
    W2_HZ=4999 scripts/bloodc/analyze-w2-runs jobs w2-jobs1-rN         # BLOOD_JOBS=1, N = 1..5
    W2_HZ=4999 scripts/bloodc/analyze-w2-runs trace w2-trace-rN        # + blood check --self-profile-trace, N = 1..3
    scripts/bloodc/analyze-w2-runs vm w2-vm-rN                         # eBPF tier in the VM, --hz 999, N = 1..3 (inputs staged under out/)
    scripts/bloodc/analyze-w2-digest RUNDIR...                         # the facts of each run
    scripts/bloodc/analyze-w2-pool --kind on_cpu|off_cpu [BY=total] -n 25 RUNDIR...
    scripts/bloodc/analyze-w2-stages RUNDIR...                         # trace spans across runs (exact)
    scripts/bloodc/analyze-w1-stages RUNDIR                            # window top functions (generic)
    scripts/bloodc/analyze-w2-runs oracle-perf | oracle-blood | oracle-strace | oracle-strace-t   # W2_ORACLE_N=5
    scripts/bloodc/analyze-w2-oracle-pool perf|blood out/bloodc/oracles-w2/...

`--hz 4999` for the host series (W1 used 999): one W2 is 65 ms on the target, so 999 Hz leaves about 65 on-CPU samples per run.
The VM tier stayed at 999. Runs are under `~/.cache/bloodhound/bloodc/runs/w2/`; the oracle output under `out/bloodc/oracles-w2/`.
Nothing ran at the same time as another measurement.

### Cache state

Per the Workloads table. Each run has a fresh scratch (`prep`, under `/tmp/opencode/bhw/w2-*` on the host and `/tmp` in the VM):
empty `cache`, `objs`, `db` and package copy. `prep` runs one unobserved `check` (the cold one: about 2 s on the host), then
applies `w2/edit.patch`. The observed command is the second check, so its incremental state (`db`, workspace cache) is warm
and the edit is in the sources. Its one-line edit is `in_range` (`pkg/elf/elf.blood:107`).

### Run ids

| Set | Runs (under `runs/w2/`) |
|---|---|
| Host, perf tier, default jobs, `--hz 4999` (10) | `w2-host-r1-20261227T072605-64bb`, `…r2-072610-e6ab`, `…r3-072615-6e44`, `…r4-072620-843a`, `…r5-072626-6f0e`, `…r6-072631-058d`, `…r7-072636-e55e`, `…r8-072641-2cf4`, `…r9-072646-a153`, `…r10-072652-b19a` |
| Host, `BLOOD_JOBS=1` (5) | `w2-jobs1-r1-20261227T072659-828b`, `…r2-072704-1a92`, `…r3-072710-e17b`, `…r4-072716-42e2`, `…r5-072722-14ca` |
| Host, `--self-profile-trace` (3) | `w2-trace-r1-20261227T072727-a4b8`, `…r2-072733-e3df`, `…r3-072738-a28e` (each with `selfprofile-trace.json`) |
| VM, eBPF tier, `--hz 999` (3) | `w2-vm-r1-20261227T072814-a699`, `…r2-072846-b9ad`, `…r3-072917-4375` |

Not in the series: `probe-hz4999-20261227T072545-9708` (the first host run, used to check that `--hz 4999` is accepted).

### Numbers and spread (min to max; median in brackets)

| | host, default jobs (10) | host, `BLOOD_JOBS=1` (5) | host, trace (3) | VM, eBPF (3) |
|---|---|---|---|---|
| wall (ms) | 73.3 to 84.5 [78.1] | 80.4 to 181.0 [128.4] | 77.8, 106.6, 114.0 | 547.7 to 554.3 |
| target wall (ms) | 63.0 to 72.2 [65.7] | 67.5 to 164.8 [117.8] | 68.1, 90.6, 101.3 | 447.2 to 455.3 |
| user / sys (ms) | 14.8 to 27.1 / 18.8 to 28.4 [20.9 / 24.1] | 22.9 to 27.0 / 20.0 to 34.0 | 20.4 to 22.0 / 18.9 to 23.2 | 27.6 to 32.6 / 220.7 to 221.7 |
| on-CPU samples | 91 to 116 [104] | 98 to 142 | 98 to 107 | 20 to 26 |
| off-CPU, all threads (ms) | 25.1 to 58.3 [28.8] | 27.5 to 149.1 | 26.7 to 59.5 | 202.5 to 216.3 |
| off-CPU, sum of rows, blocked (ms) | 19.8 to 30.5 [23.8] | 26.2 to 121.8 | 26.7 to 59.5 | 187.5 to 202.0 |
| off-CPU, sum of rows, preempted (ms) | 0 to 35.1 (6 of 10 under 0.1; 4 at 8.2, 19.1, 27.0, 35.1) | 0.1 to 27.4 | 0 to 0.1 | 0 |
| max RSS (MiB) | 52 to 53 | 52 | 53 | 26 to 27 |
| minor / major faults | 3,892 / 12 (all 10) | 3,890 to 3,891 / 12 | 3,417 / 12 | 3,478 to 3,487 / 3,741 |
| voluntary / involuntary context switches | 38 to 61 / 1 to 3 | 38 to 458 / 2 to 5 | 38 to 48 / 0 to 3 | 4,216 to 4,219 / 36 to 75 |
| threads with on-CPU samples / share of busiest | 3 to 4 / 96.8 to 97.3 % (r1, r4) | 3 to 4 / 97.2 to 97.4 % (r2, r4) | not run | not run |
| drops | 0 | 0 | 0 | 1 |
| syscalls (eBPF) | n/a (perf tier) | n/a | n/a | 4,897, 527 errors, 97.1 ms summed |

The off-CPU split per run is the sum of the rows of `top --kind off_cpu -n 5000` (`analyze-w2-digest` does not print it). The 4 host
runs with preempted time each have one or two intervals of 8 to 35 ms (`std.rt.arena_adopt`, `std.rt.pool_env_scan_cstr` and
`std.hash.g4_mix` among them). The VM's on-CPU count is 20 to 26 against about 450 expected at 999 Hz, so its shares are too few to use (below).

The per-run time to seal: `bloodhound seal` on `w2-host-r1` and `r2` (the capture re-sealed to `/tmp/opencode/w2seal`): 351 and 354 ms
wall, rc 0. Not measured: the seal's peak memory for a 65 ms run.

Overhead of the observer on W2 was not measured (no GNU-time series for W2). The W1 section's +5 to 7 % comparison has no W2 counterpart.

### Facts: on-CPU hotspots (host, default jobs, 10 runs pooled, `analyze-w2-pool`)

Each run has about 104 samples, so each function's share is 1 to 6 samples per run. Pooled over 10 runs (about 1,040 samples), the
per-run range is the spread; no interval is computed for the pooled mean.

| # | function (bloodhound's own location) | mean share % | per-run min to max | runs present |
|---|---|---|---|---|
| 1 | `std.hash.g4_mix` (`std/hash.blood:91`) | 6.55 | 3.3 to 10.1 | 10 |
| 2 | `std.hash.g8` (`std/hash.blood:760`) | 5.67 | 2.0 to 8.8 | 10 |
| 3 | `std.order_cmp_0a92…` (`std/slice.blood:213`, the comparator of a sort) | 4.20 | 2.7 to 8.7 | 10 |
| 4 | `__memcpy_avx512_unaligned_erms` (call site `compiler/ingest/frozen_bind/unit_bind.blood:295`) | 3.32 | 1.1 to 5.5 | 10 |
| 5 | `__strcmp_evex` (no user location) | 2.32 | 1.0 to 4.5 | 8 |
| 6 | `std.partition_blocks_5dd4…` (`std/slice.blood:1920`) | 2.12 | 1.0 to 4.5 | 10 |
| 7 | `std.partition_less_077e…` (`std/slice.blood:1884`) | 2.08 | 1.0 to 3.3 | 9 |
| 8 | `qfnthunk_2ac6…` (`std/slice.blood:1890`) | 2.02 | 0.9 to 3.7 | 9 |
| 9 | `std.slice.swap` (`std/slice.blood:20`) | 1.84 | 0.9 to 3.4 | 9 |
| 10 | `bind.Pack_for_u64` (`std/bind/pack.blood:234`) | 1.61 | 0.9 to 3.7 | 7 |

Inclusive (`BY=total`, pooled): the W2 check is 82 % under `blood.drive.qv2_run_in_resident_body` (`compiler/drive/session/execute.blood:1014`).
Under it, `checkout_edit_try_bind` (`compiler/drive/session/edit.blood:766`) is 45.7 % (per-run 38.8 to 50.5), and within it:

| inclusive, pooled mean % (min to max) | function and location |
|---|---|
| 29.1 (25.9 to 31.8) | `Session.fetch_input` (`compiler/store_v2/disk/admit.blood:934`) |
| 25.3 (22.7 to 27.5) | `Session.admit_input` (`admit.blood:511`) |
| 22.6 (19.0 to 25.7) | `Session.load_page` (`compiler/store_v2/disk.blood:181`) |
| 15.1 (13.5 to 16.1) | `Session.load_backing_page` (`compiler/store_v2/backing.blood:596`) |
| 15.0 (13.5 to 16.1) | `decode_backing_index` (`backing.blood:308`), via `try_load_backing_index` (`:427`) |
| 14.4 (13.1 to 16.1) | `validate_backing_index_bytes` (`backing.blood:286`) |
| 14.6 (11.9 to 18.3) | `std.hash.Blake3.update` (`std/hash.blood:1462`; inclusive, so it overlaps the line above) |
| 12.3 (10.3 to 14.0) | `std.slice.sort_unstable_by` (`std/slice.blood:1781`; the sort at `backing.blood:291`, inclusive) |

These are inclusive and overlap, so they do not add up. The other top-level stages (inclusive, pooled): `query_evaluate_in`
18.0 % (`compiler/query/session.blood:277`), `run_wave` 11.8 % (`compiler/query/wave.blood:2904`), `checkout_bind_bodies` 10.6 %
(`compiler/ingest/checkout.blood:521`).

### Facts: the trace stages (3 runs, `analyze-w2-stages`, exact `dur`)

| stage | mean (µs) | per run (µs) |
|---|---|---|
| discover | 5,709 | 5,764, 5,700, 5,663 |
| read | 1,516 | 1,521, 1,504, 1,523 |
| open_store | 445 | 444, 452, 438 |
| stage | 13,448 | 13,535, 13,430, 13,380 |
| prepare, select | 142, 35 | 141, 144, 141; 34, 36, 36 |
| **dispatch** | **41,889** | **27,408, 42,846, 55,414** |
| checkout_publish | 1,331 | 1,390, 1,294, 1,309 |
| render | 240 | 223, 237, 260 |

`dispatch` is the spread: its duration tracks the run's off-CPU, not its on-CPU. Per run, `dispatch` against the run's blocked sum: 27.4 ms
against 26.7; 42.8 against 46.5; 55.4 against 59.5. So the 28 ms swing in one stage is waiting, as far as these three runs show.
The windows of `analyze-w1-stages` (whole milliseconds) hold 1 to 10 samples each on this run length, so the stage-to-function
alignment below (run r2) is a few samples per window: `stage` (12 to 26 ms) has `std.hash.g4_mix`, `std.hash.g8` and
`std.partition_less` at the top, `dispatch` (26 to 69 ms) has `__memcpy`, `std.compress.zstd.huff_4stream`, `__memset`, and
`checkout_publish` (1.3 ms) has `g4_mix` and `compress_partial_chunk`. Those are the hash functions again, in a stage that is not a
hash stage by name (`stage`, the stage between `receipt_read` and `prepare`).

### Facts: off-CPU, blocked and preempted (perf tier)

- Off-CPU per run: 25 to 58 ms of a 63 to 72 ms target (median 28.8 ms); the blocked part is 19.8 to 30.5 ms in every host run, the
  preempted part is 0 in 6 runs and 8 to 35 ms in 4.
- The preempted intervals are single events, one or two per run, in different functions each time (`std.rt.arena_adopt` 34.0 ms,
  `std.rt.pool_env_scan_cstr` 27.0 ms, `std.hash.g4_mix` 19.0 ms). Pooled over 10 runs, none recurs in more than 2 runs. Reading (mine):
  these look like host scheduling (the host load was about 1), not compiler work.
- The blocked part is also single events of 10 to 17 ms, and the function at which each lands changes from run to run: `recorder.blood:222`,
  `bir.blood:516`, `btree.blood:369`, `intern.blood:866`, `recorder.blood:2374` and `:2431`, `prove/verify_bir.blood:186`,
  `pack.blood:229`. The blocking syscall is unknown (G4), so the user frame is where the wait was observed, not what it waited for.
- The strace oracle (below) puts four durable syncs in the check (`fdatasync` ×3, `fsync` ×1; 17.0 ms under `strace -T`), in the
  `db/k2` commit (`objects`, `journal`, `HEAD` by tmp file and rename, `owner.info`). The blocked events are of that size. Reading
  (mine, not shown): the four syncs are the most likely blocking calls, but the table cannot tie a wait to a syscall, so this is a
  hypothesis. `compiler/store_v2/disk/publish.blood:98` (`sync_directory`) shows up as a blocked location too (3.9 ms in one run).
- `BLOOD_JOBS=1`: blocked 26 to 122 ms, with one event of 70 to 102 ms in three runs (`verify_bir_own_cfg_stats`, `plan_cfg_with_memo`,
  `g4_mix`). Five runs are too few to read this; the on-CPU sample count matches the default (98 to 142). Reading (mine): the single-job
  wall is longer for waits that the default run does not see.

### Facts: syscalls and I/O

Strace oracle (`analyze-w2-runs oracle-strace`, one warm W2, `strace -f`, overhead included; counts of successful calls):
`newfstatat` 1,181, `pread64` 871, `openat` 783 (644 successful, 139 failed), `close` 662, `readlink` 184, `mmap` 106, `read` 105, `getdents64` 92.
The VM's eBPF table agrees on the two it counts: `pread64` 871 and `openat` 769 (140 errors).

By file (pid-aware, `analyze-w2-strace`; bytes returned by `read` and `pread64`):

| file or category | reads | bytes | opens |
|---|---|---|---|
| `db/k2/objects` (the store, one 7.0 MB file) | 451 | 1,045,102 | 164 |
| `db/k2/backing.idx` (the backing index, 1.9 MB) | 1 (one read of the whole file) | 1,914,896 | 11 (of `db/k2/backing`) |
| vendored package files under `pkgs/` (the scratch copy) | 278 | 3,769,601 | 189 |
| source copy (`src/`) | 102 | 174,629 | 125 |
| `db/k2-cache` | 13 | 36,217 | 39 |
| `/proc`, `/sys`, `/dev` | 58 | 159,146 | 29 |
| `/nix/store` (libraries) | 35 | 85,588 | 24 |
| frozen `std-store` (`sysroot.k2`) | 1 | 9,561 | 2 |
| `cache/v1` (workspace state) | 1 | 864 | 4 |

Writes: 11 calls, 65.6 KB. The file writes are in `db/k2` (`objects`, `journal`, the `HEAD` and `owner.info` temporaries) and
`db/k2-cache` (`memo.a`, `intern.a`); the rest are the wrapper's and the compiler's stdout. Nothing reached `~/.cache/blood`, `~/.blood`,
or the frozen set's files (only read).

The warm check reads 3.8 MB of vendored package files, in 278 reads, from 189 opens. Those include the test files of unimported packages
(`arrow_tests.blood` 238 KB, `binfmt_tests.blood` 197 KB, `lz4_tests.blood`, `block.blood`, `compute.blood`). Reading (mine): the package
set is hashed or scanned for each check, not only the packages the edit touches. The verifier is probably the lock check in
`compiler/drive_core/workspace/locked_cache.blood`; I did not read it, so this is a question for the compiler owners.

Syscall time (`analyze-w2-runs oracle-strace-t`, `analyze-w2-syscall-time`, `strace -f -T`, one warm W2):
`fdatasync` 3 calls, 12.8 ms; `fsync` 1 call, 4.2 ms; `pread64` 871 calls, 6.7 ms; `openat` 783 calls, 6.5 ms; `read` 102, 1.1 ms;
`rename` 2, 0.35 ms; `clone` 3, 0.3 ms; `write` 11, 0.2 ms. So the four syncs are the only call above 1 ms. Under `strace` the per-call
overhead is about 8 µs for `openat`, so the sync times are about the disk's.

### Facts: page faults and RSS

- Host: 3,892 minor faults per run (every run, to the fault), 12 major, max RSS 52 to 53 MiB (1,029 to 1,132 MiB for W1 in the
  Workloads section, so W2 is 20 times smaller).
- Fault hot spots (`top --kind fault`, one run): `std.bytes.memcpy` at `std/bytes.blood:2253` 450 faults; `_int_malloc` 276;
  `qv2_run_in_resident_body` at `compiler/drive/session/execute.blood:589` 251; `validate_backing_index_bytes` at
  `compiler/store_v2/backing.blood:286` 155; `__memset` at `compiler/query/wave.blood:1590` 144. The first two are 726 of the
  3,892 faults (19 %), and the `validate` line is the same function as the on-CPU table above.
- VM: 3,478 to 3,487 minor and 3,741 major faults per run, max RSS 26 to 27 MiB (the VM's accounting differs from the host's 52; not reconciled).

### Facts: thread balance under BLOOD_JOBS (`analyze-w1-threads.py`)

Host default (r1 and r4): 4 threads in the table, 3 to 4 with on-CPU samples, the busiest has 96.8 to 97.3 % of the on-CPU samples,
and one thread makes 90 % of them. `BLOOD_JOBS=1` (r2 and r4): the same, 97.2 to 97.4 %. So a warm check is single-threaded in
practice on this host, at both settings. The `processes` table shows `threads` 0 for the compiler (G8), so the thread count is from
the tables, not the process row.

### Facts: the per-process split (`top --kind processes`, host, 10 runs)

| | per run (min to max) |
|---|---|
| `blood` (the compiler, one process) on-CPU | 16.0 to 19.4 ms (median 18.2) |
| wrapper (`bash` ×4, `coreutils` ×3: the `w2 run` script, `dirname`, `env`) on-CPU | 1.8 to 3.8 ms |
| `blood` start / end on the run clock | 7.5 to 10.4 ms / 60.2 to 69.3 ms |
| `blood` off-CPU blocked / preempted (the three runs printed) | 18.7 to 24.5 / 0.0 to 27.0 ms |
| `blood` faults | 2,422 or 2,423 |

The wrapper's processes run before `blood` starts (7.5 to 10.4 ms into the run, about 12 % of the 78 ms median wall) and do no compiler work.
Short processes have `argv_source: none` (a `dirname` in the wrapper, G14), and `comm` is empty for one `bash` (G8). There are no
clang or lld processes in a check, so the W1/W3 split (blood vs clang vs lld) does not apply.

### Seal cost (W2)

`bloodhound seal` on a W2 capture: 351 and 354 ms wall (rc 0). The target ran 65 ms. The seal is therefore about 5 times the target's
wall for this workload, and mostly a fixed cost of writing the tables and summary (the scale piece's finding, `summarize` and
`write_run`); the peak memory of the seal was not measured for W2.

### Oracles

Same workload, fresh per run (`prep` then one measurement):

- `perf record -F 4999 -o … -- scripts/bloodc/w2 run D` (flat, default event `cycles:u`; 5 runs, 282 samples in run 1), pooled
  with `analyze-w2-oracle-pool perf`. The top 10 of `perf report --no-children -n`, percent of the run's samples:
- `blood profile --bin <frozen> --sample --lines --runs 1 --warmup 0 -- --db D check` (5 runs, 23 samples each at 999 Hz, its own
  `perf record`), pooled with `analyze-w2-oracle-pool blood`.

Top 10, side by side (bloodhound host pooled, `analyze-w2-pool`, self share; perf, flat, 5 runs):

| # | bloodhound (self %) | perf (self %, cycles:u) |
|---|---|---|
| 1 | `std.hash.g4_mix` 6.55 | `std.hash.compress_8chunks_x8_blocks` 7.93 |
| 2 | `std.hash.g8` 5.67 | `std.order_cmp_a92f…` 6.09 |
| 3 | `std.order_cmp_0a92…` 4.20 | `std.hash.compress_cv` 4.17 |
| 4 | `__memcpy_avx512…` 3.32 | `std.hash.compress_chunk` 3.03 |
| 5 | `__strcmp_evex` 2.32 | `blood_blood.drive.Pack_for_K2RunRevocation_6b44…` 2.97 |
| 6 | `std.partition_blocks_5dd4…` 2.12 | `__memmove_avx512…` 2.64 |
| 7 | `std.partition_less_077e…` 2.08 | `qfnthunk_2ac6…` 2.62 |
| 8 | `qfnthunk_2ac6…` 2.02 | `std.partition_blocks_5dd4…` 2.48 |
| 9 | `std.slice.swap` 1.84 | `blood_compiler.Pack_for_LayoutHash_938e…` 2.28 |
| 10 | `bind.Pack_for_u64` 1.61 | `std.seek_088a…` 2.00 |

The same functions are in both lists (the comparator, `qfnthunk`, `partition_blocks`, the memory copy, and the Blake3 family). They
differ in grain. perf sees the out-of-line symbols: the Blake3 family is 18.2 % (`compress_8chunks_x8` + `compress_cv` + `compress_chunk`
+ `compress_partial_chunk` + `compress_4chunks_x4`). bloodhound's self shares put the same code on source lines: `g4_mix` + `g8` +
`g4` + `mix_round` = 15.1 %, and its inclusive `Blake3.update` is 14.6 %. Where they differ: `Pack_for_K2RunRevocation` (3.0 % in perf)
is not in bloodhound's top 25 at all. The bloodhound per-run range for `order_cmp` (2.7 to 8.7) covers perf's 6.1, so the gap is within
the run-to-run range; it is not evidence of a miss. Reading (mine): with about 100 samples a run, neither tool separates functions
of 2 % or less across runs; perf has more samples per run (282 against 104), so its tail is better.

`blood profile` pooled: `_dl_start` 15.0 % (in 5 of 5 runs, 9 to 26 %), `std.hash.g8` 8.3 %, `_start` 4.0 %; the rest is at 1 to 2 % each.
At 23 samples a run, the startup functions dominate, and the list is not usable without many more runs. Its wall (118 ms, one run)
is 1.5 times the observed W2 under bloodhound, because it adds its own perf record. Reading (mine): at this run length `blood profile`
is worse than either of the others on resolution.

Oracles' limits, found here:
- `perf record -g` and `--call-graph fp` fail with "Failure to open any events for recording" at paranoid 2 (also with `-e cpu-clock:u`).
  `blood profile` retries with `perf record --all-user --user-callchains` and gets callchains; that is the incantation.
- `blood profile` needs `perf` on `PATH` (`nix shell nixpkgs#perf -c blood profile …`); the devshell has none.

### What bloodhound showed that the oracles did not

Each item: the fact, and whether perf or `blood profile` could produce it.

1. **Off-CPU time, with its blocked and preempted split, per run and per function.** Neither tool has it. perf could give waits with
   `perf sched record` / `perf sched latency` or `perf record -e sched:sched_switch`; not tried (needs tracepoints, unverified here).
2. **The per-process table** (7 wrapper processes, their on-CPU, faults and start/end). perf can split on-CPU by `pid`/`comm` with
   `perf report --sort pid,comm`, which covers the on-CPU part (parity); the spans and the off-CPU part are bloodhound's.
3. **The trace's stage durations against blocked time** (`dispatch` 27 to 55 ms tracks the blocked sum). perf cannot see the compiler's
   stages; `--self-profile-trace` plus bloodhound's samples can (`analyze-w2-stages`, `analyze-w1-stages`).
4. **Syscall counts and time** in the VM (eBPF: `pread64` 871 and `openat` 769, matching strace's 871 and 783). perf can count them with
   `perf trace -s` (not tried); `strace` is the oracle used here and gives bytes, which the eBPF table does not.
5. **Thread balance**: parity (perf has `--sort tid`).

Where bloodhound was at parity or worse:
- **On-CPU shares:** parity with perf for the top functions (the same list, the same order within the noise), and worse on
  resolution: 104 samples per run against 282 for `perf record` at a similar rate. The rate itself is not reconciled: `--hz 4999`
  gives about 1.6 kHz of samples over the target's wall (104 in 65 ms), perf's `cycles:u` gives about 4.3 kHz (282 in 65 ms).
- **Callchains and lines:** bloodhound's frames are inline-aware (the `g4_mix` line); perf's are symbols. Different grain; not scored.
- **Off-CPU attribution:** the blocking syscall is unknown (G4), and the user frame changes between runs for the same wait. Worse
  than `strace -T`, which shows the four syncs.
- **The VM tier:** 20 to 26 on-CPU samples in a 450 ms run (about 450 expected at 999 Hz). Worse than the host, and not usable.

### Reading (mine: the W2 analysis agent's, not the author's)

- A warm check after a one-line edit is 65 ms on the target, and the compiler is one thread for it: 97 % of on-CPU samples sit on one
  thread at both `BLOOD_JOBS` settings. Its on-CPU time is about 18 ms of CPU in the `blood` process, plus 2 to 4 ms of wrapper.
- The on-CPU work is about half the store path: `checkout_edit_try_bind` at 46 % (inclusive), through `fetch_input` and
  `load_page` to `validate_backing_index_bytes`. That path reads the 1.9 MB backing index (one read) and digests it and sorts its
  spans every check. Hashing (Blake3, `compress_*` in perf, `g4_mix`/`g8` here) is the largest single kind of on-CPU work, at 15 to 18 %.
- The off-CPU time is not the same as the on-CPU time: 25 to 58 ms of waits per run, and the `dispatch` stage's spread (27 to 55 ms)
  is that wait. The four durable syncs are the likely source (17 ms under strace), not confirmed.

### Candidate optimization targets (changing nothing; the agent's readings)

1. **Re-validating the backing index on every warm check.** `compiler/store_v2/backing.blood:253-298` (`validate_backing_index_bytes`):
   digest of the whole index body (line 270), then a sort of every frame span (line 291, `sort_unstable_by`, comparator
   `std/slice.blood:213`). Evidence: inclusive 45.7 % for `checkout_edit_try_bind`, 14.4 % for the validate, 14.6 % for Blake3 and
   12.3 % for the sort (overlapping); the 1.9 MB read per check (strace). Question for the owners: could an index already validated
   for the same `(seal, digest)` be reused in the process or on disk, and could the writer store the spans in start order so the
   sort (and its comparator) is a check, not a sort? Not changed here.
2. **Four durable syncs per check.** `db/k2` commit (`objects` fdatasync, `journal` fdatasync, `HEAD` tmp fdatasync + rename, directory
   `fsync` at `compiler/store_v2/disk/publish.blood:98`, `owner.info` rename). Evidence: `strace -T` 17.0 ms; blocked time 20 to 31 ms per
   run. Question: must a check that changes nothing (the warm edit is one line, but the check writes a new `HEAD`) pay all four?
3. **Package files read on each check.** 3.8 MB in 278 reads from `pkgs/` (189 opens), including test files of packages no member
   imports. Evidence: the `strace` file table. Question: is this the lock verification (`compiler/drive_core/workspace/locked_cache.blood`)
   hashing the whole package tree on every check? Not read.
4. **The hash functions in the query path.** The Blake3 family (`std/hash.blood`, `compress_*`) is 15 to 18 % of on-CPU in both
   tools. Part of it is item 1. The rest is not identified to a caller here.

### Gaps found (W2 additions, continuing G1 to G16 above)

- **G17. `top --kind off_cpu` reports milliseconds, and `top --kind on_cpu` reports percent, in the same column `value`.**
  Impact: a pooled table over both kinds mixes units; `analyze-w2-pool` labels the unit by `--kind`, and `metric` is the only
  in-band marker. Example: `std.rt.arena_adopt` `value` 34.03 with `metric: self_off_cpu_ms`. Workaround: read `metric`.
- **G18. The summary's off-CPU block has no blocked/preempted totals.** `headline.off_cpu_blocked_ms` and `…preempted_ms` are null, and
  `off_cpu` is an object with keys `0`, `1`, `2`. Impact: the per-run split needs a sum over `top --kind off_cpu -n 5000` rows. Workaround: the sum.
- **G19. The effective on-CPU sample count at `--hz 4999` is not the requested rate.** 104 samples in a 65 ms target (about 1.6 kHz),
  against 282 in `perf record -F 4999` cycles:u. Impact: the top 10 rank on about 100 samples per run, and the shares need pooling.
  Not reconciled (the event type, or a throttle, is my guess).
- **G20. The VM's eBPF tier gave 20 to 26 on-CPU samples per 450 ms run.** Expected about 450 at 999 Hz. Impact: the VM's on-CPU
  table is too thin to use, so the VM is used only for its syscall and off-CPU counts. Workaround: none; the host perf tier.
- **G21. Blocking calls cannot be tied to a syscall on either tier.** Restates G4 for W2: four syncs of 4 ms each (`strace -T`) are
  the likely blocked time, and the blocked rows put the wait at a different function in each run. Impact: the off-CPU rows can't
  justify a change. Workaround: `strace -f -T` (oracle) for the calls, not the attribution.
- **G22. The `top` rows carry no sample counts, only percent.** Impact: pooling across runs needs the run's sample total from
  `summary.json`, and inclusive shares cannot be combined exactly. Workaround: the total from `headline.samples_on_cpu`.
- **G23. `--from-ms/--to-ms` at whole milliseconds, on a 65 ms run, gives 1 to 10 samples per window.** (G1 restated for W2.) Impact: the
  stage-to-function alignment is a few samples per window, and the aggregate per stage needs the trace's durations, not the windows.
  Workaround: `analyze-w2-stages` for the durations, and the windows only as a hint.
- **G24. The eBPF syscall table has five names again** (G7 restated): 5 rows for the VM run (`newfstatat`, `pread64`, `openat`,
  `close`, `fstat`), while the strace log has `read`, `readlink`, `getdents64`, `mmap` and the rest. Workaround: strace.
- **G25. `perf record -g` and `--call-graph fp` fail; `blood profile` gets callchains with `--all-user --user-callchains`** (G12
  restated, with the working incantation). Impact: perf-based callchains need the retry. Workaround: that flag, via `blood profile`.
- **G26. `blood profile` on the compiler, one run, is 23 samples.** Oracle limit, not bloodhound's: `blood profile` at 999 Hz on a 118 ms
  run. Impact: the list is dominated by the startup functions. Workaround: pool over runs (`analyze-w2-oracle-pool blood`).
- **G27. `argv_source: none` and `threads 0` for the wrapper's short processes** (G14 and G8 restated for W2). Impact: 1 of the 8
  wrapper rows has no argv (a `dirname`), and no row has a thread count.

### Requests (shared files, not changed here)

- `scripts/test.d/bloodc.sh` (not edited, not in this piece's files): a syntax gate for `analyze-w2-*` (`bash -n`) would go there.
- `scripts/bloodc/inputs`, `common.sh`: none.
- `scripts/pinned-bloodhound`: unchanged, pin `9d3e4ab`.

## W3 (cold `blood build` of bloodhound, with its child processes)

Piece `analysis-w3`. Scripts: `scripts/bloodc/analyze-w3-runs` (the measurements: `host`, `jobs`, `trace`, `vm`, `seal`, and the oracles
`oracle-perf`, `oracle-blood`, `oracle-strace`, `oracle-strace-t`), `analyze-w3-digest` (one line per run, no `--kind fault`),
`analyze-w3-procs` (the per-process split by executable), `analyze-w3-pool` (pooled top functions with an `--exe` filter),
`analyze-w3-stages` (the `--self-profile-trace` spans placed on the observer's timeline). Reused: `analyze-w2-pool` (not used
for the W3 numbers: it has no `--exe`), `analyze-w2-strace`, `analyze-w2-syscall-time`, `analyze-w2-oracle-pool`,
`analyze-w1-threads.py`. The observer is the pin `9d3e4ab` (`scripts/pinned-bloodhound`), unchanged. Frozen set `47175141…`
(`scripts/bloodc/inputs --check`: every file matches), compiler `fa6abb6a…`. Host: Linux 7.4.0, 16 CPUs, 27 GiB. Load (1 min,
at the start of the runs where it was read) 1.0 to 2.9; other workers were on the host.

### Commands

    scripts/bloodc/inputs --check
    scripts/bloodc/analyze-w3-runs host w3-host-rN          # perf tier, cold prep, --hz 999 --fault-stacks --keep-raw, N = 1..5
    scripts/bloodc/analyze-w3-runs jobs w3-jobs1-rN         # BLOOD_JOBS=1, N = 1..2
    scripts/bloodc/analyze-w3-runs trace w3-trace-rN        # + the build with --self-profile-trace, N = 1..2
    scripts/bloodc/analyze-w3-runs vm w3-vm-rN              # eBPF tier in the VM: did not finish (below)
    scripts/bloodc/analyze-w3-runs seal RUNDIR              # re-seal the capture, timed (GNU time, wall and peak RSS)
    scripts/bloodc/analyze-w3-runs oracle-perf | oracle-blood | oracle-strace | oracle-strace-t
    scripts/bloodc/analyze-w3-digest RUNDIR...
    scripts/bloodc/analyze-w3-procs RUNDIR...
    scripts/bloodc/analyze-w3-pool --kind on_cpu|off_cpu [--exe SUBSTR] -n N RUNDIR...
    scripts/bloodc/analyze-w3-stages RUNDIR TRACE.json -n 3
    nix shell nixpkgs#uv -c uv run scripts/bloodc/analyze-w1-threads.py RUNDIR --brief

The build is `scripts/bloodc/w3` (`blood --db DIR/db build bloodhound.main --release --symbols -o DIR/out/bloodhound`). Nothing ran at
the same time as another measurement, except the digest and pooling of finished runs, which read the run directories only.

### Cache state

Cold, per the Workloads table: `w3 prep` makes a fresh scratch under `/tmp/opencode/bhw/w3-*` (empty `cache`, `objs`, `db`; the package copy),
and the observed command is the build. The scratch path is fixed for each series (`DIR` decides the binary's bytes, see Workloads).
Each host run took 13.6 to 15.7 s, so every series is short; sampling at 999 Hz gave 54k to 56k on-CPU samples per run.

### Run ids

| Set | Runs (under `runs/w3/`) |
|---|---|
| Host, perf tier, default jobs, `--hz 999` (5) | `w3-host-r1-20261227T073831-42bb`, `…r2-073913-d4e2`, `…r3-073958-803e`, `w3-host-r4-20261227T074750-b7f1`, `…r5-074834-7076` |
| Host, `BLOOD_JOBS=1` (2) | `w3-jobs1-r1-20261227T075011-a305`, `w3-jobs1-r2-20261227T075130-a81c` |
| Host, `--self-profile-trace` (2) | `w3-trace-r1-20261227T075358-1fef`, `w3-trace-r2-20261227T075442-e3ca` (each with `selfprofile-trace.json`) |
| Bare, no observer, GNU `time` (3) | not a run directory: `/tmp/opencode/bhw/bare-r{1,2,3}.time` |
| VM, eBPF tier | **no run directory**: `out/vm-runs/w3/w3-vm-r1-20261227T075548-05e8` and `out/vm-runs/w3dbg/dbg-20261227T082256-fc77` have a capture but no `run.json`, `summary.json` or tables (below) |
| Seal re-runs of r1 to r3 | `/tmp/opencode/w3seal/reseal-*` (not kept) |

### Numbers and spread (min to max; median in brackets)

| | host, default jobs (5) | host, `BLOOD_JOBS=1` (2) | host, trace (2) | bare, no observer (3) |
|---|---|---|---|---|
| wall (s) | 13.61 to 15.71 [13.83] (r1–r3 13.61–13.83; r4–r5 15.60–15.71) | 53.15, 53.10 | 15.73, 15.75 | 14.91 to 15.31 [14.99] |
| target wall (s) | 13.60 to 15.70 | 53.13, 53.07 | 15.72, 15.73 | not reported |
| user / sys (s) | 54.0 to 55.3 / 6.7 to 7.1 | 47.8 / 6.8 | 53.9 to 54.0 / 6.8 | 53.8 to 54.1 / 4.5 to 4.6 |
| on-CPU samples | 54,405 to 55,801 | 47,977, 48,056 | 54,386, 54,473 | not observed |
| off-CPU, all threads, sum (s) | 279 to 312 | 946, 967 | 324, 326 | not observed |
| off-CPU, sum of rows, blocked (s) | 262 to 293 | 878, 914 | 308 | not observed |
| off-CPU, sum of rows, preempted (s) | 10 to 17 | 24, 34 | 13 to 16 | not observed |
| max RSS, largest process (MiB) | 718 to 733 | 646, 649 | 711, 720 | 723 to 737 (GNU, the tree's largest) |
| minor / major faults (tree) | 1,485,855 to 1,492,288 / 692 to 801 | 1,436,789, 1,437,417 / 690 | 1,481,408, 1,488,169 / 694, 695 | not observed |
| voluntary / involuntary switches | 54,004 to 55,897 / 1,665 to 1,923 | 53,618, 55,457 / 1,590, 1,665 | 56,097, 56,467 / 1,739, 1,745 | not observed |
| IPC (counters, multiplexed) | 1.59 to 1.63 | 1.81 | not shown | not observed |
| drops | 78 (r1), 0 (r2–r5) | 0 | 0 | not observed |
| threads in table / with on-CPU samples | 675–676 / 413–418 | 676 / 398 | not run | – |

Counter multiplexing was on in every host run (`counter_mux_min` 0.50 to 0.50). The 15.6 and 15.7 s runs (r4, r5) came after the 13.6 s runs
within the same hour; the load at the start of the bare runs was 2.1 to 2.9 (the host runs' load was not recorded), so the load may explain the spread, not shown here. The observer's effect on wall:
bare 14.9 to 15.3 s (3 runs) against observed 13.6 to 15.7 s (5 runs): no difference beyond that spread was seen (reading: mine,
three runs are too few to call it).

The earlier Workloads figure for W3 (24.6 s, three rounds) is not reproduced today: the same build takes 15.0 s bare, with about the same user
CPU (54 s here, 56 s there). The gap is wall time, not work; I did not isolate its cause (load, or the state of the machine then).

### Seal cost (W3)

`bloodhound seal` on r1, r2, r3 (`analyze-w3-runs seal`, GNU time): wall 25.19, 25.22, 25.40 s; user 23.9 to 24.1 s; sys 0.9 s; peak RSS
1,529,036, 1,534,888, 1,537,072 KiB (1.5 GB). The run it re-seals took 13.6 s. For scale: the `scale` piece's 69 s compiler run
took about 12 s and 1 GB; this 13.6 s run with 790 processes and 1,464 per-thread spool files takes 25 s and 1.5 GB. Which part of the
seal spends this is not profiled here (the scale piece's reading: `summarize`/`finding_rows` and `write_run`).

### Facts: on-CPU hotspots (5 host runs; `analyze-w3-pool`)

Two views, each stated with its denominator. (a) All processes, share of the run's samples (sum of rows 93.3 % in r1). (b) `--exe compiler/blood`,
share of the compiler's own on-CPU samples (sum 100 %, checked). The `--exe` filter changes the denominator (gap G31).

(a) all processes, mean over 5 runs (min to max): `_int_malloc` 2.65 % (2.57 to 2.74), `__memcpy_avx512_unaligned_erms` 1.61 % (1.53 to 1.71),
`_int_free_create_chunk` 0.97 %, `unlink_chunk.isra.0` 0.90 %, `__libc_malloc` 0.81 %, `__libc_free` 0.75 %,
`llvm::SmallPtrSetImplBase::insert_imp_big` 0.59 %, `_dl_relocate_object_no_relro` 0.58 %, `do_lookup_x` 0.53 %, `__memcmp_evex_movbe` 0.51 %.
The rows are from clang (the libc and LLVM symbols) and the compiler; the top of the all-process list is allocator code.

(b) the compiler (`compiler/blood`, mean over 5 runs; share of its own samples; the source line is bloodhound's `user_location`):

| # | function | share % (min to max) | location (the line, from `~/.cache/bloodhound/bloodc/src`) |
|---|---|---|---|
| 1 | `__memcpy_avx512_unaligned_erms` | 4.79 (4.51 to 5.01) | `std/bind/pack.blood:367`: `Vec { items: unpack_buf(bytes, mut r)? }` |
| 2 | `_int_malloc` | 2.80 (2.65 to 2.91) | `std/rt/buf.blood:3252`: `let fresh: u64 = provide { std.rt.RtSys } { std.rt.RtSys.realloc(data, span) };` |
| 3 | `std.hash.g4_mix` | 1.80 (1.76 to 1.83) | `std/hash.blood:92`: `b = std.simd.u32x4.rotate_right(b ^ c, 7u32)` |
| 4 | `blood.prove.diff_build_adj` | 1.66 (1.50 to 1.88) | `compiler/prove/kernel/sssp.blood:122`: `sc.adj_head.set(au, ei.to_u32())` |
| 5 | `blood.prove.verify_bir_own_cfg_stats` | 1.62 (1.50 to 1.76) | `compiler/prove/verify_bir_own.blood:11383` |
| 6 | `blood.prove.diff_bounds_spfa_with_adj` | 1.46 (1.36 to 1.55) | `compiler/prove/kernel/sssp.blood:174`: `if sc.bell_stamp.get(bu) < base || cand < sc.bell_dist.get(bu) {` |
| 7 | `bind.enter_record` | 1.36 (1.27 to 1.48) | `std/bind/pack.blood:85`: `if r.depth >= 200 || cost > r.budget { fail Malformed { at: r.at } }` |
| 8 | `std.compress.zstd.find_sequences_nodict_fast` | 1.34 (1.26 to 1.41) | `std/compress/zstd/encode/match_find.blood:486`: `hs[ks] = fps | pos1` |
| 9 | `std.hash.g8` | 1.21 (1.17 to 1.28) | `std/hash.blood:752`: `a = (a + x) + b` |
| 10 | `blood_compiler.StampBuf.get` | 1.09 (0.98 to 1.15) | `compiler/bir/scratch.blood:66` |
| 11 | `unlink_chunk.isra.0` (libc) | 1.03 | (libc, no user location) |
| 12 | `std.rt.slab_pop` | 1.01 (0.92 to 1.08) | `std/rt/slab.blood:713` |
| 13 | `std.compress.zstd.find_sequences_nodict_17` | 0.96 | `std/compress/zstd/encode/match_find.blood:333` |
| 14 | `std.swar_h2` | 0.87 | `std/map.blood:84` |

The compiler's own on-CPU is 13.0 s per run (the `processes` table's sum for the `compiler/blood` executable). Its top 14 rows are
about 25 % of that. The list is flat: no single user function is above 5 %, and the allocator (rows 2, 11, and the `free`s in
`std/rt/buf.blood:118` and `:1845`) is about 6 %. Line numbers are as bloodhound reports them; I did not check each against the
inlined frame.

### Facts: off-CPU, blocked and preempted (5 host runs, summed over threads, `analyze-w3-pool --kind off_cpu --exe compiler/blood`)

Per-run blocked total: 262 to 293 s (all processes), preempted 10 to 17 s. The compiler's own rows (mean per run, blocked / preempted):

- `std.hash.g8` (`std/hash.blood:760`, `simd<u8, 32> = …`): **122.0 s** (117.8 blocked, 4.2 preempted). 10x the next row. Its stacks in
  `top --stacks std.hash.g8` are compute frames only: `std.hash.hash_multi_chunk` → `compress_16chunks_into` → `compress_8chunks_x8_blocks` →
  `mix_block_x8` → `round_x8` → `g8`. A thread cannot block in that code, so I read this as the user frame of a parked worker (G37); unresolved.
- `std.hash.compress_8chunks_x8_blocks` (`hash.blood:863`) 13.5 s (13.5 blocked); `std.hash.zip32_pair_x8` (`hash.blood:685`) 13.4 s;
  `std.rt.pool_wake_parked_only_on` (`std/rt/sync.blood:2623`) 4.8 s; `syscall` (`std/rt/futex.blood:447`, the futex wait) 4.7 s; `std.rt.pool_preempt_scan`
  (`std/rt/sync.blood:1042`) 2.2 s, of which 93 ms preempted.
- Whole tree, clang's largest off-CPU rows: `do_lookup_x` 0.62 s (0.13 s blocked), `_dl_relocate_object_no_relro` 0.60 s (0.32 s blocked).
  `ld.lld` (one per run) 1.07 s blocked, 0.09 s preempted, 0.05 s on-CPU: the link is 0.22 s in the trace, so the blocked time is threads
  waiting in the linker's pool or I/O; not split further.

Cross-check with the oracle (`strace -f -T`, one run, `oracle-strace-t`): `futex` resumed calls 141,700 with 268.7 s summed, `wait4`
23,487 with 50.4 s summed, `read` 11,824 (0.8 s), `write` 42,243 (0.6 s), `openat` 20,292 (0.3 s). The futex and `wait4` sum (319 s) is the same
order as bloodhound's blocked sum (262 to 293 s), counted differently (strace counts calls, bloodhound counts thread time). The strace
time per call cannot be tied to a frame (G21).

### Facts: syscalls and I/O (strace oracle, one cold build, `oracle-strace`; the perf tier has no syscall table)

`analyze-w2-strace` over the `strace -f` log (strace overhead not measured; these are counts and bytes):

| Category | Files (top) | Reads: calls, bytes read |
|---|---|---|
| compiler binary (frozen) | `compiler/blood`, 2 opens | 2 calls, 149.1 MB |
| frozen std-store | `std.names` 19.7 MB, `backing.pack` 18.7 MB, `std.sources` 11.8 MB, `std.front` 10.3 MB | 253 calls, 73.8 MB |
| store cache (`db/k2-cache`) | `build/cursor/backing` (scratch) | 301 calls, 18.7 MB |
| other tmp (`/tmp/nix-shell.*`, the link's `out/.b2-link-*`) | the link temp 14.3 MB | 1,118 calls, 58.2 MB |
| nix store (libs, tools, headers) | `gconv-modules-extra.conf` and the clang libraries | 5,481 calls, 13.0 MB; 20,053 opens |
| package cache (scratch) | pkg sources | 488 calls, 6.7 MB |
| source copy | the checkout | 422 calls, 1.9 MB |
| `/dev/null` | not explained (see below) | 18,387 calls, 70.2 MB |
| untracked fds | not attributed (G33) | 13,583 calls, 45.4 MB |

Totals: 58,689 write calls, 372.6 MB written (the helper gives writes as one total, not per file), 16,057 failed opens (not broken down).
The `/dev/null` row is unexplained: the helper's byte count for it is 70 MB, and reads of `/dev/null` return nothing, so the helper's byte
rule for that row needs a check (not done). The write audit in the Workloads section (no write under `~/.cache/blood`) is not contradicted here,
but the per-file write split is missing, so it is not confirmed for this run either.

Blocking calls from `strace -f -T` (`analyze-w2-syscall-time`, plus my pairing of `<... name resumed>`): `fdatasync` 7 calls, 88 ms
total (12.6 ms average, not a maximum); `fsync` 14 calls, 61 ms (4.3 ms average); `clone` 198 calls, 25 ms; `clone3` 26, 1.4 ms; `openat` 22,508 direct
calls, 183 ms. The syncs are small; the time is in the waits (futex and `wait4`).

### Facts: per-process split (5 host runs, `analyze-w3-procs`, mean per run)

| Executable | processes per run | on-CPU (s) | blocked (s) | preempted (s) | minor faults |
|---|---|---|---|---|---|
| `compiler/blood` (the inputs' frozen binary) | 158 | 13.06 (root process 13.04) | 234.9 (all threads, summed) | 7.7 | 284,128 |
| `clang-21` | 158 | 41.42 | 0.29 | 4.62 | 1,000,354 |
| `bash` (the nix clang wrapper) | 641 | 0.51 | 43.9 | 2.05 | 92,165 |
| `coreutils` (`mktemp`, `rm`) | 317 | 0.07 | 0.01 | 0.00 | 36,494 |
| `ld.lld` | 1 | 0.05 | 1.07 | 0.09 | 10,019 |
| `expand-response-params` | 1 | 0.00 | 0.00 | 0.00 | 58 |

Reading (mine): the `compiler/blood` row is one root process doing 13 s of on-CPU work and 157 short re-execs of the same binary that
together do about 16 ms; the 158 clang processes do 41 s, which is three quarters of the tree's on-CPU. The `bash` count (641) is the
nix wrapper's own shell steps. I did not check what each of the 157 re-execs is (the `ppid` is not in the table).

### Facts: page faults and RSS

- Tree: 1.49 M minor faults and 0.7 k major per run. clang: 1.00 M (6.3 k per process on average, 7 k to 22 k); the compiler: 284 k (root 286 k).
- Largest process RSS 718 to 733 MiB (headline); GNU time's figure for the tree is 723 to 737 MiB (740,448 to 755,092 KiB).
- `top --kind fault` (`--fault-stacks` on) did not finish: killed after 400 s on r1 (G28). The fault ranking is not available for W3.

### Facts: thread balance under BLOOD_JOBS (`analyze-w1-threads.py --brief`)

| | default jobs (r2) | `BLOOD_JOBS=1` (r1) |
|---|---|---|
| threads in table | 676 | 676 |
| with on-CPU samples | 413 | 398 |
| busiest thread's share of samples | 4.51 % | **19.29 %** |
| threads for 90 % of samples | 84 | 83 |
| wall (s) | 13.67 | 53.15 |

The source gives the default as `min(cores, max(1, ram_gib / 2))` (`compiler/drive/session/root_key.blood:10`), which is 13 on this host:
that is from the comment, not measured here. With `BLOOD_JOBS=1` the busiest thread takes a fifth of the samples and the wall is 3.9x the
default (a serial bottleneck). The default's busiest thread is 4.5 %, so the parallel work is spread. The `--self-profile-trace` stages
(next) show where the parallel part is.

### Facts: stages (`--self-profile-trace`, 2 runs, `analyze-w3-stages` and the trace's `dur`)

The trace's durations, ms (r1 / r2): `discover` 0.5 / 0.5 and 81.4 / 27.9 (the second span of `discover`); `read` 16.4 / 23.5; `open_store`
28.1 / 30.2; `stage` 124.2 / 122.2; `prepare` 10.1 / 10.0; `select` 14.9 / 14.7; **`dispatch` 2,153.0 / 2,130.2**; `checkout_publish` 27.9 / 28.0;
`artifact_prep` 15.9 / 15.4; `close` 200.8 / 198.5; `product_prep` 11.5 / 11.6; `release_for_emit` 67.0 / 68.9; **`emit` 12,596.7 / 12,619.4**;
of which `clang` 11,517.2 / 11,539.4 (from 3,742 ms to 15,274 ms into the run); `link` 215.0 / 220.3; `render` 0.3. The trace's metadata
has `peak_rss_bytes`, `stage_ns`, `wall_ns`, `slowest`.

Alignment with the samples (`analyze-w3-stages`, approximate, run r1): the origin is the trace's `target` phase start; the `attach`
phase is 15.2 ms wide, so the error bound is that. Within the `emit` window, the on-CPU top is the allocator (`_int_malloc` 2.7 %,
`__memcpy` 1.1 %, `_int_free_create_chunk` 1.0 % of the window's samples) and it is clang's code, as the `clang` window shows;
within `dispatch` it is `__memcpy` 4.2 %, `std.hash.g4_mix` 2.2 %, `blood.prove.diff_build_adj` 2.0 %; within `checkout_publish`
and `close` it is zstd's `find_sequences_nodict_fast` (31 % of the windows). The windows are whole milliseconds (G1), so the
short stages (`discover`, `receipt_read`, `render`) carry 0 to 1 samples and are not read.

Reading (mine): 2.15 s of `dispatch` is the compiler's own work (the prover shows in it), and `emit` is 12.6 s of which 11.5 s is the
clang stage, which runs with about 3.6 cores on average (41.4 s of clang's CPU over 11.5 s of wall). So about 85 % of the wall is the
clang stage. The clang stage is therefore the first place to look, before the front end.

### Oracles

Same workload (cold build, `w3 run`), `perf record -F 999` (`cycles:u`, 2 runs, 63.7 k samples each) and `blood profile --sample --lines`
(2 runs, 288 samples each). `nix shell nixpkgs#perf` for perf (perf_event_paranoid 2 allows the user-space profile).

Top 10 on-CPU functions, all processes (bloodhound: 5 runs, share of the run's samples; perf: 2 runs, share of the run's samples):

| # | bloodhound | % | perf (`cycles:u`) | % |
|---|---|---|---|---|
| 1 | `_int_malloc` | 2.65 | `_int_malloc` | 2.36 |
| 2 | `__memcpy_avx512_unaligned_erms` | 1.61 | `__memmove_avx512_unaligned_erms` | 1.60 |
| 3 | `_int_free_create_chunk` | 0.97 | `malloc` | 0.77 |
| 4 | `unlink_chunk.isra.0` | 0.90 | `cfree@GLIBC_2.2.5` | 0.70 |
| 5 | `__libc_malloc` | 0.81 | `__memcmp_evex_movbe` | 0.68 |
| 6 | `__libc_free` | 0.75 | `llvm::SmallPtrSetImplBase::insert_imp_big` | 0.66 |
| 7 | `llvm::SmallPtrSetImplBase::insert_imp_big` | 0.59 | `_int_free_create_chunk` | 0.66 |
| 8 | `_dl_relocate_object_no_relro` | 0.58 | `do_lookup_x` | 0.55 |
| 9 | `do_lookup_x` | 0.53 | `_dl_lookup_symbol_x` | 0.51 |
| 10 | `__memcmp_evex_movbe` | 0.51 | `unlink_chunk.isra.0` | 0.50 |

The two lists agree on the set and nearly the order; the shares differ by up to 0.3 points, within the spread (perf has 16 % more
samples per run). Also the `blood profile` run: its top is `start_thread` 19.5 % (16.3 to 22.7) and `__GI___clone3` 7.8 %, which
are thread-entry frames as leaves, so the flat list does not rank user code (G38).

What bloodhound showed that the oracles did not (each: the fact, and whether perf or `blood profile` could produce it):

1. **Per-process on-CPU, blocked, preempted and faults, with the executable and the argv-sourced process list.** perf can give on-CPU
   per pid with `perf report --sort pid,comm` (parity for on-CPU). Blocked and preempted per process need `perf sched` (not tried).
   `blood profile` cannot.
2. **Off-CPU time by function, split blocked/preempted, summed over threads** (262 to 293 s of blocked time per run). perf needs the
   `sched:sched_switch` tracepoints (not tried); `blood profile` does not have it. The strace oracle gives the same order (319 s) but no frames.
3. **The stage windows against samples** (`dispatch` vs `emit`/clang). perf cannot see the compiler's stages; the trace plus bloodhound's
   samples can (`analyze-w3-stages`), with the caveat of the origin.
4. **Thread balance**: parity (perf can `--sort tid`); the `BLOOD_JOBS=1` busiest-thread share (19.3 %) is the same fact.

Where bloodhound was at parity or worse:
- **On-CPU shares**: parity with perf for the top 10 (same functions, shares within 0.3 points), and fewer samples per run (55 k against
  64 k). Not a reason to prefer either.
- **`blood profile`**: worse here: the top is thread-entry frames, and 288 samples per run.
- **Off-CPU attribution to a frame**: worse than `strace -T`: the largest blocked row (`std.hash.g8`, 122 s) has compute frames only, and no
  call can be tied to it (G21, G37).
- **Syscalls and file traffic**: none on the perf tier; the eBPF tier did not finish (below), so bytes come from strace only.
- **Faults by function**: `top --kind fault` did not finish (G28); `perf record -e page-faults` would give per-function faults (not tried).

### The eBPF tier in the VM (did not finish)

- `analyze-w3-runs vm` (`scripts/vm-run --timeout 1500`, 2 vCPU, 2048 MiB): the build printed `ok: built bloodhound.main`; the capture was written
  (`bpf-*.bin`, `perf-*.bin`, `procs.jsonl`, `procscan.json`; the last write at the target's exit); the VM powered off only at the 1,500 s timeout
  (`vm-run: timed out after 1500s`). No `run.json`, no `summary.json`, no tables. A second attempt was killed by hand after 1 min.
- Diagnostic: `vm-run --timeout 600` of `bloodhound run` with the same build, with the stderr kept: the observer had not returned after 5 min
  (`observer-rc` was not printed), no `run.json`. `bloodhound seal` on the r1 capture refused: `the capture is incomplete: …/run.json is missing`.
- Not isolated: the W1 and W2 VM runs did finish (earlier sections), so the difference is W3's size (about 158 compiler and 158 clang
  execs, 1,464 perf spool files, 13.6 s of build) or the end-of-run drain of the eBPF tier. The VM's RAM was not the limit: the build
  alone needs 731 MiB, and the seal (1.5 GB) was never reached.
- So for W3 there is no eBPF table, no `top_syscalls`, and no seal in the VM. The VM is not used further here (G29).

### Candidate optimization targets (changing nothing; the agent's readings)

1. **The clang stage** (`emit`, 12.6 s of 15.6 s; `clang` 11.5 s, about 3.6 cores). Evidence: the trace spans, the process split (41 s of clang
   CPU, 158 processes), `BLOOD_JOBS=1` at 53 s. Location: `compiler/emit/cc/stage.blood:70` (`emit_stage_jobs`) and `:200`
   (`emit_libllvm_objs`). A reading: the width of the clang stage is the lever, not the front end.
2. **Per-clang startup cost**: `_dl_relocate_object_no_relro`, `do_lookup_x`, `_dl_lookup_symbol_x` are about 1.6 % of all samples (about
   0.9 s of CPU per run), and clang's faults are 6.3 k per process (1.0 M per run). Evidence: the all-process top 10 and the per-process
   table. Candidates: fewer clang launches per object (the 158), or a link mode with less relocation (`-z now` off / prelinked, or
   a static clang). The clang command line is built in `compiler/emit/cc/`; I did not read it.
3. **The allocator in the compiler**: `_int_malloc` 2.8 % of its own samples; the `std.rt.buf` path (`std/rt/buf.blood:3252` realloc; `:1845`
   the cache-class choice; `:118` free). Evidence: the `--exe` list and the all-process list agree. A candidate is a slab or arena for
   the common sizes (`std.rt.slab` exists: `std/rt/slab.blood:713` is 1.0 %).
4. **The hash in `std/hash.blood`**: `g4_mix` (92) 1.8 %, `g8` (752) 1.2 % of on-CPU, and the 122 s of `g8` off-CPU. The off-CPU part is the
   largest single fact of this run, and I do not know its cause (G37). First step: find the waiter (a `strace -f -T -e futex` split by the
   thread that waits in `hash_multi_chunk`).
5. **zstd in the store writes** (`checkout_publish`, `close`: 200 ms and 28 ms; `find_sequences_nodict_fast` 31 % of those windows;
   `std/compress/zstd/encode/match_find.blood:486`). A reading: the compression level for the store's artefacts is a candidate.
6. **The prover in `dispatch`** (2.15 s, on the front end's path; `sssp.blood:122` and `:174`, `verify_bir_own.blood:11383`, together about 4.7 %
   of the compiler's own samples). Whether it is on the critical path is not shown: the clang stage starts at 3.7 s, and the dispatch ends at 2.4 s.

### Gaps found (W3 additions, continuing G1 to G27 above)

- **G28. `top --kind fault` does not finish on a W3 run.** r1 (13.6 s, 1.49 M faults, `--fault-stacks`): killed after 400 s, no output
  (`timeout 400 bloodhound top <run> --kind fault -n 5`). Impact: no per-function faults for the build. Workaround: the processes table and the
  headline; `perf record -e page-faults` not tried. `top --kind on_cpu` (770 ms) and `off_cpu` (785 ms) on the same run do finish.
- **G29. The eBPF tier does not finish a W3 run in the VM.** The capture is written up to the target's exit; `run.json` never appears; the
  observer does not return (VM `timed out after 1500s`; a 600 s diagnostic). `seal` refuses (`capture is incomplete`). Impact: no syscall
  table, no seal, in the VM for W3. Workaround: none. Repro: `scripts/bloodc/analyze-w3-runs vm w3-vm-r1` inside the devshell.
- **G30. `top --kind processes` reports `threads: 0` for every process** (G27 restated for W3, 790 processes in 5 runs). Impact: no per-process
  thread count; the balance is only for the tree (`analyze-w1-threads.py`).
- **G31. `top --exe X` changes the denominator.** The shares are of X's own samples (checked: `--exe compiler/blood` sums to 100 %), while the
  unfiltered `__memcpy` is 1.61 % and the compiler's is 4.79 %. Impact: a table that mixes the two is wrong by a factor of 3 for some rows.
  Workaround: `analyze-w3-pool` writes the filter into its output; say the denominator in every table.
- **G32. `analyze-w2-syscall-time` cannot name resumed calls.** `<... futex resumed>` lines are counted as `<...`: 240,596 lines, 321 s summed,
  with no name. Impact: the blocking calls by name need a pairing. Workaround: my pairing (`grep` over `resumed>`, summed per name, in this section).
- **G33. `analyze-w2-strace` leaves 45 MB in `untracked fd` rows** (13,583 calls): fds opened before the trace or inherited. Impact: about a
  seventh of the bytes are not attributed. Workaround: none; reported as untracked.
- **G34. The perf tier has no syscall facts for W3** (`syscalls: 0`, `top_syscalls` empty; G7 and G24 restated). Impact: file traffic and
  blocking calls are strace-only.
- **G35. Seal cost: 25.2 s and 1.53 GB for a 13.6 s run.** Three re-seals, GNU time. Impact: the seal is 1.9x the run and needs more RAM than the
  VM's default; no phase breakdown is in the output. Workaround: none here.
- **G36. Stage windows are whole ms** (G1 restated): spans under 1 ms (`discover`, `receipt_read`, `render`) carry 0 to 1 samples. Workaround:
  round outward (`analyze-w3-stages`).
- **G37. An off-CPU row whose frames are all compute.** `std.hash.g8` (`hash.blood:760`) is 122 s per run of blocked time, and its stacks
  (`top --stacks std.hash.g8`) are `hash_multi_chunk` → `compress_16chunks_into` → `compress_8chunks_x8_blocks` → `mix_block_x8` → `round_x8` → `g8`.
  Impact: the largest blocked row cannot be a computation's block; either the wait's frame is lost, or the frame is the parked worker's
  last user frame (G21). Workaround: none yet; `strace -f -T -e futex` split by thread is the test.
- **G38. `blood profile` (oracle) puts 16 % of self samples in `start_thread`** (288 samples per run, `--sample --lines`, `perf_event_paranoid 2`
  retry). Impact: the flat list is the thread-entry frames; the oracle is weak for this workload. Not bloodhound's; recorded for the comparison.
- **G39. Drops and multiplexing.** 78 samples dropped in r1 (0 in r2 to r5), and the counters were multiplexed (`counter_mux_min` 0.50) in every host
  run, so the IPC is a scaled value. Impact: a small one for the shares; the IPC claim needs care.

### Requests (shared files, not changed here)

- `scripts/test.d/bloodc.sh` (not edited): a `bash -n` line for `analyze-w3-*` would go there.
- `scripts/pinned-bloodhound`: unchanged, pin `9d3e4ab`.
- `scripts/vm-run` / `docs/vm.md`: the W3 eBPF hang (G29) is for whoever owns the eBPF tier; the VM is not changed here.

## W4 (`blood test pkg/analyze`, one package's tests, cold)

Piece `analysis-w4`. Scripts: `scripts/bloodc/analyze-w4-runs` (the measurements: `host`, `jobs`, `trace`, `timed`, `bare`, `vm`, `seal`, and the
oracles `oracle-perf`, `oracle-blood`, `oracle-strace`, `oracle-strace-t`), `analyze-w4-syscall-time` (blocking calls; names the resumed
calls, which G32 says the W2 helper cannot), `analyze-w4-stages` (the stage table). Reused as they are: `analyze-w3-pool`,
`analyze-w3-procs`, `analyze-w3-digest`, `analyze-w3-stages`, `analyze-w2-strace`, `analyze-w2-oracle-pool`, `analyze-w1-threads.py`.
Observer: the pin `9d3e4ab` (`scripts/pinned-bloodhound`), unchanged. Frozen set `47175141…` (`scripts/bloodc/inputs --check`: every file
matches), compiler `fa6abb6a…`. Host: Linux 7.4.0, 16 CPUs, 27 GiB. The load was not recorded per run in this series (W3 recorded it).
Every test check printed `ok listed=0 picked=57 executed=57 passed=57 failed=0 skipped=0 refused=0` (host, jobs, trace, VM).

Pure analysis: nothing in the compiler clone, std or upstream was changed, and nothing was pushed or sent.

### Commands

    scripts/bloodc/inputs --check
    scripts/bloodc/analyze-w4-runs host w4-host-rN            # perf tier, cold prep, --hz 4999 --fault-stacks --keep-raw, N = 1..5
    scripts/bloodc/analyze-w4-runs jobs w4-jobs1-rN           # BLOOD_JOBS=1, N = 1..2
    W4_JOBS=4 scripts/bloodc/analyze-w4-runs jobs w4-jobs4-r1 # BLOOD_JOBS=4, one run (the other value)
    scripts/bloodc/analyze-w4-runs trace w4-trace-rN          # --self-profile-trace, N = 1..2
    scripts/bloodc/analyze-w4-runs timed w4-timed-rN          # the host run inside GNU time: includes the seal, N = 1..2
    scripts/bloodc/analyze-w4-runs bare rN                    # no observer, GNU time -v, N = 1..3 (out/bloodc/bare-w4/)
    scripts/bloodc/analyze-w4-runs vm w4-vm-r1                # eBPF tier in the VM (stages the set under out/bloodc/inputs)
    scripts/bloodc/analyze-w4-runs oracle-perf                # W4_ORACLE_N (2) perf record runs (out/bloodc/oracles-w4/perf)
    scripts/bloodc/analyze-w4-runs oracle-blood               # 2 blood profile runs (out/bloodc/oracles-w4/blood-profile)
    scripts/bloodc/analyze-w4-runs oracle-strace              # one strace -f run (file traffic, bytes)
    scripts/bloodc/analyze-w4-runs oracle-strace-t            # one strace -f -T run (blocking calls and their time)
    scripts/bloodc/analyze-w4-syscall-time LOG                # from the -T log
    scripts/bloodc/analyze-w2-strace LOG 15                   # file traffic, from the non -T log
    scripts/bloodc/analyze-w3-pool --kind on_cpu|off_cpu [--exe X] -n N RUNDIR...
    scripts/bloodc/analyze-w3-procs RUNDIR...   /   scripts/bloodc/analyze-w3-digest RUNDIR...
    scripts/bloodc/analyze-w3-stages RUNDIR TRACE.json -n 2   (drop its first line, the origin note, before `analyze-w4-stages`)
    nix shell nixpkgs#uv -c uv run scripts/bloodc/analyze-w1-threads.py RUNDIR --brief

The oracle is `perf record -F 4999 --all-user --user-callchains`. The brief's `--call-graph fp` fails at `perf_event_paranoid 2`: it asks
for kernel callchains (the failure is in the first attempt's log). `--all-user --user-callchains` (the flags `blood profile` uses) records.

**Cache state.** Every observed run began with a fresh `scripts/bloodc/w4 prep` (empty `cache`, `objs`, `db`, the package copy), under
`/tmp/opencode/bhw/w4-*` on the host. The verdict cache is off (`BLOOD_NO_VERDICT_CACHE=1`). In the VM the scratch is under the VM's
tmpfs `/tmp`. No write reached `~/.cache/blood` or the frozen set (the W1 write audit still holds for W4's command).

### Run ids (under `~/.cache/bloodhound/bloodc/runs/w4/`)

| Set | Runs |
|---|---|
| Host, perf tier, default jobs, `--hz 4999` (5) | `w4-host-r1-20261227T090106-a243`, `…r2-090123-c01d`, `…r3-090138-c6d1`, `…r4-090151-542b`, `…r5-090205-0aca` |
| Host, `BLOOD_JOBS=1` (2) | `w4-jobs1-r1-20261227T090245-92e4`, `…r2-090302-027f` |
| Host, `BLOOD_JOBS=4` (1) | `w4-jobs4-r1-20261227T090449-ed6a` |
| Host, `--self-profile-trace` (2) | `w4-trace-r1-20261227T090318-5e30`, `…r2-090331-fbc8` (each with `selfprofile-trace.json`) |
| Host, inside GNU time, seal included (2) | `w4-timed-r1-20261227T090422-6491`, `…r2-090436-3ea3` |
| Bare, no observer, GNU `time -v` (3) | not run directories: `out/bloodc/bare-w4/bare-r{1,2,3}.time` |
| Bare in the VM, no observer, run only (2) | not kept: the VM's /tmp; numbers below (`out/bloodc/w4-analysis/vm-bare.sh`) |
| VM, eBPF tier (1) | `w4-vm-r1-20261227T091153-19d0` (complete: `summary.json`, `tables/`, `sketches/`) |

Oracle outputs: `out/bloodc/oracles-w4/` (`perf/perf-self-{1,2}.txt`, `blood-profile/bp-{1,2}.txt`, `strace-w4.log`,
`strace-w4-t.log`). Helper outputs: `out/bloodc/w4-analysis/` (the pools, the procs split, the strace summaries, the stage table).

### Numbers and spread (host perf tier, 5 runs, default jobs; min to max; median in brackets)

| Quantity | Value | Source |
|---|---|---|
| Headline wall (target) | 2.36 to 4.41 s [2.47 s]; r1 4.41, r2 4.12, r3 2.38, r4 2.36, r5 2.47 | `summary.json` |
| User, system CPU | 4.85 to 5.02 s; 2.11 to 2.19 s | headline |
| Peak RSS (largest process) | 410 to 416 MiB | headline |
| Minor faults | 422,494 to 426,221 per run; major 594 to 613 | headline |
| On-CPU samples at 4999 Hz | 24,857 to 25,395 per run | headline |
| Off-CPU, summed over threads | 36.2 to 68.3 s (r3 to r5: 36 to 38 s) | headline |
| Blocked / preempted, summed over threads | 63.3, 54.5, 35.1, 31.1, 34.7 s / 4.0, 6.7, 2.2, 4.7, 2.4 s | `digest` |
| Drops, counter multiplexing (min) | 0 (35 in r5), 0.50 to 0.51 | headline |
| IPC | 2.00 to 2.02 | headline |

Other series (wall as the observer's headline target, and the GNU wall where stated):

| Series | Wall (s) | Notes |
|---|---|---|
| `BLOOD_JOBS=1` (2) | 6.03, 6.29 | 2.6 x the default; user 4.37 s; off-CPU 100 to 105 s; IPC 2.15 |
| `BLOOD_JOBS=4` (1) | 2.63 | user 4.54 s; drops 52 |
| `--self-profile-trace` (2) | 2.46, 2.47 | off-CPU 38.5, 40.1 s |
| Timed, whole `bloodhound run` (GNU, 2) | 10.76, 10.76 | target 2.33, 2.36 s; peak RSS 700 MB; see the seal below |
| Bare, no observer (GNU, 3) | 2.08, 2.06, 2.05 | user 4.84 to 4.93, sys 1.49 to 1.57; max RSS 417 to 423 MiB; minor faults 428k to 433k |
| VM, bare (run only, 2) | 11.80, 10.07 | in the VM the same command runs 5 x slower than on the host |
| VM, eBPF tier (1) | 19.70 (target 19.26) | user 4.59, sys 8.09 s; minor 398k, major 10,564; 131k voluntary context switches (host: 18k) |

Reading (mine): the observer's wall overhead on the host is 2.05 to 2.08 s bare against 2.36 to 2.47 s observed (+0.3 s, about 15 %).
The two slow first host runs (4.1 and 4.4 s, 54 and 63 s blocked) have no recorded cause: the load was not logged (G53).

### Facts: on-CPU hotspots (host, 5 runs pooled, `analyze-w3-pool `; each run weighted equally; percent of the run's samples)

Whole tree (blood, clang, bash, coreutils, ld.lld, cohort.bin). The user location is the innermost Blood frame; the line is
quoted from `~/.cache/bloodhound/bloodc/src`.

| # | Function | Mean % [min to max] | User location, and the line (quoted) |
|---|---|---|---|
| 1 | `__memcpy_avx512_unaligned_erms` | 3.20 [3.14 to 3.24] | `std/bind/pack.blood:367`: `Vec { items: unpack_buf(bytes, mut r)? }` (the `Vec` unpack copy) |
| 2 | `_dl_relocate_object_no_relro` | 2.42 [2.25 to 2.52] | none (ld.so; see the per-exe split) |
| 3 | `blood.prove.diff_build_adj` | 2.38 [2.29 to 2.48] | `compiler/prove/kernel/sssp.blood:120`: `let prev = if sc.adj_stamp.get(au) == mark { sc.adj_head.get(au) } else { ... }` |
| 4 | `blood.prove.diff_bounds_spfa_with_adj` | 2.17 [2.09 to 2.24] | `compiler/prove/kernel/sssp.blood:174`: `if sc.bell_stamp.get(bu) < base \|\| cand < sc.bell_dist.get(bu) {` |
| 5 | `do_lookup_x` | 2.11 [1.93 to 2.19] | none (ld.so) |
| 6 | `std.hash.g4_mix` | 1.97 [1.83 to 2.10] | `std/hash.blood:87`: `c = c + d` (the BLAKE3 quarter round) |
| 7 | `_dl_lookup_symbol_x` | 1.67 [1.49 to 1.77] | none (ld.so) |
| 8 | `_int_malloc` | 1.58 [1.50 to 1.65] | libc; the nearest Blood frame is `std/rt/buf.blood:3252` in the pool's first run and empty in others (not stable across runs) |
| 9 | `blood_compiler.StampBuf.get` | 1.55 [1.46 to 1.65] | `compiler/bir/scratch.blood:66`: `@inline pub fn StampBuf.get(s: StampBuf, i: u64) -> u32 { s.data.get(i) }` |
| 10 | `std.hash.g8` | 1.42 [1.39 to 1.46] | `std/hash.blood:756`: `b = (bc1 >> std.simd.u32x8.splat(12u32)) \| (bc1 << ...)` (the 8-lane BLAKE3 round) |
| 11 | `bind.enter_record` | 1.14 [1.10 to 1.25] | `std/bind/pack.blood:85` |
| 12 | `blood.prove.verify_bir_own_cfg_stats` | 1.09 [1.07 to 1.12] | `compiler/prove/verify_bir_own.blood:11383` |
| 13 | `blood.prove.add_i64` | 0.70 [0.65 to 0.81] | `compiler/prove/kernel.blood:187` (overflow-checked add) |
| 14 | `std.compress.zstd.find_sequences_nodict_fast` | 0.67 [0.62 to 0.73] | `std/compress/zstd/encode/match_find.blood:486` |
| 15 | `bind.Pack_for_u64` | 0.63 [0.57 to 0.68] | `std/bind/pack.blood:236` |

Per executable (same 5 runs, `analyze-w3-pool --exe`; percent of that executable's own samples):
- `compiler/blood`: memcpy 4.37 (pack.blood:367), prover SPFA 3.49 (sssp.blood:120) and 3.19 (sssp.blood:174), g4_mix 2.88 (hash.blood:87), StampBuf.get 2.28 (scratch.blood:66), g8 2.08 (hash.blood:756).
- `clang-21` (58 processes per run): ld.so symbols dominate: `_dl_relocate_object_no_relro` 8.69, `do_lookup_x` 7.46, `_dl_lookup_symbol_x` 5.96 (22.1 % together); then `__memcmp_evex_movbe` 2.21, LLVM's `SelectCodeCommon` 1.63.
- `cohort.bin` (57 per run): `_dl_relocate_object_no_relro` 6.44; three unnamed addresses (`cohort.bin+0x1454ee` 4.39, `+0x175eab` 3.49, `+0xff4fa` 2.91; G40); `strcmp` 2.30.
- Dynamic linking (names starting `_dl_` or `do_lookup`) is 6.25 % of the whole tree's on-CPU samples.

### Facts: off-CPU, blocked and preempted (host, 5 runs, summed over threads; `analyze-w3-pool --kind off_cpu`, ms per run)

| Row (user location) | Mean ms | Blocked | Preempted |
|---|---|---|---|
| `std.hash.g8` (`hash.blood:768`) | 5,368 | 4,736 | 632 |
| `std.hash.g4_mix` (`hash.blood:89`) | 1,819 | 1,419 | 400 |
| `__memcpy_avx512_unaligned_erms` (`pack.blood:294`) | 1,519 | 1,437 | 82 |
| `bind.Pack_for_u64` (`pack.blood:236`) | 1,434 | 1,404 | 29 |
| `_int_malloc` (`buf.blood:78`) | 1,153 | 1,086 | 67 |
| `bind.enter_record` (`pack.blood:85`) | 1,013 | 1,000 | 13 |
| `syscall` (`std/rt/sync.blood:9746`) | 1,000 | 969 | 32 |
| `std.rt.pool_steal_from_matching_on` (`sync.blood:8753`) | 844 | 816 | 28 |

What blocks, as far as the data says: the strace oracle (one run, `strace -f -T`, times include strace's own overhead) has
51,301 futex calls for 44.9 s in total, of which 43,735 returned 0 (42.7 s, the pool's wake-ups), 4,224 other results (1.7 s), 29 ETIMEDOUT
(0.36 s); `wait4` 6,668 calls for 4.8 s (max 159 ms). Most blocked time is pool workers waiting for work (futex), and the process's
wait for its children (`bash` and the compiler's `wait4`). The I/O waits are small: `fsync` 18 calls, 0.11 s, and `fdatasync` 8 calls, 0.08 s.
The leaf rows are the weak spot: `std.hash.g8` is 5.4 s per run as a leaf, with stacks that run through a pool worker in
`blood.emit.obj_shard_glue_seal` and `blood.digest` (the same row as G37 in W3). A leaf that is pure compute cannot be blocked in its own
code, so the leaf is attributed from a stale or partial user stack, probably (not verified).

### Facts: syscalls and I/O (strace oracle, one run each; the perf tier has no syscall table, G34)

File traffic (`analyze-w2-strace`, bytes returned or written; the non -T run):

| Category (file) | Reads or writes | Bytes | Notes |
|---|---|---|---|
| frozen std-store | 1,110 reads | 134.1 MB | `std.names` 454 reads, 39.4 MB; `std.sources` 271, 23.6 MB; `std-archive/.../libblood_std-*.a` 356, 23.2 MB; `backing.pack` 1 read, 18.7 MB; `proofs/.../std.front` 1, 10.3 MB; `genesis.k2` 2, 6.4 MB; `std.proof` 3, 4.6 MB |
| compiler binary (frozen) | 2 reads | 149.1 MB | the compiler reads its own 149 MB binary each run; the reader is not identified |
| store backing (`db/k2/backing`) | 288 reads | 18.7 MB | |
| package cache (scratch) | 488 reads | 6.5 MB | |
| other tmp | 774 reads | 8.9 MB | |
| source copy | 470 reads | 1.8 MB | |
| nix store (libraries, tools) | 774 reads; 11,042 opens | 1.5 MB | 2,490 failed opens across the run |
| `/dev/null` | 7,026 writes | 17.5 MB | the oracle's own redirect; which process wrote it is not resolved (G56) |
| all writes | 22,265 writes | 94.9 MB | |

Blocking calls (`analyze-w4-syscall-time`, one `-T` run, strace overhead included):

| Call | Calls | Total s | Mean ms | Max ms |
|---|---|---|---|---|
| futex | 51,301 | 44.93 | 0.88 | 1,167 |
| wait4 | 6,668 | 4.79 | 0.72 | 159 |
| read | 15,186 | 0.44 | 0.03 | 61 |
| write | 22,265 | 0.37 | 0.02 | 0.5 |
| openat | 17,403 | 0.25 | 0.01 | 1.1 |
| fsync | 18 | 0.11 | 6.0 | 60 |
| fdatasync | 8 | 0.08 | 9.4 | 58 |

All 26 `fsync`/`fdatasync` calls are in the compiler process, on the store's init files: `db/k2.init.*/stage/{owner,objects,journal}`
(the per-project store under `--db`). Reading (mine): the store commits its init with these syncs; they cost about 0.2 s under strace.

The eBPF tier in the VM (one run, from the sketches): 185,473 syscalls, 27,765 with errors, 64.8 s of syscall time. `futex` 46,422
calls, 41.5 s total, p50 291 ns, p99 2.4 µs, p999 133 µs, max 5.0 s. `read` 13,605 calls, 5.5 s total, p50 391 ns, p90 1.27 ms, max 3.04 s:
the reads are slow, and the reads of the staged set go through the VM's 9p share (reading). Counts disagree between the table and the sketch (G44).

### Facts: page faults and RSS

- Host, 5 runs: minor faults 422k to 426k per run (headline); major 594 to 613. Bare GNU time (3 runs): minor 428k to 433k, max RSS 417 to 423 MiB.
- The per-process minor faults (per run, mean): clang-21 207,785 (49 % of the run's faults), blood 104,935, bash 34,412, coreutils 13,492, cohort.bin 5,060, ld.lld 5,833.
- VM (one run): minor 398,293 and major 10,564 (host: about 600 major per run).
- Per-function faults (`top --kind fault`) did not return in 150 s (G41).

### Facts: thread balance under BLOOD_JOBS (`analyze-w1-threads.py --brief`, one run each)

| Setting | Threads in table | On CPU | Busiest thread, share of samples | Threads for 90 % |
|---|---|---|---|---|
| default (16 CPUs), r1 | 333 | 292 | 17.5 % | 50 |
| `BLOOD_JOBS=4` | 332 | 288 | 22.5 % | 56 |
| `BLOOD_JOBS=1` | 333 | 284 | 55.6 % | 59 |

Wall against jobs: 1 gives 6.0 to 6.3 s, 4 gives 2.63 s, the default gives 2.36 to 2.47 s (r3 to r5). So for this package the
gain stops at about four jobs (reading). The default's user time (4.85 to 5.02 s) is higher than the serial run's (4.37 s): the extra is thread
overhead (reading, not measured).

### Facts: per-process split (5 host runs, `analyze-w3-procs`, mean per run)

| Executable | Processes | On-CPU ms | Blocked ms | Preempted ms | Minor faults |
|---|---|---|---|---|---|
| blood | 115 (mean; in r1, 111 forks with no exec and 4 exec'd) | 3,428 | 41,831 | 3,731 | 104,935 |
| clang-21 | 58 | 1,311 | 46 | 138 | 207,785 |
| bash | 241 | 220 | 2,247 | 113 | 34,412 |
| coreutils | 117 | 31 | 0 | 1 | 13,492 |
| ld.lld | 1 | 22 | 196 | 36 | 5,833 |
| cohort.bin | 57 | 14 | 0 | 0 | 5,060 |

The fork-only `blood` rows number 105 to 111 per run (111 in r1). Each has exec_seq 0 and no argv, has the run's compiler root as its
parent, lives at most 0.34 ms, and has no on-CPU time. Of the run's on-CPU time (5,026 ms in the table), blood has 68.2 %, clang 26.1 %,
bash 4.4 %, coreutils 0.6 %, ld.lld 0.4 %, cohort.bin 0.3 %.

### Facts: stages (`--self-profile-trace`, one run, r1; `analyze-w3-stages` and the trace's `dur`)

The origin is approximate: setup to target 11.6 ms, attach width 11.2 ms (the helper's own bound). Spans overlap in time (their sum is about
3.0 s for a 2.44 s target), so they nest and must not be added:

| Stage | Spans | Total ms (whole-ms windows) | Most frequent top on-CPU function (windows) |
|---|---|---|---|
| emit | 1 | 917 | `_dl_relocate_object_no_relro` (the only window) |
| dispatch | 62 | 820 | `__GI___open64_nocancel` (44 of 62), `_dl_lookup_symbol_x` (11) |
| clang | 1 | 655 | `_dl_relocate_object_no_relro` |
| stage | 1 | 143 | `std.hash.g8` |
| store_commit | 1 | 120 | `std.hash.g4_mix` |
| link | 1 | 114 | `do_lookup_x` (ld.lld's startup) |
| prepare | 2 | 59 | `std.hash.g4_mix` |
| discover | 3 | 52 | no samples in the windows |
| release_for_emit | 1 | 41 | `std.compress.zstd.huff_4stream` |
| checkout_publish | 1 | 37 | no samples |
| read | 1 | 31 | `std.hash.g8` |
| select | 1 | 27 | `__memcpy_avx512_unaligned_erms` |
| test_run | 1 | 17 | `_dl_relocate_object_no_relro` |
| render | 1 | 1 | none |

The stage table says the test itself is a small part of the wall: `test_run` is 17 ms of 2.44 s. The work is the emit and dispatch
pipeline. The `open64` at the top of `dispatch` is kernel time for `openat` sampled at the libc wrapper's address, because user-only
sampling cannot see kernel frames at paranoid 2 (reading; the strace oracle puts `openat` at 0.25 s in total).

### Facts: seal cost (the observer's own work after the target exits)

Measured from outside: the whole `bloodhound run` took 10.76 s in both timed runs (GNU time), against a target of 2.33 and 2.36 s. So the seal and
the spool write took about 8.4 s, with a peak RSS of about 700 MB (684 MiB; 699,984 and 699,492 kB), the largest process of the observer. The seal is not
recorded in `capture/meta.txt`, `summary.json` or `manifest.json` (G42). For W3 the same measure was 25 s on a 13.6 s run (1.5 GB), so the seal
does not scale with the target alone (reading). A re-seal of the captures failed: the test's `cohort.bin` is deleted when the test ends,
and the capture needs it for symbolization (G40).

### Oracles

**perf record** (2 runs, `-F 4999 --all-user --user-callchains` on the whole tree, `perf report --no-children --sort symbol`; the percentages are
of the run's samples, 31.5k per run). The ten rows are perf's ranks 2 to 10, and `verify_bir_own_cfg_stats` (rank 11); rank 1 is the unnamed `(anonymous` row. bloodhound's 5-run pool is the same tree and scope:

| Function | perf (2 runs) | bloodhound (5 runs) |
|---|---|---|
| memmove / memcpy | 2.81 | 3.20 |
| `blood.prove.diff_bounds_spfa_with_adj` | 2.69 | 2.17 |
| `blood.prove.diff_build_adj` | 2.59 | 2.38 |
| `do_lookup_x` | 2.56 | 2.11 |
| `_dl_lookup_symbol_x` | 2.20 | 1.67 |
| `std.hash.compress_8chunks_x8_blocks` | 1.83 | 0.16 |
| `blood_compiler.StampBuf.get` | 1.40 | 1.55 |
| `_int_malloc` | 1.32 | 1.58 |
| `_dl_relocate_object_no_relro` | 1.32 | 2.42 |
| `blood.prove.verify_bir_own_cfg_stats` | 1.17 | 1.09 |

The first perf row is `(anonymous` at 3.01 %, a C++ name cut at its first space by `analyze-w2-oracle-pool` (G51); not compared.
The perf 2-run ranges are up to 0.2 point wide (SPFA 2.58 to 2.79); bloodhound's 5-run ranges are up to 0.28 point wide (the ld.so
rows). Nine of the ten rows have non-overlapping ranges between the two tools; the StampBuf row (perf 1.31 to 1.48, bloodhound 1.46 to 1.65) overlaps.

**blood profile --sample --lines** (2 runs, HOT FUNCTIONS of its own base): `__spawni_child` 6.15 %, `__GI___clone3` 4.05 %, `std.hash.g4_mix`
3.80 (in both runs), `std.rt.pool_park_inner_on` 1.85 (one run), `__lll_lock_wait_private` and `pthread_cond_wait` 1.45 (one run each). Its
percentages are of its own HOT FUNCTIONS list and are not comparable to the rows above; its top rows are process and thread start frames.
Its HOT LINES list also gives file:line (for example `std.hash.g4_mix` at `hash.blood:92`, 0.7 %).

**strace** (file traffic and timing): above.

**Per-process on-CPU** (perf, `perf report --sort comm`, run 1): blood 66.6 %, clang 32.5 %, ld.lld 0.4 %, cohort.bin 0.2 %, bash 0.03 %.
bloodhound's table gives blood 68.2 %, clang 26.1 %, bash 4.4 %. Blood is within 1.6 points and clang within 6.4; the bash figure is not (see below).

**Not available here**: `perf trace` (refused: tracefs permission), `perf record -e sched:sched_switch` (perf printed its usage for the event;
not investigated), `perf record --call-graph fp` (refused at paranoid 2).

### What bloodhound showed that the oracles did not

1. **Off-CPU, split into blocked and preempted, per function and per process.** perf (cycles:u) has no off-CPU; `blood profile` samples on-CPU only.
   A perf route would be a scheduler tracepoint with user callchains, but `sched:sched_switch` could not be recorded here (not tried further).
2. **The process tree with exec facts**: ppid, `exec_seq`, the argv of each clang invocation (for example `clang @/tmp/nix-shell.*/.k2-cohort.*`),
   the 111 fork-only children, the 58 clang and 241 bash processes, each with its window. perf gives names (`comm`) and pids (`--sort pid`), but
   not argv or the exec order without a manual `/proc` scan.
3. **File:line of each frame, with inlined frames**. bloodhound gave `sssp.blood:120` and `hash.blood:756` directly. perf gives mangled
   `blood$…$hash` names with no lines, and needed hand matching (above). `blood profile --lines` also gives lines (parity, below).
4. **Blocking calls as a latency distribution from the eBPF tier, in the VM**: p50 291 ns and p999 133 µs for futex, p90 1.27 ms for read.
   perf cannot (no tracefs); strace gives the same calls with overhead.
5. **Stage alignment in one command** (`--from-ms/--to-ms`): which functions run inside each compiler stage. perf could do it by hand
   from `perf script` timestamps and the trace's windows.

### Where bloodhound was at parity or worse

- **On-CPU shares**: 8 of perf's 9 named top-10 functions are in bloodhound's top 12. The shares differ by 0.04 to 1.1 point (table above); nine of the ten rows have non-overlapping ranges. Two rows disagree badly:
  `compress_8chunks_x8_blocks` (perf 1.83, bloodhound 0.16) and `_dl_relocate_object_no_relro` (perf 1.32, bloodhound 2.42). Not explained. One
  candidate for the first is that ELF symbol ranges (perf) and DWARF inline ranges (bloodhound) assign the same code differently. Untested.
- **Per-process on-CPU**: blood (68.2 % against 66.6 %) and clang (26.1 % against 32.5 %) agree with perf's comm split. `bash` does not: 4.4 % (bloodhound) against 0.03 % (perf). A reading,
  untested: bloodhound's pid windows include the fork-to-exec interval of each bash child, which perf's comm (changed at exec) does not.
- **blood profile**: worse for this question. Its HOT FUNCTIONS base is its own and its top rows are thread and process starts.
- **Syscall bytes**: strace stays the reference: the eBPF tier dropped 17,799 events in the VM run (G45), and its counts disagree with its own sketches (G44).
- **Overhead**: the observer costs about 15 % of the wall on the host (+0.3 s) and about 8.4 s of seal after it (3.6 x the observed run). Neither
  oracle has a comparable cost to report; perf record's wall was not timed.

### Candidate optimization targets (changing nothing; the agent's readings, from the evidence above)

1. **Process startup for the clang and cohort executables (dynamic linking).** ld.so is 6.3 % of the whole tree's on-CPU, and 22 % of clang's own
   on-CPU (58 clang processes per run, 22 ms each on average, 207,785 minor faults per run: the largest fault source, 49 %). Location: the clang
   invocations of the emit (the `clang` stage, 655 ms, one span). Candidate: fewer, larger clang invocations per emit (batch the 57 cohorts), or a
   statically linked clang for the wrapper. Evidence: `procs` and the per-exe pool above; the trace's `clang` span.
2. **The prover's difference-bounds kernel.** `compiler/prove/kernel/sssp.blood:120` (diff_build_adj, 2.4 % of the tree, 3.5 % of the compiler),
   `sssp.blood:174` (diff_bounds_spfa_with_adj, 2.2 %, 3.2 %), `compiler/prove/kernel.blood:187` (add_i64, 0.7 %) and
   `verify_bir_own.blood:11383` (1.1 %). Together the four rows are 6.3 % of the tree. Within the compiler, the two SPFA rows are 6.7 %. Stable across 5 runs (min to max
   within 0.3 point). Candidate: check whether the same constraint graph is rebuilt for each package or test in one run (not checked).
3. **BLAKE3 in the emit and the store.** `std/hash.blood:87` (g4_mix, 2.0 %), `:756` (g8, 1.4 %) and `:857` (compress_8chunks, 0.16 % here, 1.8 % in
   perf: G54). The off-CPU stacks put these in `blood.emit.obj_shard_glue_seal` and `blood.digest`. Candidate: check what is hashed per run (the
   std-store reads are 134 MB, the compiler binary 149 MB) and whether a hash can be reused. Not checked.
4. **A copy in the std bind unpack.** `std/bind/pack.blood:367` (`Vec { items: unpack_buf(bytes, mut r)? }`): the top function of the compiler
   (memcpy, 4.4 % of compiler on-CPU). This is std, not the compiler; it is a candidate for the std owners. The same unpack family shows
   blocked time at `pack.blood:294` and `:236` (1.5 s and 1.4 s per run, both mostly blocked: unexplained).
5. **111 fork-only children per run**, each about 0.2 ms, from the compiler root (exec_seq 0). Candidate: check whether each fork is a
   needed job or a worker the pool could reuse. Evidence: the processes table.
6. **Store init fsyncs**: 26 calls, 0.18 s under strace, on `db/k2.init.*/stage/{owner,objects,journal}`. Candidate: batch them. An upper bound of about 0.1 s
   on a 2.4 s run, under strace, so small.
7. **Serial part of the pipeline**: `BLOOD_JOBS=1` is 2.6 x the default wall, and four jobs already reach the default's wall. `test_run` is 17 ms.
   Candidate: the time is in emit and dispatch, not in the tests: a benchmark of `test` on one package should count the compile, not the test.
8. **Reads of the compiler's own binary**: 2 reads, 149 MB, per run. Candidate: cache a binary identity by size and mtime rather than reading it.
   The reader is not identified (check with a stack at the read).

### Gaps found (W4 additions, continuing G1 to G39)

- **G40. The test binaries are not symbolized, and a capture cannot be re-sealed.** The live seal names the test executable's hot frames only as
  `cohort.bin+0x1454ee` (4.4 % of its own on-CPU), `+0x175eab` and `+0xff4fa`. Re-sealing a W4 capture fails: "the binary …/cohort.bin is gone, and the capture
  maps it for symbolization (seal --binaries DIR finds it by its build-id or content hash)". Impact: the test binaries' code has no names, and
  re-sealing (the way to compare runs later) fails on every W4 capture. Workaround: none (the binary is deleted when the test ends). Repro:
  `bloodhound seal <run>/capture` on `w4-host-r1-20261227T090106-a243`.
- **G41. `top --kind fault` does not return on a W4 run** (G28 restated for W4). `w4-host-r1` (424k minor faults, `--fault-stacks`): no output in 150 s.
  Workaround: the per-process minor faults from `top --kind processes`.
- **G42. The seal's cost is not recorded inside the run.** No seal phase in `capture/meta.txt`, `summary.json` or `manifest.json`. Only an external
  measure exists: the whole command 10.76 s against a 2.33 to 2.36 s target. Impact: the observer's own cost (3.6 x the observed run here) cannot be attributed
  to the seal's parts. Workaround: `analyze-w4-runs timed` (GNU time around the whole command).
- **G43. The eBPF run's processes table has no off-CPU.** In `w4-vm-r1`, all 590 rows have `off_blocked_ms` and `off_preempted_ms` 0, while the headline
  reports 59.8 s off-CPU. Repro: `top w4-vm-r1 --kind processes -n 100000`. Impact: no per-process off-CPU from the eBPF tier.
- **G44. The eBPF tier's counts disagree with its own sketches.** `top --kind syscall --by count`: futex 51,065 and read 13,610; `hist RUN futex --kind syscall`:
  46,422 and read 13,605. Which is right is not known. Impact: any count from this tier is uncertain by about 10 %.
- **G45. The eBPF run dropped events.** Headline drops 17,799 (the BPF side reports 6,653 drops and 178,820 spans), manifest `lost` 10,851, and the unwinder
  reports 0 samples (mode fp). Impact: the syscall table is a lower bound, and its 27,765 errors are not classified. Workaround: strace for bytes.
- **G46. Host drops (G39 restated).** 35 drops in r5 and 52 in the BLOOD_JOBS=4 run, with multiplexing at 0.50 in every run. Not new.
- **G47. Off-CPU leaf in compute (G37 restated).** `std.hash.g8` is 5.4 s per run as a leaf, with stacks through a pool worker in `blob.emit.obj_shard_glue_seal`. Not new.
- **G48. Fork-only children have no label (friction).** 111 processes per run with exe `blood`, no argv, exec_seq 0, about 0.2 ms each. The table
  cannot say what a fork did; only its parent and its window tell. Workaround: the parent and the window.
- **G49. The processes table reports threads: 0** (G30 restated for W4: every row).
- **G50. The stage helper drops the user location.** `analyze-w3-stages` keeps the name and value of each top row, not `user_location`, so the
  stage table cannot point at lines (`analyze-w4-stages` aggregates what there is). Workaround: `top --from-ms --to-ms` per window.
- **G51. Oracle helpers split names that contain spaces.** `analyze-w2-oracle-pool perf` cut `(anonymous namespace)::...` at its first space. The
  W2 `analyze-w2-syscall-time` also lumps every resumed call under `<...` (G32, restated; `analyze-w4-syscall-time` names them).
- **G52. The perf oracle's options (paranoid 2).** `--call-graph fp` is refused (kernel callchains); `--all-user --user-callchains` works; `perf trace`
  is refused (tracefs); a `sched:sched_switch` record could not be made. Oracle limits, not bloodhound's.
- **G53. The load was not recorded for this series** (process gap; W3 recorded it). Without it the two slow first host runs (4.1 and 4.4 s;
  54 and 63 s blocked) cannot be explained, and they sit in the spread above.
- **G54. Open disagreement with perf on two rows**: `compress_8chunks_x8_blocks` (0.16 here, 1.83 in perf) and `_dl_relocate_object_no_relro`
  (2.42 here, 1.32 in perf). Not explained (see above).
- **G55. Open disagreement on the bash row of the per-process split** (4.4 % here, 0.03 % in perf comm). Not explained.
- **G56. The 17.5 MB of writes to `/dev/null` are not attributed** to a process or to its fd (the strace oracle counts them only as the file row).

### Requests (shared files, not changed here)

- `analyze-w3-stages` and `analyze-w3-procs` (not mine): keep `user_location` in the stage rows (G50).
- `analyze-w2-oracle-pool` (not mine): split names on the perf line's column, not at the first space (G51). `analyze-w4-syscall-time` replaces the resumed-call
  counting of `analyze-w2-syscall-time` for W4; the W2 helper is left as it was.
- bloodhound (the observer, not changed here): a seal phase in `capture/meta.txt` or the summary (G42); keep the test's binaries until the seal, or a
  `--binaries` that finds them by build-id in the test's tree (G40).
- `scripts/test.d/bloodc.sh` (not mine): no check was added for the W4 helpers. They are shell and awk, and each was run on the W4 data (above).
