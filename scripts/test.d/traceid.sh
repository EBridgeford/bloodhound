#!/usr/bin/env bash
# bh_traceid on the running kernel: every ID found for the names of --calls, again from the cache, one open for each
# cached name, and two checks the package cannot make itself (fork and exit_group, which it only places).
# Skips with a message where an ordinary user may not open trace events.
set -euo pipefail
cd "$(dirname "$0")/../.."

fail() { echo "traceid: FAIL: $*" >&2; exit 1; }
ok() { echo "traceid: ok: $*"; }

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "traceid: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
blood build bh_traceid.main --release -o "$work/traceid" >"$work/build.log" 2>&1 || { cat "$work/build.log"; fail "build"; }
run() { "$work/traceid" "$work/home" --calls 2>&1; }

run >"$work/first"
if grep -q '^missing futex: The kernel does not allow' "$work/first"; then
    echo "traceid: skipped: perf trace events are not allowed here"
    exit 0
fi
if grep -q '^missing ' "$work/first"; then
    grep '^missing ' "$work/first"
    fail "not every call was found"
fi
calls() { awk 'NF == 4 && $1 !~ /_us$/' "$1"; }
calls "$work/first" >"$work/ids"
ok "$(wc -l <"$work/ids") calls found ($(grep -E '^(find|release)_us' "$work/first" | tr '\n' ' '))"

strace -f -e trace=perf_event_open -o "$work/trace" "$work/traceid" "$work/home" --calls >"$work/second" 2>&1
diff <(calls "$work/second") "$work/ids" || fail "the cache gave other IDs"
opens=$(grep -c 'perf_event_open(' "$work/trace")
# One each; the three placed calls cost their neighbours' instead.
[ "$opens" -le "$(wc -l <"$work/ids")" ] || fail "$opens opens for cached names"
ok "the cache gives the same IDs with $opens opens"

# A list of this kernel's IDs made by other means, if one from this boot is here ("name entry-id").
known=/tmp/opencode/bh-stage-a/work/tracepoints.txt
if [ -f "$known" ] && [ "$(stat -c %Y "$known")" -gt "$(awk '/^btime/ { print $2 }' /proc/stat)" ]; then
    awk 'NR == FNR { enter[$1] = $3; exit_[$1] = $4; next }
         $1 in enter { n++; if (enter[$1] != $2 || exit_[$1] != $2 - 1) { print "differs:", $1, enter[$1], $2; bad = 1 } }
         END { print n " compared"; exit bad || !n }' "$work/ids" "$known" >"$work/cmp" || { cat "$work/cmp"; fail "known IDs differ"; }
    ok "known IDs agree, $(tail -1 "$work/cmp")"
else
    echo "traceid: no list of known IDs from this boot; comparison skipped"
fi

if ! command -v python3 >/dev/null; then
    echo "traceid: no python3; fork and exit_group not checked"
    exit 0
fi
python3 -I - "$work/ids" <<'EOF' || fail "a placed ID does not count its call"
import ctypes, os, struct, sys
ids = {w[0]: (int(w[2]), int(w[3])) for w in (l.split() for l in open(sys.argv[1]))}
libc = ctypes.CDLL(None, use_errno=True)

def counter(config):
    # type, size, config, ...; flags: inherit (into the children), exclude_kernel, exclude_hv
    attr = struct.pack('<IIQQQQQ', 2, 64, config, 0, 0, 0, 2 | 32 | 64).ljust(64, b'\0')
    fd = libc.syscall(298, ctypes.create_string_buffer(attr, 64), 0, -1, -1, 8)
    assert fd >= 0, (config, ctypes.get_errno())
    return fd

# fork's entry, and both sides of exit_group's entry: it never returns, so its exit event counts nothing.
fds = {"fork": counter(ids["fork"][0]), "exit_group": counter(ids["exit_group"][0])}
for _ in range(5):
    pid = libc.syscall(57)
    if pid == 0:
        libc.syscall(231, 0)
    os.waitpid(pid, 0)
got = {name: struct.unpack('<Q', os.read(fd, 8))[0] for name, fd in fds.items()}
print("traceid: ok: five forks and five exits counted as", got)
sys.exit(0 if got == {"fork": 5, "exit_group": 5} else 1)
EOF
