#!/usr/bin/env bash
# Proof for pkg/remote (bh_remote), through pkg/remote_tool: stacks of blocked threads read from outside, against programs whose chains
# are known. C with and without frame pointers, PIE and not, stripped and not; the vDSO and signal frames;
# threads that keep waking while read; exec; a library swapped in place; an exited process; Rust; Blood; and a
# large binary when BH_BIG names one. Run from the repo root in the devshell:
#   nix develop -c bash scripts/test.d/remote.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

WARN="$HOME/.local/state/btrfs-space-warning"
if [[ -e "$WARN" ]]; then
    echo "remote: $WARN exists, so the disk is about to fail writes; not compiling. Its text:" >&2
    cat "$WARN" >&2
    exit 1
fi

BLOOD_NO_VERDICT_CACHE=1 blood test pkg/unwind
BLOOD_NO_VERDICT_CACHE=1 blood test pkg/remote
blood build bh_remote_tool.main --release --symbols -o out/remote-check

SRC="$ROOT/fixtures/remote"
OUT="$ROOT/out/remote"
rm -rf "$OUT"
mkdir -p "$OUT/blood"
TALLY="$OUT/tally"
status=0
check() { # NAME [check.py options] -- COMMAND...
    local name=$1
    shift
    python3 -I "$SRC/check.py" --tool "$ROOT/out/remote-check" --tally "$TALLY" --name "$name" "$@" || status=1
}

echo "== C: recorded chains"
for cc in gcc clang; do
    for opt in -O0 -O2; do
        bin="$OUT/c-$cc$opt"
        "$cc" "$opt" -g -fno-omit-frame-pointer -pthread "$SRC/targets.c" -o "$bin" 2>/dev/null
        strip -o "$bin.stripped" "$bin"
        check "$cc $opt" --expect "$OUT/expect" --options "--ms 600" -- "$bin"
        check "$cc $opt stripped" --twin "$bin.stripped=$bin" --expect "$OUT/expect" --options "--ms 600 --reps 0" -- "$bin.stripped"
    done
done
gcc -O2 -fomit-frame-pointer -no-pie -pthread "$SRC/targets.c" -o "$OUT/c-nofp" 2>/dev/null
check "gcc -O2 no frame pointers, no PIE" --expect "$OUT/expect" --options "--ms 600" -- "$OUT/c-nofp"
gcc -O2 -fno-omit-frame-pointer -fno-asynchronous-unwind-tables -fno-unwind-tables -pthread "$SRC/targets.c" -o "$OUT/c-nocfi" 2>/dev/null
check "gcc -O2 no unwind tables" --expect "$OUT/expect" --options "--ms 600" -- "$OUT/c-nocfi"

echo "== code that changes between reads"
gcc -O2 -fPIE -pie "$SRC/change.c" -o "$OUT/change-pie" -ldl
gcc -O2 -no-pie "$SRC/change.c" -o "$OUT/change-nopie" -ldl
gcc -O2 -shared -fPIC -DNAME=lib_one "$SRC/lib.c" -o "$OUT/one.so"
gcc -O2 -shared -fPIC -DNAME=lib_two -DPAD "$SRC/lib.c" -o "$OUT/two.so"
for bin in "$OUT/change-pie" "$OUT/change-nopie"; do
    check "exec $(basename "$bin")" --outermost --in-round 0:before_exec --in-round 1:after_exec \
        --options "--ms 300 --rounds 2 --gap 700 --reps 0" -- "$bin" exec
    check "swap $(basename "$bin")" --outermost --in-round 0:lib_one --in-round 1:lib_two \
        --options "--ms 300 --rounds 2 --gap 700 --reps 0" -- "$bin" swap "$OUT/one.so" "$OUT/two.so"
done

echo "== threads that keep waking"
gcc -O2 -fno-omit-frame-pointer -pthread "$SRC/churn.c" -o "$OUT/churn"
check "churn" --outermost --options "--ms 200 --live 60000" -- "$OUT/churn"

echo "== Rust"
for fp in yes no; do
    (cd "$SRC/rs" && RUSTFLAGS="-C force-frame-pointers=$fp" forge build --release --target-dir "$OUT/rs-$fp" >/dev/null 2>&1)
    check "rust frame-pointers=$fp" --outermost --min-exact 7 --options "--ms 500" -- "$OUT/rs-$fp/release/remote-rs"
done

echo "== Blood"
cp "$SRC/blood/main.blood" "$OUT/blood/main.blood"
cp "$SRC/blood/package.blood.in" "$OUT/blood/package.blood"
(cd "$OUT/blood" && blood build remote_target.main --release --symbols -o ../bt-sym >/dev/null &&
    blood build remote_target.main --release -o ../bt-release >/dev/null && blood build remote_target.main --dev -o ../bt-dev >/dev/null)
strip -o "$OUT/bt-dev-stripped" "$OUT/bt-dev"
check "blood release with symbols" --outermost --min-exact 8 --options "--ms 500" -- "$OUT/bt-sym"
check "blood dev" --outermost --min-exact 8 --options "--ms 500" -- "$OUT/bt-dev"
check "blood dev stripped" --twin "$OUT/bt-dev-stripped=$OUT/bt-dev" --outermost --min-exact 8 --options "--ms 500" -- "$OUT/bt-dev-stripped"
check "blood release" --outermost --min-exact 7 --options "--ms 500" -- "$OUT/bt-release"

if [[ -n "${BH_BIG:-}" && -x "${BH_BIG:-}" ]]; then
    echo "== large binary ($(stat -c %s "$BH_BIG") bytes)"
    out/remote-check --ms 500 --rounds 8 --gap 20 --reps 20000 "$BH_BIG" lsp >"$OUT/big.txt"
    grep -E '^(T|TIME|STATS)' "$OUT/big.txt" | sed 's/^/  /'
else
    echo "== large binary: skipped (set BH_BIG to one that blocks when run with the argument lsp)"
fi

echo "== totals"
awk '$1 == "reads" { r += $2 } $1 == "wrong" { w += $2 } $1 == "state" { s[$3] += $2 }
     $1 == "why" { n = $2; $1 = $2 = ""; y[substr($0, 3)] += n }
     END { printf "  reads %d, wrong chains %d, exact %d, inexact %d, running %d, refused %d\n", r, w, s["exact"], s["inexact"], s["running"], s["refused"]
           for (k in y) printf "  not exact %7d %s\n", y[k], k }' "$TALLY"
if [[ $status -ne 0 ]]; then echo "remote: FAILED"; exit 1; fi
echo "remote: all checks passed"
