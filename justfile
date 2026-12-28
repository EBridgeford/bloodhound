# bloodhound tasks. Run inside the devshell (nix develop -c just <task>).

default: test

# Typecheck every member.
check:
    blood check

# The full gate: Blood check + tests, then every scripts/test.d/*.sh (pieces add their own there).
test: check
    blood test
    just test-scripts

# Shell-level checks, one script per package in scripts/test.d.
test-scripts:
    #!/usr/bin/env bash
    set -euo pipefail
    shopt -s nullglob
    mkdir -p out
    : > out/gate.txt
    for t in scripts/test.d/*.sh; do echo "== $t"; bash "$t" 2>&1 | tee -a out/gate.txt; done
    echo "== passed, except for what follows"
    grep -iE "^known: .*(known miss|left out)|: skipped|: SKIP|comparison skipped|not checked" out/gate.txt || echo "nothing was left out"

# Run a command as root in the KVM test VM: just vm-run -- CMD ARGS (see docs/vm.md).
[positional-arguments]
vm-run *ARGS:
    scripts/vm-run "$@"

# Build the bloodhound program: out/bin/bloodhound (release, with symbols).
build:
    mkdir -p out/bin
    blood build bloodhound.main --release --symbols -o out/bin/bloodhound

# Run bloodhound, for example: just bloodhound run out/fixtures/rfx hot
[positional-arguments]
bloodhound *ARGS: build
    out/bin/bloodhound "$@"
