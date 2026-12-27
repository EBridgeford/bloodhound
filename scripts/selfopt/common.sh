# Shared by the self-optimization scripts (scripts/selfopt/*). Sourced, not run.
# ROOT is the worktree (or checkout) these scripts live in; every path below is relative to it.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
# The frozen inputs (scripts/selfopt/inputs). Default: this checkout's out/selfopt/input. Set SELFOPT_INPUT to an absolute
# directory to share one set of captures between worktrees (their references and hashes then agree).
SELFOPT_IN=${SELFOPT_INPUT:-$ROOT/out/selfopt/input}
case "$SELFOPT_IN" in /*) ;; *) echo "SELFOPT_INPUT must be an absolute path: $SELFOPT_IN" >&2; exit 2 ;; esac

# warn_check NAME: refuse to compile while the btrfs space warning exists (AGENTS.md).
warn_check() {
    local warn="$HOME/.local/state/btrfs-space-warning"
    if [[ -e "$warn" ]]; then
        echo "$1: $warn exists, so the disk is about to fail writes; not compiling. Its text:" >&2
        cat "$warn" >&2
        exit 1
    fi
}

# sha_of FILE, tree_sha DIR: sha256 of a file, and of a directory's files (relative paths and bytes, in byte order).
sha_of() { sha256sum "$1" | cut -d' ' -f1; }
tree_sha() { (cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1); }
# session_dir DIR: the one finished session under DIR (DIR/<session_id>/ with summary.json), or nothing. session.json is
# written before the first run (the pre-registration), so it alone does not mean the session finished.
session_dir() {
    local d
    d=$(ls -d "$1"/*/ 2> /dev/null | head -n 1 || true)
    if [[ -n $d && -f $d/summary.json ]]; then echo "${d%/}"; fi
}
