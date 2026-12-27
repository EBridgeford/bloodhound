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
