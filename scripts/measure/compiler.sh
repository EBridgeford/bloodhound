#!/usr/bin/env bash
# What recording costs on builds of this repository with the Blood compiler.
# usage: compiler.sh cold|edit [versions.py options] NAME=BLOODHOUND...
# cold: empty cache, --release --symbols. edit: warm cache, one function body changed each time, --dev.
# Environment: BLOOD (compiler, default: blood on PATH), WORK (a directory of its own for the copy, caches and outputs),
# BLOOD_JOBS (default 8, always fixed), BLOOD_STD_STORE for a compiler that needs one.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
kind=$1; shift
blood=$(command -v "${BLOOD:-blood}")
work=${WORK:?set WORK to a directory for the copy, caches and outputs}
export BLOOD_JOBS=${BLOOD_JOBS:-8} BLOOD_JOBSERVER=off BLOOD_CACHE_DIR=$work/cache-$kind
mkdir -p "$work"
[ -d "$work/input" ] || { mkdir "$work/input"; git -C "$(git -C "$here" rev-parse --show-toplevel)" archive "${INPUT:-HEAD}" | tar x -C "$work/input"; }
cd "$work/input"
"$blood" pkg fetch >/dev/null 2>&1 || true
file=pkg/tool/text.blood
if [ "$kind" = cold ]; then
  prep="rm -rf '$BLOOD_CACHE_DIR'; mkdir -p '$BLOOD_CACHE_DIR'"
  build=("$blood" build bloodhound.main --release --symbols -o "$work/out-cold")
elif [ "$kind" = edit ]; then
  grep -q 'if low < 10u64' $file || { echo "compiler.sh: the line to edit is not in $file" >&2; exit 1; }
  prep="n=\$(( \$(cat '$work/edits' 2>/dev/null || echo 1000) + 1 )); echo \$n > '$work/edits'
        sed -i -E \"s/if low < 10u64( \\|\\| n == [0-9]+u64)? \\{/if low < 10u64 || n == \${n}u64 {/\" $file"
  build=("$blood" build bloodhound.main --dev -o "$work/out-edit")
else
  sed -n 2,7p "$here/compiler.sh" >&2; exit 2
fi
options=(); ways=()
while [ $# -gt 0 ]; do case $1 in --*) options+=("$1" "$2"); shift 2;; *) ways+=("$1"); shift;; esac; done
exec python3 -I "$here/versions.py" "${options[@]}" --home "$work/homes-$kind" --prep "$prep" "${ways[@]}" -- "${build[@]}"
