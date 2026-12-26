#!/usr/bin/env bash
# Oracle for bh_demangle (pkg/demangle). Demangles real symbols with the tool built from pkg/demangle_tool
# and compares every result with two references:
#   - rustc-demangle 0.1.28, in its "{:#}" form (no hash): the reference for Rust legacy and v0 names.
#     Its expected outputs are the ones our unit tests quote.
#   - llvm-cxxfilt (LLVM 21), with LLVM's ".llvm.N" suffix and the ::h hash taken off. It decodes v0 but
#     leaves rustc's $-escapes in legacy names undecoded, so for legacy it is reported and not gated.
# Corpora: a v0 probe and a legacy probe built here from pkg/demangle_fixture/rust/v0_probe.rs, the
# symbols of librustc_driver, and the std rlib of the pinned toolchain. Exits non-zero below 99.5%.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$root"
out=out/demangle
mkdir -p "$out"

warn="$HOME/.local/state/btrfs-space-warning"
if [ -e "$warn" ]; then
    echo "btrfs-space-warning is present, so not compiling. Its text:" >&2
    cat "$warn" >&2
    exit 1
fi

threshold=99.5

echo "== building the tool and the oracle driver"
blood build bh_demangle_tool.main --release -o "$out/tool"

sysroot=$(rustc --print sysroot)
driver=$(ls "$sysroot"/lib/librustc_driver-*.so | head -1)
stdrlib=$(ls "$sysroot"/lib/rustlib/x86_64-unknown-linux-gnu/lib/libstd-*.rlib | head -1)

