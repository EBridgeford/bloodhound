#!/usr/bin/env bash
# Runs the runnable blocks of the agent skill and the docs as written (the convention is in skill/bloodhound/SKILL.md,
# "Conventions"). Blocks are extracted from the fenced code blocks of the documents listed below:
#   ```sh          host, perf tier: runs in out/skill/work (out -> this repo's out/), bloodhound on PATH
#   ```sh vm       inside the KVM test VM as root (scripts/vm-run -- bash -e FILE); skipped without /dev/kvm
#   ```sh kvm      on the host, for blocks that call scripts/vm-run themselves; skipped without /dev/kvm
#   ```python      a recipe: uv run --quiet FILE RUN FUNCTION, RUN the host perf run of rfx hot
#   ```python vm  the same, on the eBPF run that this script makes in the VM
#   other tags (text, json, console, ...) are illustrative and not run.
# A line "# expect: TEXT" in a block must appear (fixed string) in its output. Every block must exit 0.
# Artefacts: out/skill/ (blocks, logs, the work directory). Exits non-zero on the first failure.
set -euo pipefail
cd "$(dirname "$0")/../.."
ROOT=$(pwd -P)
W="$ROOT/out/skill"
WARN="$HOME/.local/state/btrfs-space-warning"
if [ -e "$WARN" ]; then
    echo "skill: $WARN is set; not compiling. Its text:" >&2
    cat "$WARN" >&2
    exit 1
fi
fail() { echo "skill: FAIL: $*" >&2; exit 1; }

rm -rf "$W"
mkdir -p "$W/blocks" "$W/logs" "$W/work" out/bin
blood build bloodhound.main --release --symbols -o out/bin/bloodhound
scripts/build-fixtures >/dev/null
ln -s "$ROOT/out" "$W/work/out"
ln -s "$ROOT/scripts" "$W/work/scripts"
ln -s "$ROOT/flake.nix" "$ROOT/flake.lock" "$ROOT/nix" "$W/work/"
export PATH="$ROOT/out/bin:$PATH"
has_kvm() { [ -r /dev/kvm ] && [ -w /dev/kvm ]; }

DOCS="README.md docs/vm.md docs/tables.md skill/bloodhound/SKILL.md"
# Split each document's runnable blocks into out/skill/blocks/<doc>-NNN.<sh|py>.<host|vm|kvm>.
for doc in $DOCS; do
    base=$(echo "$doc" | tr '/' '_')
    awk -v dir="$W/blocks" -v base="$base" '
        BEGIN { inb = 0; out = ""; n = 0 }
        /^```/ {
            if (inb) { inb = 0; out = ""; next }
            tag = substr($0, 4); sub(/[ \t]+$/, "", tag)
            inb = 1
            if (tag == "sh" || tag == "sh vm" || tag == "sh kvm" || tag == "python" || tag == "python vm") {
                n++
                kind = (tag ~ /^python/) ? "py" : "sh"
                where = (tag ~ / vm$/) ? "vm" : ((tag ~ / kvm$/) ? "kvm" : "host")
                out = sprintf("%s/%s-%03d.%s.%s%s", dir, base, n, kind, where, (kind == "py") ? ".py" : "")
                printf "" > out
            }
            next
        }
        inb && out != "" { print > out }
    ' "$doc"
done

# The recipes' inputs: a host perf run of rfx hot, and (on a KVM host) an eBPF run made in the VM.
(cd "$W/work" && bloodhound run --quiet --label recipe-hot -- out/fixtures/rfx hot 300) > "$W/logs/recipe-hot.log" 2>&1 \
    || fail "recipe input (host run) failed: see $W/logs/recipe-hot.log"
HOT="$W/work/runs/$(cat "$W/work/runs/last")"
EBPF=""
if has_kvm; then
    (cd "$W/work" && "$ROOT/scripts/vm-run" --timeout 600 -- bloodhound run --quiet --label recipe-ebpf -- out/fixtures/rfx small-writes 200000) \
        > "$W/logs/recipe-ebpf.log" 2>&1 || fail "recipe input (eBPF run in the VM) failed: see $W/logs/recipe-ebpf.log"
    EBPF="$W/work/runs/$(cat "$W/work/runs/last")"
fi

ran=0; skipped=0
for f in $(ls "$W/blocks" | sort); do
    p="$W/blocks/$f"
    log="$W/logs/$f.log"
    case "$f" in
        *.sh.host) (cd "$W/work" && bash -e "$p") > "$log" 2>&1 || { tail -40 "$log" >&2; fail "$f (log: $log)"; } ;;
        *.sh.kvm)
            if ! has_kvm; then echo "skill: skip $f (no /dev/kvm)"; skipped=$((skipped + 1)); continue; fi
            (cd "$W/work" && bash -e "$p") > "$log" 2>&1 || { tail -40 "$log" >&2; fail "$f (log: $log)"; } ;;
        *.sh.vm)
            if ! has_kvm; then echo "skill: skip $f (no /dev/kvm)"; skipped=$((skipped + 1)); continue; fi
            (cd "$W/work" && "$ROOT/scripts/vm-run" --timeout 900 -- bash -e "$p") > "$log" 2>&1 \
                || { tail -40 "$log" >&2; fail "$f (log: $log)"; } ;;
        *.py.host.py)
            (cd "$W/work" && uv run --quiet "$p" "$HOT" rfx::hot_spin) > "$log" 2>&1 || { tail -40 "$log" >&2; fail "$f (log: $log)"; } ;;
        *.py.vm.py)
            if [ -z "$EBPF" ]; then echo "skill: skip $f (no eBPF run)"; skipped=$((skipped + 1)); continue; fi
            (cd "$W/work" && uv run --quiet "$p" "$EBPF" rfx::hot_spin) > "$log" 2>&1 || { tail -40 "$log" >&2; fail "$f (log: $log)"; } ;;
        *) fail "unknown block kind: $f" ;;
    esac
    # "# expect: TEXT" lines: each must appear in the block's output.
    while IFS= read -r want; do
        want=${want#*# expect: }
        grep -qF -- "$want" "$log" || { tail -20 "$log" >&2; fail "$f: expected '$want' in its output (log: $log)"; }
    done < <(grep '^# expect: ' "$p" || true)
    echo "skill: ok $f"
    ran=$((ran + 1))
done
# The fields named in the skill's facts tables (rows that start with a field in backticks) must be fields the code can give: a
# rename fails here, not in a reader's head.
names=0
for field in $(grep -o '^| `[a-z_][a-z_.]*` |' "$ROOT/skill/bloodhound/SKILL.md" | tr -d '|` '); do
    names=$((names + 1))
    grep -rqF -- "$field" "$ROOT/pkg/analyze" "$ROOT/pkg/cli" --include='*.blood' || fail "SKILL.md names the field '$field', which no code under pkg/analyze or pkg/cli has"
done
[ "$names" -ge 10 ] || fail "the skill's facts tables name $names fields; expected at least 10"
echo "skill: ok $names fields named in the skill's facts tables exist in the code"
[ "$ran" -gt 0 ] || fail "no blocks were found"
echo "skill: $ran blocks ran, $skipped skipped"