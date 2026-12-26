#!/usr/bin/env bash
# bh_sys checks that need no build: the package is pure Blood (no C sources), and the libc symbols its
# extern bindings name are the ones package.blood declares (no more, no fewer). Behaviour is covered by
# blood test (pkg/sys/sys_tests.blood). Exits non-zero on the first failure.
set -euo pipefail
cd "$(dirname "$0")/../.."

fail() { echo "sys: FAIL: $*" >&2; exit 1; }
ok() { echo "sys: ok: $*"; }

c_files=$(find pkg/sys -type f \( -name '*.c' -o -name '*.h' -o -name '*.S' \) | wc -l)
[ "$c_files" = 0 ] || fail "C sources in pkg/sys: $(find pkg/sys -type f \( -name '*.c' -o -name '*.h' -o -name '*.S' \))"
if grep -q 'c_sources' pkg/sys/package.blood; then fail "package.blood still names c_sources"; fi
ok "no C sources in pkg/sys"

bound=$(grep -ho '= "[A-Za-z_0-9]*"' pkg/sys/raw.blood | sed 's/^= "\(.*\)"$/\1/' | sort -u)
declared=$(grep -o 'symbols: \[[^]]*\]' pkg/sys/package.blood | grep -o '"[A-Za-z_0-9]*"' | tr -d '"' | sort -u)
missing=$(comm -23 <(echo "$bound") <(echo "$declared"))
extra=$(comm -13 <(echo "$bound") <(echo "$declared"))
[ -z "$missing" ] || fail "bound in raw.blood but not declared in package.blood: $missing"
[ -z "$extra" ] || fail "declared in package.blood but not bound in raw.blood: $extra"
ok "$(echo "$bound" | wc -l) libc symbols bound, and package.blood declares exactly those"