# The rustc-demangle 0.1.28 source: the toolchain's rust-src copy, else the cargo registry's.
rd_src=$(ls -d /nix/store/*-rust-src-*/lib/rustlib/src/rust/library/vendor/rustc-demangle-0.1.28 2>/dev/null | head -1 || true)
if [ -z "$rd_src" ]; then
    rd_src=$(ls -d "$HOME"/.cargo/registry/src/*/rustc-demangle-0.1.28 2>/dev/null | head -1 || true)
fi
if [ -z "$rd_src" ]; then
    echo "rustc-demangle 0.1.28 source not found (rust-src or cargo registry)" >&2
    exit 1
fi
ref="$out/ref"
if [ -d "$ref" ]; then chmod -R u+w "$ref"; rm -rf "$ref"; fi
mkdir -p "$ref"
cp -r --no-preserve=mode "$rd_src" "$ref/rustc-demangle"
rustc --edition 2018 --crate-type rlib --crate-name rustc_demangle -O --cap-lints allow \
    -o "$ref/librustc_demangle.rlib" "$ref/rustc-demangle/src/lib.rs"
rustc --edition 2021 --extern rustc_demangle="$ref/librustc_demangle.rlib" -O \
    -o "$out/rd_oracle" pkg/demangle_fixture/rust/rd_oracle.rs

echo "== collecting symbols"
rustc --edition 2021 -C symbol-mangling-version=v0 -O -g \
    pkg/demangle_fixture/rust/v0_probe.rs -o "$out/v0probe"
RUSTC_BOOTSTRAP=1 rustc -Z unstable-options --edition 2021 -C symbol-mangling-version=legacy -O -g \
    pkg/demangle_fixture/rust/v0_probe.rs -o "$out/legprobe"
{ llvm-nm -j --defined-only "$out/legprobe"; llvm-nm -j --defined-only "$driver"; } \
    | grep -E '^_ZN.*17h[0-9a-f]{16}E(\.llvm\.[0-9A-Fa-f@]+)?$' | LC_ALL=C sort -u > "$out/legacy.txt"
{ llvm-nm -j --defined-only "$out/v0probe"; llvm-nm -j --defined-only "$driver"; \
    llvm-nm -j --defined-only "$stdrlib"; } \
    | grep -E '^_R' | LC_ALL=C sort -u > "$out/v0.txt"

# llvm-cxxfilt's suffix and hash, taken off so it can be compared with a bare name.
llvm_norm() {
    sed -E 's/ \((\.[^ ()]*)\)$/\1/; s/\.llvm\.[0-9A-Za-z@]+$//'
}

status=0
for set in legacy v0; do
    echo "== $set: $(wc -l < "$out/$set.txt") symbols"
    "$out/tool" < "$out/$set.txt" > "$out/$set.ours.tsv"
    cut -f3- "$out/$set.ours.tsv" > "$out/$set.ours"
    "$out/rd_oracle" < "$out/$set.txt" > "$out/$set.rd"
    if [ "$set" = legacy ]; then
        llvm-cxxfilt < "$out/$set.txt" | llvm_norm | sed -E 's/::h[0-9a-f]{16}$//' > "$out/$set.cxx"
    else
        llvm-cxxfilt < "$out/$set.txt" | llvm_norm > "$out/$set.cxx"
    fi
    paste -d '\t' "$out/$set.txt" "$out/$set.ours" "$out/$set.rd" "$out/$set.cxx" > "$out/$set.joined"

    awk -F'\t' -v set="$set" -v threshold="$threshold" '
        function show_cx(cat, sym, ours, ref) {
            ccats[cat]++
            if (ccats[cat] <= 2) cexamples = cexamples "\n    [" cat "] " sym "\n      ours: " ours "\n      llvm: " ref
        }
        function show(cat, sym, ours, ref,   key) {
            cats[cat]++
            if (cats[cat] <= 3) examples = examples "\n    [" cat "] " sym "\n      ours: " ours "\n      ref:  " ref
        }
        {
            n++
            sym = $1; ours = $2; rd = $3; cx = $4
            if (ours == rd) okrd++
            else if (rd == sym) show("reference-undecoded", sym, ours, rd)
            else if (ours == sym) show("ours-undecoded", sym, ours, rd)
            else show("text-differs", sym, ours, rd)
            if (ours == cx) okcx++
            else if (cx == sym) show_cx("llvm-undecoded", sym, ours, cx)
            else if (cx ~ /[$]/) show_cx("llvm-escapes-raw", sym, ours, cx)
            else show_cx("llvm-text-differs", sym, ours, cx)
        }
        END {
            rrd = 100 * okrd / n; rcx = 100 * okcx / n
            printf "  vs rustc-demangle: %d/%d agree (%.4f%%)\n", okrd, n, rrd
            printf "  vs llvm-cxxfilt:   %d/%d agree (%.4f%%)\n", okcx, n, rcx
            for (c in cats) printf "  vs rustc-demangle mismatch %-20s %d\n", c, cats[c]
            for (c in ccats) printf "  vs llvm-cxxfilt mismatch %-20s %d\n", c, ccats[c]
            if (cexamples != "") printf "  llvm examples:%s\n", cexamples
            if (examples != "") printf "  examples:%s\n", examples
            gate = (set == "v0") ? (rrd >= threshold && rcx >= threshold) : (rrd >= threshold)
            if (!gate) { printf "  FAIL: below %s%%\n", threshold; exit 1 }
            printf "  ok (gate: %s%%)\n", threshold
        }' "$out/$set.joined" || status=1
    if [ "$set" = legacy ]; then
        echo "  (legacy is gated on rustc-demangle; llvm-cxxfilt is reported only, see above)"
    fi
done

echo "== throughput: 100k symbols through the release tool"
# Repeat the corpus, then cut 100k lines (no pipe into head: a SIGPIPE would end the script under pipefail).
: > "$out/throughput_all.txt"
for _ in 1 2 3 4 5 6; do cat "$out/v0.txt" >> "$out/throughput_all.txt"; done
head -n 100000 "$out/throughput_all.txt" > "$out/throughput.txt"
start=$(date +%s%N)
"$out/tool" < "$out/throughput.txt" > /dev/null
end=$(date +%s%N)
echo "  100000 symbols: $(( (end - start) / 1000000 )) ms"

exit $status
