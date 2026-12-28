# Shared by the case build scripts, which source it. large.py sets REPO (the checkout), SRC (an empty scratch
# directory, deleted afterwards), OUT (the case directory) and NAME. Run inside `nix develop`.
set -euo pipefail

CASE=$REPO/fixtures/agents-large/$NAME
GEN=$REPO/fixtures/agents-large/gen
C_FLAGS=(-O2 -g -fno-omit-frame-pointer -mno-omit-leaf-frame-pointer)
JOBS=6

# The store path of an attribute of the nixpkgs that flake.lock pins.
fetch() { nix build --inputs-from "$REPO" "nixpkgs#$1" --no-link --print-out-paths; }

# rust_tree PACKAGE: a writable copy of the sources in $SRC/tree, with the crates vendored for offline use.
rust_tree() {
    local deps
    deps=$(fetch "$1.cargoDeps")
    cp -r "$(fetch "$1.src")" "$SRC/tree"
    cp -r "$deps" "$SRC/vendor"
    chmod -R u+w "$SRC/tree" "$SRC/vendor"
    mkdir -p "$SRC/tree/.cargo"
    sed "s|@vendor@|$SRC/vendor|" "$deps/.cargo/config.toml" >>"$SRC/tree/.cargo/config.toml"
    rm -f "$SRC/tree/rust-toolchain.toml"
}

# rust_build BINARY BUILD: builds $SRC/tree and puts BINARY at build/BUILD/$NAME.
rust_build() {
    (cd "$SRC/tree" && RUSTFLAGS="-C force-frame-pointers=yes" CARGO_PROFILE_RELEASE_LTO=false \
        CARGO_PROFILE_RELEASE_DEBUG=line-tables-only CARGO_PROFILE_RELEASE_STRIP=false \
        forge build --release --offline -j$JOBS --bin "$1")
    mkdir -p "$OUT/build/$2"
    cp "$SRC/tree/target/release/$1" "$OUT/build/$2/$NAME"
}

# sqlite_amalgamation: sqlite3.c and shell.c in $SRC/amal.
sqlite_amalgamation() {
    mkdir "$SRC/unzipped" "$SRC/amal"
    nix shell --inputs-from "$REPO" nixpkgs#unzip -c unzip -q "$(fetch sqlite.src)" -d "$SRC/unzipped"
    (cd "$SRC/amal" && nix shell --inputs-from "$REPO" nixpkgs#tcl -c bash -c \
        '"$1"/*/configure >configure.log && make sqlite3.c shell.c >make.log' - "$SRC/unzipped")
}

# sqlite_build SQLITE3_C BUILD
sqlite_build() {
    mkdir -p "$OUT/build/$2"
    clang "${C_FLAGS[@]}" -I"$SRC/amal" -o "$OUT/build/$2/$NAME" "$SRC/amal/shell.c" "$1" -lpthread -ldl -lm
}

# sqlite_case SCRIPT_GENERATOR: builds A, applies alt.patch, builds B, writes input.sql.
sqlite_case() {
    sqlite_amalgamation
    sqlite_build "$SRC/amal/sqlite3.c" a
    mkdir "$SRC/alt"
    cp "$SRC/amal/sqlite3.c" "$SRC/alt/"
    patch -s -d "$SRC/alt" -p1 <"$CASE/alt.patch"
    sqlite_build "$SRC/alt/sqlite3.c" b
    python3 "$GEN/$1" "$OUT/input.sql"
}
