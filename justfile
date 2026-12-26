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
    for t in scripts/test.d/*.sh; do echo "== $t"; bash "$t"; done

# Run a command as root in the KVM test VM: just vm-run -- CMD ARGS (see docs/vm.md).
[positional-arguments]
vm-run *ARGS:
    scripts/vm-run "$@"
