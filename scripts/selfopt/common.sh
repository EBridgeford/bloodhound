# Shared by the self-optimization scripts (scripts/selfopt/*). Sourced, not run.
# ROOT is the worktree these scripts live in. Frozen state is never under a worktree: the frozen inputs live in a
# per-user cache that every worktree reads (docs/self-optimization.md, "Shared state").
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
SELFOPT_CACHE=${SELFOPT_CACHE:-$HOME/.cache/bloodhound/selfopt}
case "$SELFOPT_CACHE" in /*) ;; *) echo "SELFOPT_CACHE must be an absolute path: $SELFOPT_CACHE" >&2; exit 2 ;; esac
# The pin: scripts/selfopt/inputs.pin holds the content-sha of the frozen set (one line). SELFOPT_PIN overrides the path (smoke test).
INPUTS_PIN=${SELFOPT_PIN:-$ROOT/scripts/selfopt/inputs.pin}

# warn_check NAME: refuse to compile while the btrfs space warning exists (AGENTS.md).
warn_check() {
    local warn="$HOME/.local/state/btrfs-space-warning"
    if [[ -e "$warn" ]]; then
        echo "$1: $warn exists, so the disk is about to fail writes; not compiling. Its text:" >&2
        cat "$warn" >&2
        exit 1
    fi
}

# sha_of FILE: the sha256 of a file.
sha_of() { sha256sum "$1" | cut -d' ' -f1; }

# pinned_content_sha: the content-sha the pin names, or nothing (the one-time creation).
pinned_content_sha() { if [[ -f $INPUTS_PIN ]]; then tr -d '[:space:]' < "$INPUTS_PIN"; fi; }

# SELFOPT_IN: the frozen inputs the pin names. Empty when the pin names none yet.
SELFOPT_IN=""
if [[ -n $(pinned_content_sha) ]]; then SELFOPT_IN=$SELFOPT_CACHE/inputs/$(pinned_content_sha); fi

# verify_inputs DIR SHA: DIR holds the frozen inputs of content
# SHA. Its MANIFEST hashes to SHA, every file it lists hashes as listed, and DIR holds no other file. Prints each difference;
# returns 1 when there is one.
verify_inputs() {
    local dir=$1 want=$2 got sum path bad=0
    if [[ ! -f $dir/MANIFEST ]]; then echo "inputs: $dir/MANIFEST is missing" >&2; return 1; fi
    got=$(sha_of "$dir/MANIFEST")
    if [[ $got != "$want" ]]; then echo "inputs: MANIFEST hashes to $got, the pin is $want" >&2; return 1; fi
    while read -r sum path; do
        if [[ "$(sha_of "$dir/$path" 2> /dev/null || echo missing)" != "$sum" ]]; then
            echo "inputs: $path differs from MANIFEST" >&2
            bad=1
        fi
    done < "$dir/MANIFEST"
    if ! diff <(cd "$dir" && find . -type f ! -name MANIFEST | sed 's#^\./##' | LC_ALL=C sort) \
        <(awk '{ print $2 }' "$dir/MANIFEST" | LC_ALL=C sort) > /dev/null; then
        echo "inputs: the files under $dir differ from MANIFEST (one added or removed)" >&2
        bad=1
    fi
    return $bad
}

# session_dir DIR: the one finished session under DIR (DIR/<session_id>/ with summary.json), or nothing. session.json is
# written before the first run, so it alone does not mean the session finished.
session_dir() {
    local d
    d=$(ls -d "$1"/*/ 2> /dev/null | head -n 1 || true)
    if [[ -n $d && -f $d/summary.json ]]; then echo "${d%/}"; fi
}
