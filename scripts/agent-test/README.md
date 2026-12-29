# Agent tests

Section 8 "Agent tests" of `docs/profiler-spec.md`: do the recorded facts let a fresh agent name a planted cause? The
programs and their known answers are in `fixtures/agents`. Python and perf are used here only to test.

Everything produced goes to `$AGENT_TEST_DIR` (default `/tmp/agent-test`), never into the repository.

## Steps

Run from the repository root, in `nix develop`. `perf` is taken from `$PERF`, then `PATH`, then `nixpkgs#perf`.

```sh
export AGENT_TEST_DIR=/tmp/agent-test PYTHONDONTWRITEBYTECODE=1
python3 scripts/agent-test/build.py                 # every case, or name some
python3 scripts/agent-test/check.py --runs 5        # B against A: wall, CPU, system time, same output
python3 scripts/agent-test/check.py --detail NAME   # and perf stat and strace -f -c of one run each
python3 scripts/agent-test/record.py --bloodhound /path/to/bloodhound
python3 scripts/agent-test/test_harness.py          # the harness itself, against a stub
```

A "no change" case is only fair if both builds execute the same instructions (within 0.1%, `check.py --detail`) and take the
same time within the spread: check with `check.py --runs 15`.

Record on a quiet machine: `record.py` prints the load and says when it is high. It takes builds A and B in turn:
`bloodhound run` into a home of its own for each case, and for the comparison arm `perf stat -r 5` and
`perf record -F 1000 -e cycles:u -g --user-callchains -m 64`. `--arm` and `--runs` limit it.

Then, in opencode, with `execute` (Code Mode):

1. Set `globalThis.TRIAL = { repo: "<checkout>", dir: "<AGENT_TEST_DIR>", bloodhound: "<program>" }` and run the
   text of `trial.js`. Other options and their defaults are at its top: cases, arms, repetitions, model, skill
   (the bloodhound arm reads `skill/bloodhound/SKILL.md`).
2. Set `globalThis.GRADE = { repo: "<checkout>", dir: "<AGENT_TEST_DIR>" }` and run the text of `grade.js`.
   The grader model is an option and should differ from the trial's.
3. `python3 scripts/agent-test/summary.py` prints the results by arm and by case.

Both scripts skip what is already saved, so they can be run again after a stop. Delete `trials` or `grades` to start over.

## What an agent can reach

`sandbox.py CASE ARM 'COMMAND'` runs one line. A pipeline starts with `bloodhound show|around|diff|query` or with
`perf report|diff|script|annotate|evlist` (or `cat` of the two `perf stat` files), and continues only into `head`,
`tail`, `grep`, `sort`, `uniq`, `cut` and `wc`, which may not name files. No shell runs it. What would run a program is
refused: `bloodhound run`, `diff --runs`, and `perf script` with anything but options. Output is cut at 30,000
characters. The build deletes the sources it compiled, so `perf annotate` cannot print them; `--keep-src` keeps them
for debugging and must not be used for trials.

Blinding is by rule, not by proof: `grade.js` replaces the tools' names, file names and row IDs in an answer, but an
answer's wording can still hint at its arm.
