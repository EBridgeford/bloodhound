#!/usr/bin/env bash
# bloodhound processes table, end to end (perf tier, unprivileged): (a) a clang -> cc1 -> ld.lld tree, checked against
# strace's execve argv arrays, with the parents and the on-CPU totals; (b) a blood build of bfx under run: the process
# tree blood spawns. The eBPF tier's exec probe (c) runs in the VM (scripts/vm-run) and is not checked here yet.
# Artefacts are under out/procs-test. Exits non-zero on the first failure.
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "procs: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

fail() { echo "procs: FAIL: $*" >&2; exit 1; }
ok() { echo "procs: ok: $*"; }

T="$PWD/out/procs-test"
rm -rf "$T"
mkdir -p "$T" out/bin
blood build bloodhound.main --release --symbols -o out/bin/bloodhound
BH=$PWD/out/bin/bloodhound

# The run directory of the last run under a root (<root>/last names it).
rundir() { echo "$1/$(cat "$1/last")"; }

# The checks: one mode per part. Reads the sealed tables with pyarrow (uv runs the inline-metadata script).
cat > "$T/check.py" <<'PY'
# /// script
# dependencies = ["pyarrow"]
# ///
import json, re, sys
import pyarrow.ipc as ipc

def table(run, name):
    return ipc.open_file(run + "/tables/" + name + ".arrow").read_all().to_pylist()

def base(p):
    return p.rsplit("/", 1)[-1]

def norm(args):
    # The driver's response file is a temp file with a new name each run: the same argument, so one name.
    return ["<tmp>" if "/tmp/nix-shell." in a else a for a in args]

def fail(msg):
    print("procs: FAIL: " + msg, file=sys.stderr)
    sys.exit(1)

mode, run = sys.argv[1], sys.argv[2]
procs = table(run, "processes")
by_id = {p["proc_id"]: p for p in procs}
argv_of = {p["proc_id"]: json.loads(p["argv"]) for p in procs if p["argv_source"] == "procfs"}

def ancestors(p):
    out = []
    while p["parent_proc_id"] in by_id:
        p = by_id[p["parent_proc_id"]]
        out.append(p)
    return out

if mode == "clang":
    strace_log, top_file = sys.argv[3], sys.argv[4]
    # strace oracle: every execve of the three programs the driver runs, as its full argv.
    oracle = []
    for line in open(strace_log):
        m = re.match(r'^\d+\s+execve\("([^"]+)", \[(.*?)\], 0x', line)
        if m:
            oracle.append((m.group(1), norm(json.loads("[" + m.group(2) + "]"))))
    # The wrapper script (clang-wrapper) is exec'd first, and its shebang runs bash: that argv is the root's, not a child's.
    wanted = [(p, a) for (p, a) in oracle if base(a[0]) in ("clang", "clang-21", "ld.lld") and "clang-wrapper" not in p]
    if len(wanted) < 3:
        fail("strace saw %d execves of clang/cc1/ld.lld, expected 3 or more" % len(wanted))
    ours = {tuple(norm(a)) for a in argv_of.values()}
    for path, a in wanted:
        if tuple(a) not in ours:
            fail("strace execve %s is not in the processes table (argv %r)" % (path, a))
    print("procs: ok: %d strace execves of clang/cc1/ld.lld match the processes table's argv" % len(wanted))
    # The tree: the driver (argv[0] basename clang, after an exec), its cc1 child and its ld.lld child.
    drivers = [p for p in procs if p["exec_seq"] >= 1 and p["proc_id"] in argv_of and base(argv_of[p["proc_id"]][0]) == "clang"]
    cc1 = [p for p in procs if p["proc_id"] in argv_of and "-cc1" in argv_of[p["proc_id"]] and p["exec_seq"] >= 1]
    lld = [p for p in procs if p["proc_id"] in argv_of and base(argv_of[p["proc_id"]][0]) == "ld.lld" and p["exec_seq"] >= 1]
    if len(drivers) != 1 or len(cc1) != 1 or len(lld) != 1:
        fail("expected one driver, cc1 and ld.lld image, got %d, %d, %d" % (len(drivers), len(cc1), len(lld)))
    d, c, l = drivers[0], cc1[0], lld[0]
    if base(c["exe"]) != "clang-21" or c["ppid"] != d["pid"] or c["parent_proc_id"] != d["proc_id"]:
        fail("cc1 image is %s with ppid %d, driver pid %d" % (c["exe"], c["ppid"], d["pid"]))
    if base(l["exe"]) != "ld.lld" or l["ppid"] != d["pid"] or l["parent_proc_id"] != d["proc_id"]:
        fail("ld.lld image is %s with ppid %d, driver pid %d" % (l["exe"], l["ppid"], d["pid"]))
    print("procs: ok: clang (pid %d) -> cc1 (pid %d, %s) and ld.lld (pid %d) with the right parents" % (d["pid"], c["pid"], base(c["exe"]), l["pid"]))
    # Per-process on-CPU: the processes' totals (top --kind processes) sum to the samples' on-CPU total of the run.
    top = json.load(open(top_file))
    total = sum(r["on_cpu_ns"] for r in top["rows"])
    samples = table(run, "samples")
    on_cpu = sum(s["weight"] for s in samples if s["event"] == "on_cpu")
    unattributed = sum(1 for s in samples if s["event"] == "on_cpu" and s["proc_id"] not in by_id)
    if unattributed:
        fail("%d on-CPU samples have no process image" % unattributed)
    if total != on_cpu:
        fail("per-process on-CPU sums to %d ns, the samples to %d ns" % (total, on_cpu))
    print("procs: ok: per-process on-CPU sums to the run total (%d ns over %d processes)" % (on_cpu, len(top["rows"])))

