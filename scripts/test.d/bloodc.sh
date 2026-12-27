#!/usr/bin/env bash
# Gate for the trial Blood compiler build (docs/blood-compiler-analysis.md). Quick: syntax of scripts/bloodc/*, and,
# when the self-built compiler exists under $BLOODC_HOME/out, that its hash matches build.json and --version runs.
# It never builds the compiler: a missing binary is a skip line, and the gate passes.
set -euo pipefail
cd "$(dirname "$0")/../.."
fails=0
ok() { echo "PASS bloodc: $*"; }
bad() { echo "FAIL bloodc: $*" >&2; fails=1; }

for f in scripts/bloodc/build; do
    if bash -n "$f"; then ok "syntax $f"; else bad "syntax $f"; fi
done

B=${BLOODC_HOME:-$HOME/.cache/bloodhound/bloodc}
if [ ! -f "$B/out/blood" ]; then
    echo "SKIP bloodc: $B/out/blood is absent (run scripts/bloodc/build to build it)"
elif [ ! -f "$B/out/build.json" ]; then
    bad "$B/out/blood exists but has no build.json"
else
    want=$(jq -r '.output.sha256' "$B/out/build.json")
    got=$(sha256sum "$B/out/blood" | cut -d' ' -f1)
    if [ "$want" = "$got" ]; then ok "hash of $B/out/blood matches build.json"; else bad "hash of $B/out/blood is $got, build.json says $want"; fi
    v=$("$B/out/blood" --version 2>&1 | head -n 1) || v=
    case $v in
        "blood 0.0.23 "*) ok "--version: $v" ;;
        *) bad "--version printed '$v'" ;;
    esac
fi

[ "$fails" = 0 ] || { echo "bloodc: FAILED" >&2; exit 1; }
echo "bloodc: ok"
