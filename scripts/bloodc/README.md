# scripts/bloodc: the trial build of the Blood compiler

Piece `bloodc` of the round that points bloodhound at the Blood compiler. The compiler source is a clone of
https://github.com/anomalyco/blood at tag `v0.0.23` (revision `f3fc22cb0beab5bef698feaf274a7d472deb61af`), kept
outside the repository in `~/.cache/bloodhound/bloodc/`:

| Path | What |
|---|---|
| `src/` | the clone at v0.0.23. Only read; the build's store is outside it (`--db`). |
| `out/blood` | the self-built compiler (`blood.drive.main`, release, `--symbols`, unstripped) |
| `out/std-store/` | its own sealed std-store (`blood build --std-store`); run with `BLOOD_STD_STORE=out/std-store` |
| `out/db/` | the build's own store (`--db`) |
| `out/build.json` | the record: key, source revision, installed toolchain, exact command, environment, output hash, timings |
| `out/logs/` | the build log and the GNU `time -v` output |

## Commands

- `scripts/bloodc/build`: clones and checks out the tag, verifies the revision, and builds the compiler and its
  std-store. Idempotent: it skips when the record's key (revision, installed `blood --version`, command, environment)
  and the output hash still match. `--force` rebuilds, `--check` only verifies the recorded binary.
  It refuses to compile while `~/.local/state/btrfs-space-warning` exists, and prints its text.
- `scripts/test.d/bloodc.sh` (run by `just test-scripts`): `bash -n` on the scripts; when `out/blood` exists, checks
  its hash against `build.json` and that `--version` runs. Never builds; a missing binary is a skip line.

## Settings and why

- The installed `blood` (0.0.23) builds the compiler, not the release script's seed. The release script
  (`tools/build-linux-compiler-release.sh`) uses a pinned v0.0.22 seed (`.github/release/seed.json`); the trial
  uses 0.0.23 directly, with the release script's codegen settings: `--release --opt 3`, `--lto off`, `--pgo off`
  (their defaults), `BLOOD_CPU=x86-64-v3`, `BLOOD_JOBS=2`, `BLOOD_OBJ_CACHE=0`. Plus `--symbols`, no strip.
- The clone is never edited, and the build writes no `.blood` into it (the store is `--db out/db`).

## Inputs and outputs of other pieces

Bloodhound observes the binary built here, and the frozen workloads (W1 to W4) run the same `out/blood`. The
analysis is in `docs/blood-compiler-analysis.md`.
