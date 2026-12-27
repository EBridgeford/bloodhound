#!/usr/bin/env bash
# Scale (docs/blood-compiler-analysis.md, piece scale): seal on a large binary, checked end to end. Two parts:
#  1. Equivalence on bloodhound's own binary. Observe a small check (fixtures/blood/bfx), then observe
#     `bloodhound seal` of that capture with bloodhound itself as the target, so the symbolized binary is
#     out/bin/bloodhound. The observed run symbolizes through its warm workers (every unit parsed ahead of the
#     lookups); a reseal of its kept capture symbolizes lazily (units parsed on demand). Their tables must be
#     byte-identical: functions, frames, stacks, samples, threads, spans, counters and events.
#  2. When the self-built compiler exists ($BLOODC_HOME/out/blood, scripts/test.d/bloodc.sh), one small observed
#     check of bfx by the compiler, then its seal under a generous time and RSS bound. Otherwise a skip line.
# Outputs under out/scale/. Run from the repo root in the devshell (just test-scripts does this). It never builds
# the compiler.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT"

WARN="$HOME/.local/state/btrfs-space-warning"
if [ -e "$WARN" ]; then
    echo "scale: btrfs space warning is set, not compiling:" >&2
    cat "$WARN" >&2
    exit 1
fi

O=out/scale
rm -rf "$O"
mkdir -p "$O"
fails=0
ok() { echo "PASS scale: $*"; }
bad() { echo "FAIL scale: $*" >&2; fails=1; }
TABLES="functions frames stacks samples threads spans counters events"
BH=$ROOT/out/bin/bloodhound
# The first run directory under $1 (with its trailing slash), or nothing.
first_dir() { local d; for d in "$1"/*/; do [ -d "$d" ] && { echo "$d"; return; }; done; }

blood build bloodhound.main --release --symbols -o out/bin/bloodhound > "$O/build-bloodhound.log" 2>&1 || { cat "$O/build-bloodhound.log"; exit 1; }

# --- 1. eager (warm workers) against lazy (reseal) symbolization of bloodhound's own binary ----------------------
if "$BH" run --keep-raw --quiet --out "$O/check" -- blood --db "$O/db" check fixtures/blood/bfx > "$O/check.log" 2>&1; then
    C1=$(first_dir "$O/check")capture
    if "$BH" run --keep-raw --quiet --out "$O/own" -- "$BH" seal "$C1" --out "$O/own-seal" > "$O/own.log" 2>&1; then
        R=$(first_dir "$O/own")
        if [ -z "$R" ]; then
            bad "the observed seal wrote no run directory (see $O/own.log)"
        elif "$BH" seal "$R"capture --out "$O/reseal" > "$O/reseal.log" 2>&1; then
            RS=$(first_dir "$O/reseal")
            same=1
            for t in $TABLES; do
                if [ ! -f "$R"tables/$t.arrow ] || ! cmp -s "$R"tables/$t.arrow "$RS"tables/$t.arrow; then
                    same=0
                    bad "eager and lazy tables differ: $t"
                fi
            done
            [ "$same" = 1 ] && ok "bloodhound's own binary: eager (warm) and lazy (reseal) tables identical"
        else
            bad "reseal of the observed run failed (see $O/reseal.log)"
        fi
    else
        bad "observing bloodhound seal failed (see $O/own.log)"
    fi
else
    bad "observing the bfx check failed (see $O/check.log)"
fi

# --- 2. the self-built compiler: one small seal, under a generous bound ---------------------------------------
B=${BLOODC_HOME:-$HOME/.cache/bloodhound/bloodc}
if [ ! -f "$B/out/blood" ]; then
    echo "SKIP scale: $B/out/blood is absent (scripts/bloodc/build builds it); compiler seal not run"
else
    CC=$(command -v clang)
    if BLOOD_CC="$CC" BLOOD_STD_STORE="$B/out/std-store" "$BH" run --keep-raw --quiet --out "$O/compiler" -- "$B/out/blood" --db "$O/compiler-db" check fixtures/blood/bfx > "$O/compiler-check.log" 2>&1; then
        CC1=$(first_dir "$O/compiler")capture
        if command time -f '%e %M' -o "$O/compiler-seal.time" "$BH" seal "$CC1" --out "$O/compiler-seal" > "$O/compiler-seal.log" 2>&1; then
            read -r wall rss < "$O/compiler-seal.time"
            # Bounds for a one-second check: 60 s of wall time and 2 GiB of peak RSS (the analysis's bar is 10 s and 2 GiB for a one-minute workload).
            if awk -v w="${wall}" 'BEGIN { exit !(w + 0 <= 60) }'; then ok "compiler seal wall ${wall} s (bound 60 s)"; else bad "compiler seal wall ${wall} s over 60 s"; fi
            if [ "${rss}" -le 2097152 ]; then ok "compiler seal peak RSS $((rss / 1024)) MiB (bound 2048 MiB)"; else bad "compiler seal peak RSS $((rss / 1024)) MiB over 2048 MiB"; fi
        else
            bad "compiler seal failed (see $O/compiler-seal.log)"
        fi
    else
        bad "the compiler's observed check failed (see $O/compiler-check.log)"
    fi
fi

if [ "$fails" = 0 ]; then echo "scale: ok"; else echo "scale: FAILED" >&2; exit 1; fi
