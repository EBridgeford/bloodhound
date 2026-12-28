# Agent-test cases on large programs

Five cases on real programs with many functions, threads or processes. `truth.json` in each case directory is only for
graders: never copy it next to a recording. `alt.patch`, `truth.json` and the build scripts name the planted change,
so whoever works on the profiler must not read them.

## Cases

| case | program | source | builds |
|---|---|---|---|
| aspen | ruff 0.17.4, many threads, on generated Python files | `nixpkgs#ruff.src`, `.cargoDeps` | A, B |
| birch | SQLite 3.54.1 shell on a generated script | `nixpkgs#sqlite.src` | A, B |
| cedar | SQLite 3.54.1 shell on another generated script | `nixpkgs#sqlite.src` | A, B |
| dogwood | `make -j16` of git 2.56.1 | `nixpkgs#git.src` | one |
| elm | ripgrep 15.2.0 on generated text files | `nixpkgs#ripgrep.src`, `.cargoDeps` | one |

Sizes (source lines; functions are text symbols of the program): aspen about 1.9 million lines of compiled Rust sources
and 30,000 functions; birch and cedar 311,000 lines, 2,000 functions; dogwood 443,000 lines in the git tree, 13,900 functions
in the git program, about 1,700 program executions per build; elm 431,000 lines, 5,600 functions.

The versions are those of the nixpkgs revision that `flake.lock` pins.

## Files

Each case has `case.json` (the kind of question, `compare` or `where`, its text and the arguments), `build.sh`,
`alt.patch` and `truth.json`. `common.sh` holds the shared build steps and `gen/` the input generators, which use fixed
seeds. `alt.patch` makes build B for `compare`, and the only build for `where`.

## Build, time, record

Run from the repository root, inside `nix develop`.

```sh
export AGENT_TEST_DIR=/tmp/agent-test PYTHONDONTWRITEBYTECODE=1
python3 scripts/agent-test/large.py build             # every case, or name some
python3 scripts/agent-test/large.py time --runs 10    # wall and CPU medians
python3 scripts/agent-test/large.py record --bloodhound /path/to/bloodhound
```

- Rust is built with `forge build --release`, 6 jobs, no LTO, line tables and frame pointers.
- C is built with `clang -O2 -g` and frame pointers. SQLite's amalgamation is generated first, with `tcl`.
- git is built by the recorded command itself, with `clang -O0 -g` and the settings in the generated `config.mak`.
  Each run starts from a fresh copy of the source tree. The tree stays in the case directory, because it is the input.
- The other sources are deleted after the build.
- The builds need about 3 GB while they run. The inputs take about 1 GB.

`large.py record` makes `cases/NAME/bloodhound` and `bloodhound.json`: for `compare`, three runs of A and B in turn
(r1, r3, r5 are A); for `where`, two runs of the one build.

For trials, set `TRIAL.cases` to these names (`trial.js` and `grade.js` read them from here). There is no perf arm:
`large.py` does not record with perf.