elif mode == "build":
    names = {}
    for p in procs:
        names.setdefault(base(p["exe"]), []).append(p)
    blood = [p for p in procs if base(p["exe"]) == "blood" and p["exec_seq"] >= 1]
    if not blood:
        fail("no blood image in the processes table")
    root_blood = blood[0]
    if "build" not in argv_of.get(root_blood["proc_id"], []):
        fail("blood's argv is %r, not a build" % argv_of.get(root_blood["proc_id"]))
    for name in ("clang-21", "ld.lld"):
        hits = names.get(name, [])
        if not hits:
            fail("no %s image in the build's tree" % name)
        for h in hits:
            roots = [a for a in ancestors(h) if base(a["exe"]) == "blood"]
            if not roots:
                fail("%s (pid %d) has no blood ancestor" % (name, h["pid"]))
    print("procs: ok: blood build spawned %d processes; clang-21 and ld.lld descend from blood (pid %d)" % (len(procs), root_blood["pid"]))
PY

# (a) a clang -> cc1 -> ld.lld tree.
printf '#include <stdio.h>\nint main(void) { puts("hi"); return 0; }\n' > "$T/hello.c"
CLANG_ARGS=(clang -fno-integrated-cc1 -fuse-ld=lld -O1 hello.c -o hello)
(cd "$T" && "$BH" run --quiet --label clang --out runs -- "${CLANG_ARGS[@]}") || fail "run of the clang tree exited non-zero"
RUN_A=$(rundir "$T/runs")
(cd "$T" && strace -f -qq -s 4096 -e trace=execve -o strace.log "${CLANG_ARGS[@]}") || fail "strace of the clang tree exited non-zero"
(cd "$T" && "$BH" top "$RUN_A" --kind processes -n 100000 > top.json) || fail "top --kind processes failed"
uv run --quiet "$T/check.py" clang "$RUN_A" "$T/strace.log" "$T/top.json" || fail "clang tree check"

# (b) a blood build of bfx under run: blood's process tree (its bash wrappers, clang-21 and ld.lld) under blood.
# Run from the repo root, as scripts/build-fixtures does. The build is not cached, so the tree is real.
rm -f "$T/bfx-build"
"$BH" run --quiet --label build --out "$T/runs-b" -- blood build bfx.main --release --symbols -o "$T/bfx-build" || fail "run of blood build bfx.main exited non-zero"
RUN_B=$(rundir "$T/runs-b")
uv run --quiet "$T/check.py" build "$RUN_B" || fail "blood build tree check"

# (c) the eBPF tier's exec probe (sys_enter_execve copying filename and argv) is not in this stage: it runs as root in
# the KVM test VM (scripts/vm-run), and is not checked here.
echo "procs: (c) eBPF exec probe in the VM: not implemented yet, not checked"
echo "procs: all checks passed"
