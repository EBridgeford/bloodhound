. "$REPO/fixtures/agents-large/common.sh"

# One build only.
rust_tree ripgrep
patch -s -d "$SRC/tree" -p1 <"$CASE/alt.patch"
rust_build rg a
python3 "$GEN/notes.py" "$OUT/tree"
