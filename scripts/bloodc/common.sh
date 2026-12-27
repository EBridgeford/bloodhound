# Shared by scripts/bloodc/{inputs,w1,w2,w3,w4} (sourced, not run). ROOT is the worktree these scripts live in.
# The frozen inputs live in a per-user cache that every worktree reads, never under a worktree; a copy for the
# KVM VM is staged under the worktree's out/ (inputs --stage). See scripts/bloodc/README.md and docs/blood-compiler-analysis.md.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
BLOODC_HOME=${BLOODC_HOME:-$HOME/.cache/bloodhound/bloodc}
case "$BLOODC_HOME" in /*) ;; *) echo "BLOODC_HOME must be an absolute path: $BLOODC_HOME" >&2; exit 2 ;; esac
BLOODC_IN_ROOT=$BLOODC_HOME/inputs
# The pin: scripts/bloodc/inputs.pin holds the content-sha of the frozen set (one line). BLOODC_PIN overrides the path (gate).
BLOODC_PIN_FILE=${BLOODC_PIN:-$ROOT/scripts/bloodc/inputs.pin}
# The base the bloodhound snapshot is taken from (git archive). Fixed here, so the set does not depend on the worktree's HEAD.
BLOODC_BASE=1c209b79395dfaccbb7cf77a81a943d2071fb0d5
# The package cache the vendored set is copied from: the user's global Blood package cache (v1/pkgs), minus its FFI-symbol cache.
BLOODC_PKG_SRC=${BLOODC_PKG_SRC:-$HOME/.cache/blood/v1/pkgs}
BLOODC_WARN=$HOME/.local/state/btrfs-space-warning

# warn_check NAME: refuse to compile while the btrfs space warning exists (AGENTS.md).
warn_check() {
    if [[ -e $BLOODC_WARN ]]; then
        echo "$1: $BLOODC_WARN exists, so the disk is about to fail writes; not compiling. Its text:" >&2
        cat "$BLOODC_WARN" >&2
        exit 1
    fi
}

# sha_of FILE: the sha256 of a file.
sha_of() { sha256sum "$1" | cut -d' ' -f1; }

# pinned_content_sha: the content-sha the pin names, or nothing (the one-time creation).
pinned_content_sha() { if [[ -f $BLOODC_PIN_FILE ]]; then tr -d '[:space:]' < "$BLOODC_PIN_FILE"; fi; }

# frozen_dir: the frozen set the pin names ($BLOODC_IN_ROOT/<sha>), or nothing when the pin names none yet.
# BLOODC_INPUTS overrides it (a staged copy, e.g. out/bloodc/inputs under the VM's shared worktree).
frozen_dir() {
    if [[ -n ${BLOODC_INPUTS:-} ]]; then echo "$BLOODC_INPUTS"; return; fi
    local pin; pin=$(pinned_content_sha)
    if [[ -n $pin ]]; then echo "$BLOODC_IN_ROOT/$pin"; fi
}

# verify_inputs DIR SHA: DIR holds the frozen set of content SHA. Its MANIFEST hashes to SHA, every file it lists
# hashes as listed, and DIR holds no other file. Prints each difference; returns 1 when there is one.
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

# bc_parse ARGS...: sets BC_VERB (prep|run), BC_DIR (absolute), BC_BIN, BC_STORE, BC_DRY, BC_PRINT, BC_COLD (w3: 1 cold,
# 0 warm), BC_RELEASE (w4: 1 for the release profile). Exits 2 on bad usage.
bc_usage() {
    cat >&2 << 'EOF_U'
options (before or after the verb):
  --bin B        the compiler to run (default: the frozen one, <frozen>/compiler/blood)
  --store S      its std-store, set as BLOOD_STD_STORE (default: <frozen>/compiler/std-store; "-" leaves it unset,
                 so the binary finds the store beside it, as the installed release does)
  --inputs DIR   the frozen set to read (default: the pinned one, or $BLOODC_INPUTS); verified against the pin
  --dry          prep only: no compiler is run (the gate uses it)
  --print        run only: print the argv the run would exec, and exit
verbs: prep DIR (a fresh scratch copy of the source, every cache in its stated state), run DIR (exec the one observed command)
EOF_U
}
bc_parse() {
    BC_VERB=""; BC_DIR=""; BC_BIN=""; BC_STORE=""; BC_INPUTS=""; BC_DRY=0; BC_PRINT=0; BC_COLD=1; BC_RELEASE=0
    while [[ $# -gt 0 ]]; do
        case $1 in
            --bin) BC_BIN=${2:?--bin needs a path}; shift 2 ;;
            --store) BC_STORE=${2:?--store needs a path, or -}; shift 2 ;;
            --inputs) BC_INPUTS=${2:?--inputs needs a directory}; shift 2 ;;
            --dry) BC_DRY=1; shift ;;
            --print) BC_PRINT=1; shift ;;
            --cold) BC_COLD=1; shift ;;
            --warm) BC_COLD=0; shift ;;
            --release) BC_RELEASE=1; shift ;;
            prep | run) BC_VERB=$1; shift ;;
            -h | --help) bc_usage; exit 0 ;;
            -*) echo "unknown option: $1" >&2; bc_usage; exit 2 ;;
            *) [[ -z $BC_DIR ]] || { echo "one scratch DIR only" >&2; exit 2; }; BC_DIR=$1; shift ;;
        esac
    done
    if [[ -z $BC_VERB || -z $BC_DIR ]]; then echo "usage: $0 [options] prep|run DIR" >&2; bc_usage; exit 2; fi
    case $BC_DIR in /*) ;; *) echo "DIR must be an absolute path: $BC_DIR" >&2; exit 2 ;; esac
}

# bc_frozen: the frozen set in use (BC_INPUTS, else the pinned one), verified against the pin; sets BC_IN and the
# compiler and store defaults. Exits 1 when the set is absent or does not verify.
bc_frozen() {
    BC_IN=${BC_INPUTS:-$(frozen_dir)}
    if [[ -z $BC_IN ]]; then echo "no frozen inputs: the pin names none (run scripts/bloodc/inputs, or pass --inputs)" >&2; exit 1; fi
    local pin; pin=$(pinned_content_sha)
    [[ -n $pin ]] || { echo "no pin in $BLOODC_PIN_FILE" >&2; exit 1; }
    verify_inputs "$BC_IN" "$pin" || { echo "frozen inputs $BC_IN do not verify (scripts/bloodc/inputs --check)" >&2; exit 1; }
    BC_BIN_DEFAULT=$BC_IN/compiler/blood
    BC_STORE_DEFAULT=$BC_IN/compiler/std-store
    BC_BIN=${BC_BIN:-$BC_BIN_DEFAULT}
    BC_STORE=${BC_STORE:-$BC_STORE_DEFAULT}
    [[ -x $BC_BIN ]] || { echo "compiler is not executable: $BC_BIN" >&2; exit 1; }
    if [[ $BC_STORE != - && ! -d $BC_STORE ]]; then echo "std-store is not a directory: $BC_STORE" >&2; exit 1; fi
}

# bc_make_scratch DIR: a fresh scratch directory: src (a writable copy of the snapshot), pkgs (a writable copy of the
# vendored package cache), and empty cache, objs and db. An existing DIR is replaced only when it carries this marker.
bc_make_scratch() {
    local d=$1
    if [[ -e $d ]]; then
        [[ -f $d/.bloodc-scratch ]] || { echo "refusing to replace $d: it is not a bloodc scratch directory" >&2; exit 1; }
        chmod -R u+w "$d" 2> /dev/null || true
        rm -rf "$d"
    fi
    mkdir -p "$d"
    echo "scratch $d" > "$d/.bloodc-scratch"
    cp -r --reflink=auto "$BC_IN/bloodhound" "$d/src"
    cp -r --reflink=auto "$BC_IN/pkg-cache" "$d/pkgs"
    chmod -R u+w "$d/src" "$d/pkgs"
    mkdir -p "$d/cache" "$d/objs" "$d/db" "$d/out"
}

# bc_write_env DIR WL: the environment of one run, as shell assignments the run sources. Every cache of the compiler is
# under DIR. BLOOD_CC is the devshell's clang wrapper: the trial build found the link needs it (scripts/bloodc/README.md).
bc_write_env() {
    local d=$1 wl=$2 cc
    cc=$(command -v clang) || { echo "clang is not on PATH (run in the devshell)" >&2; exit 1; }
    {
        echo "# written by scripts/bloodc/$wl prep; sourced by its run"
        printf 'export BLOODC_WL=%q\n' "$wl"
        printf 'export BLOODC_BIN=%q\n' "$BC_BIN"
        printf 'export BLOODC_SRC=%q\n' "$d/src"
        printf 'export BLOODC_DB=%q\n' "$d/db"
        printf 'export BLOODC_OUT=%q\n' "$d/out"
        printf 'export BLOODC_RELEASE=%q\n' "$BC_RELEASE"
        printf 'export BLOODC_COLD=%q\n' "$BC_COLD"
        echo 'export BLOOD_OFFLINE=1'
        printf 'export BLOOD_CACHE_DIR=%q\n' "$d/cache"
        printf 'export BLOOD_OBJ_CACHE=%q\n' "$d/objs"
        printf 'export BLOOD_PKG_CACHE=%q\n' "$d/pkgs"
        echo 'export BLOOD_NO_VERDICT_CACHE=1'
        printf 'export BLOOD_CC=%q\n' "$cc"
        echo 'export BLOOD_CPU=x86-64-v3'
        if [[ $BC_STORE == - ]]; then
            echo 'unset BLOOD_STD_STORE'
        else
            printf 'export BLOOD_STD_STORE=%q\n' "$BC_STORE"
        fi
    } > "$d/env"
}

# bc_run_env DIR: sources the scratch's env for a run. Exits 1 when the scratch was not prepared.
bc_run_env() {
    [[ -f $1/env ]] || { echo "no prepared scratch at $1 (run prep first)" >&2; exit 1; }
    # shellcheck disable=SC1091
    source "$1/env"
}