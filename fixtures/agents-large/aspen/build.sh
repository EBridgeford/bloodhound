. "$REPO/fixtures/agents-large/common.sh"

rust_tree ruff
rust_build ruff a
patch -s -d "$SRC/tree" -p1 <"$CASE/alt.patch"
rust_build ruff b
python3 "$GEN/pytree.py" "$OUT/tree"
