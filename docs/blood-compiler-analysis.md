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
