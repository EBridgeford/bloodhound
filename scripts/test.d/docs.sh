#!/usr/bin/env bash
# docs: the documentation matches the code (docs/tables.md, docs/design.md, README.md). Shell only, quick.
#  1. tables: every table the seal writes (the literal names passed to finish_table and finish_stream in pkg/capture) has a
#     "### name" section in the "## Tables" part of docs/tables.md, and every such section names a table the code writes;
#  2. columns, code to docs: every schema field of pkg/capture and pkg/model (field_*("x") and Field.new("x", ...)) is
#     written in backticks inside the "## Tables" part;
#  3. columns, docs to code: every column in a stored table's rows (the first cell; the "Derived by readers" section and the
#     query outputs are not stored tables) is a schema field literal in pkg/capture or pkg/model;
#  4. design.md's package map has a row "| dir |" for every package directory of pkg/, and no row names a missing one;
#  5. design.md does not use the word "verdict" (bloodhound reports facts; the removed command is named in README and tables.md);
#  6. README.md names every command of the usage text (out/bin/bloodhound --help, when that binary is built; a skip line otherwise).
# Artefacts go under out/docs/. Every check runs; the exit status is 1 when any failed.
set -uo pipefail
cd "$(dirname "$0")/../.."
T=out/docs
rm -rf "$T" && mkdir -p "$T"
fails=0
BT=$(printf '\x60')
ok() { echo "PASS docs: $*"; }
bad() { echo "FAIL docs: $*" >&2; fails=1; }

TABLES=docs/tables.md
DESIGN=docs/design.md
README=README.md

# The "## Tables" part of tables.md (its subsections), and the same without the reader section.
awk '/^## Tables$/{on=1; next} /^## /{on=0} on' "$TABLES" > "$T/tables-part.md"
awk '/^## Tables$/{on=1; next} /^## /{on=0} on && !/^### Derived by readers/ {print}' "$TABLES" > "$T/tables-stored.md"

# 1. Table names.
grep -rhoE 'finish_(table|stream)\([^,]+, *"[a-z_0-9]+"' pkg/capture --include=*.blood | grep -v _tests \
    | sed -E 's/.*"([a-z_0-9]+)"$/\1/' | sort -u > "$T/code-tables.txt"
grep -E '^### ' "$T/tables-stored.md" | sed -E 's/^### ([a-z_0-9]+).*/\1/' | sort -u > "$T/doc-tables.txt"
if [[ -s $T/code-tables.txt ]]; then ok "the code writes $(wc -l < "$T/code-tables.txt") tables"; else bad "no table names found in pkg/capture"; fi
missing=$(comm -23 "$T/code-tables.txt" "$T/doc-tables.txt" | tr '\n' ' ')
extra=$(comm -13 "$T/code-tables.txt" "$T/doc-tables.txt" | tr '\n' ' ')
if [[ -z $missing ]]; then ok "every table the code writes has a section"; else bad "tables without a section in $TABLES: $missing"; fi
if [[ -z $extra ]]; then ok "every section names a table the code writes"; else bad "sections for tables the code does not write: $extra"; fi

# 2. Schema fields, code to docs.
grep -rhoE '(field_[a-z0-9_]+\("[a-z0-9_]+"|Field\.new\("[a-z0-9_]+")' pkg/capture pkg/model --include=*.blood | grep -v _tests \
    | sed -E 's/.*"([a-z0-9_]+)"$/\1/' | sort -u > "$T/code-fields.txt"
: > "$T/undocumented-fields.txt"
while read -r f; do
    grep -qF "$BT$f$BT" "$T/tables-part.md" || echo "$f" >> "$T/undocumented-fields.txt"
done < "$T/code-fields.txt"
if [[ -s $T/undocumented-fields.txt ]]; then bad "schema fields not documented in $TABLES (## Tables): $(tr '\n' ' ' < "$T/undocumented-fields.txt")"; else ok "all $(wc -l < "$T/code-fields.txt") schema fields are documented"; fi

# 3. Columns, docs to code.
grep -oE "^\| $BT[a-z0-9_]+$BT" "$T/tables-stored.md" | sed -E "s/^\| $BT([a-z0-9_]+)$BT/\1/" | sort -u > "$T/doc-columns.txt"
: > "$T/doc-only-columns.txt"
while read -r c; do
    grep -rqF "\"$c\"" pkg/capture pkg/model --include=*.blood || echo "$c" >> "$T/doc-only-columns.txt"
done < "$T/doc-columns.txt"
if [[ -s $T/doc-only-columns.txt ]]; then bad "documented columns no schema defines: $(tr '\n' ' ' < "$T/doc-only-columns.txt")"; else ok "all $(wc -l < "$T/doc-columns.txt") documented columns are in the schemas"; fi

# 4. The package map.
: > "$T/unmapped-pkgs.txt"
for p in pkg/*/; do
    d=$(basename "$p")
    grep -qE "^\| $d \|" "$DESIGN" || echo "$d" >> "$T/unmapped-pkgs.txt"
done
awk '/^## Packages/{on=1; next} /^## /{on=0} on' "$DESIGN" | grep -oE '^\| [a-z_0-9]+ \| ' | awk '{print $2}' | sort -u > "$T/mapped-pkgs.txt"
: > "$T/ghost-pkgs.txt"
while read -r d; do [[ -d pkg/$d ]] || echo "$d" >> "$T/ghost-pkgs.txt"; done < "$T/mapped-pkgs.txt"
if [[ -s $T/unmapped-pkgs.txt ]]; then bad "packages of pkg/ missing from the map in $DESIGN: $(tr '\n' ' ' < "$T/unmapped-pkgs.txt")"; else ok "every package of pkg/ is in the map"; fi
if [[ -s $T/ghost-pkgs.txt ]]; then bad "map rows naming no package: $(tr '\n' ' ' < "$T/ghost-pkgs.txt")"; else ok "every map row names a package"; fi

# 5. No verdict wording in the design.
if grep -niE 'verdict' "$DESIGN" > "$T/verdict-lines.txt"; then bad "$DESIGN still uses verdict wording: $(head -c 300 "$T/verdict-lines.txt")"; else ok "design.md has no verdict wording"; fi

# 6. README names every command of the usage text.
if [[ -x out/bin/bloodhound ]]; then
    out/bin/bloodhound --help > "$T/usage.txt" 2>&1
    grep -oE '^  [a-z][a-z-]+' "$T/usage.txt" | sort -u > "$T/commands.txt"
    : > "$T/undoc-commands.txt"
    while read -r c; do grep -qE "(^|[^a-z-])$c([^a-z-]|$)" "$README" || echo "$c" >> "$T/undoc-commands.txt"; done < "$T/commands.txt"
    if [[ -s $T/undoc-commands.txt ]]; then bad "README does not name these commands: $(tr '\n' ' ' < "$T/undoc-commands.txt")"; else ok "README names all $(wc -l < "$T/commands.txt") commands of the usage text"; fi
else
    echo "SKIP docs: out/bin/bloodhound is not built (check 6)"
fi

if (( fails )); then echo "docs: FAILED" >&2; exit 1; fi
echo "docs: all checks passed"
