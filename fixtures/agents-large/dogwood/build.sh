. "$REPO/fixtures/agents-large/common.sh"

# One build only: the recorded program is make on this tree. Every recording starts from a fresh copy of it.
mkdir "$OUT/tree"
tar -xf "$(fetch git.src)" -C "$OUT/tree" --strip-components=1
patch -s -d "$OUT/tree" -p1 <"$CASE/alt.patch"
printf '%s\n' CC=clang NO_CURL=1 NO_OPENSSL=1 NO_EXPAT=1 NO_PERL=1 NO_TCLTK=1 NO_PYTHON=1 NO_GETTEXT=1 NO_RUST=1 \
    'CFLAGS=-O0 -g -fno-omit-frame-pointer' >"$OUT/tree/config.mak"
mkdir -p "$OUT/build/a"
