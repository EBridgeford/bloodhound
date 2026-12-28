#!/usr/bin/env bash
# The documents match the repository. Shell only, quick.
#  1. design.md's package map has a row "| dir |" for every directory of pkg/, and no row names a missing one;
#  2. README.md names every command of the usage text (when out/bin/bloodhound is built);
#  3. every relative link in the Markdown documents points at a file;
#  4. no document names a file or package that the old profiler took with it (profiler-replaced.md and the
#     frozen design documents aside).
set -uo pipefail
cd "$(dirname "$0")/../.."
T=out/docs
rm -rf "$T" && mkdir -p "$T"
fails=0
ok() { echo "PASS docs: $*"; }
bad() { echo "FAIL docs: $*" >&2; fails=1; }
DESIGN=docs/design.md

awk '/^## Packages/{on=1; next} /^## /{on=0} on' "$DESIGN" | grep -oE '^\| [a-z_0-9]+ \| ' | awk '{print $2}' | sort -u > "$T/mapped"
ls -d pkg/*/ | xargs -n1 basename | sort -u > "$T/dirs"
missing=$(comm -13 "$T/mapped" "$T/dirs" | tr '\n' ' ')
ghost=$(comm -23 "$T/mapped" "$T/dirs" | grep -vx Dir | tr '\n' ' ')
[[ -z $missing ]] && ok "every package of pkg/ is in the map" || bad "not in the map of $DESIGN: $missing"
[[ -z $ghost ]] && ok "every map row names a package" || bad "map rows naming no package: $ghost"

if [[ -x out/bin/bloodhound ]]; then
    out/bin/bloodhound --help > "$T/usage" 2>&1
    undoc=""
    for c in $(grep -oE 'bloodhound [a-z]+' "$T/usage" | awk '{print $2}' | sort -u); do
        grep -qE "bloodhound $c([^a-z]|$)" README.md || undoc="$undoc $c"
    done
    [[ -z $undoc ]] && ok "README names every command" || bad "README does not show:$undoc"
else
    echo "SKIP docs: out/bin/bloodhound is not built (check 2)"
fi

git ls-files '*.md' | grep -v '^fixtures/' > "$T/docs"
: > "$T/broken"
while read -r f; do
    for link in $(grep -oE '\]\([^)#: ]+(#[^)]*)?\)' "$f" | sed -E 's/^\]\(//; s/(#[^)]*)?\)$//'); do
        [[ -e "$(dirname "$f")/$link" ]] || echo "$f -> $link" >> "$T/broken"
    done
done < "$T/docs"
[[ ! -s $T/broken ]] && ok "links resolve" || bad "broken links: $(tr '\n' ';' < "$T/broken")"

stale='docs/(tables|export|overhead|self-observation|self-optimization|topdown|findings|blood-compiler-analysis)\.md|pkg/(analyze|binfacts|capture|cli|perf|symbolize)|bh_(analyze|binfacts|capture|cli|perf|symbolize)\b'
if git ls-files '*.md' '*.sh' '*.blood' justfile flake.nix | grep -vE '^docs/(profiler-|design\.md)|^scripts/test\.d/docs\.sh' \
    | xargs grep -nE "$stale" > "$T/stale"; then
    bad "names of removed files or packages: $(head -c 600 "$T/stale")"
else
    ok "nothing names a removed file or package"
fi

(( fails )) && { echo "docs: FAILED" >&2; exit 1; }
echo "docs: all checks passed"
