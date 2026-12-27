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
elif mode == "coherence":
    # Every parent link names a live image of the parent pid: the pid is the child's ppid, the parent started first and
    # had not ended before the child started. A re-exec (exec_seq >= 2) keeps its pid's previous image's parent.
    tcount = {}
    for th in table(run, "threads"):
        tcount[th["pid"]] = tcount.get(th["pid"], 0) + 1
    roots = sorted({p["pid"] for p in procs if p["parent_proc_id"] == 0})
    if len(roots) != 1:
        fail("%d pids have no parent image (expected the traced root only): %r" % (len(roots), roots))
    for p in procs:
        if p["parent_proc_id"] == 0:
            continue
        par = by_id.get(p["parent_proc_id"])
        if par is None:
            fail("proc %d names parent %d, which the table does not have" % (p["proc_id"], p["parent_proc_id"]))
        if par["pid"] != p["ppid"]:
            fail("proc %d (pid %d) has ppid %d, but its parent image is pid %d" % (p["proc_id"], p["pid"], p["ppid"], par["pid"]))
        if par["start_ns"] > p["start_ns"] or (par["end_ns"] and p["start_ns"] > par["end_ns"]):
            fail("proc %d starts outside its parent proc %d's life" % (p["proc_id"], par["proc_id"]))
        if p["exec_seq"] >= 2:
            prev = [q for q in procs if q["pid"] == p["pid"] and q["exec_seq"] == p["exec_seq"] - 1]
            if len(prev) != 1 or prev[0]["parent_proc_id"] != p["parent_proc_id"]:
                fail("re-exec proc %d does not follow its pid's previous image under the same parent" % p["proc_id"])
    for p in procs:
        if p["pid"] not in tcount:
            fail("pid %d has no threads row" % p["pid"])
    # The explanation of the fork-then-exec images: each names its parent image's executable.
    forked = [p for p in procs if p["exec_seq"] == 1 and p["parent_proc_id"] != 0]
    census = {}
    for p in forked:
        k = base(by_id[p["parent_proc_id"]]["exe"]) + " -> " + base(p["exe"])
        census[k] = census.get(k, 0) + 1
    print("procs: ok: %d parent links name a live parent image; %d re-execs; %d fork-then-exec images by parent: %s" % (
        sum(1 for p in procs if p["parent_proc_id"]), sum(1 for p in procs if p["exec_seq"] >= 2), len(forked),
        ", ".join("%s x%d" % (k, v) for k, v in sorted(census.items(), key=lambda kv: -kv[1]))))

elif mode == "summary":
    # summary.json's processes block: the top images by on-CPU, the same rows top --kind processes gives, and the
    # images' threads are the threads table's rows of their pid.
    top = json.load(open(sys.argv[3]))
    summ = json.load(open(run + "/summary.json"))
    rows = summ["processes"]
    if not (1 <= len(rows) <= 3):
        fail("summary processes block has %d rows, expected 1 to 3" % len(rows))
    if summ["process_images"] != len(procs):
        fail("summary process_images is %d, the table has %d rows" % (summ["process_images"], len(procs)))
    by_top = {r["proc_id"]: r for r in top["rows"]}
    ranked = sorted(top["rows"], key=lambda r: -r["on_cpu_ns"])
    for i, r in enumerate(rows):
        t = by_top[r["proc_id"]]
        if r["rank"] != i + 1 or r["pid"] != t["pid"] or abs(r["on_cpu_ms"] - t["on_cpu_ms"]) > 0.001 or abs(r["pct_run_on_cpu"] - t["pct_run_on_cpu"]) > 0.001:
            fail("summary process row %d does not match top --kind processes: %r vs %r" % (i + 1, r, t))
        if r["threads"] != t["threads"]:
            fail("summary process row %d threads %d, top says %d" % (i + 1, r["threads"], t["threads"]))
        if [x["proc_id"] for x in rows] != [x["proc_id"] for x in ranked[:len(rows)]]:
            fail("summary processes are not the top images by on-CPU time")
    print("procs: ok: summary processes block: %d rows, the top images by on-CPU, %d images in the run, %d bytes" % (
        len(rows), summ["process_images"], len(open(run + "/summary.json", "rb").read())))
    if len(open(run + "/summary.json", "rb").read()) > 4500:
        fail("summary.json is over the 4500-byte budget")

elif mode == "filter":
    # --exe ld.lld: top --kind processes, report --exe and explain --exe name the same processes; explain's counts are
    # the filter's (pct_base "filter") and its run counts are the run's, which are the samples' counts.
    tl, rl, el, er = (json.load(open(f)) for f in sys.argv[3:7])
    lld = [p for p in procs if base(p["exe"]) == "ld.lld"]
    if not lld:
        fail("no ld.lld image for the filter check")
    if sorted(r["proc_id"] for r in tl["rows"]) != sorted(p["proc_id"] for p in lld):
        fail("top --exe ld.lld rows are not the ld.lld images")
    if rl["filter"]["processes"] != len(lld) or rl["filter"]["spec"] != "exe ld.lld":
        fail("report --exe ld.lld filter says %r" % rl["filter"])
    if abs(rl["filter"]["on_cpu_ms"] - tl["total_on_cpu_ms"]) > 0.001:
        fail("report --exe on-CPU %f ms, top --exe %f ms" % (rl["filter"]["on_cpu_ms"], tl["total_on_cpu_ms"]))
    if abs(rl["filter"]["pct_run_on_cpu"] - 100.0 * tl["total_on_cpu_ms"] / tl["run_on_cpu_ms"]) > 0.01:
        fail("report --exe share is not of the run's on-CPU time")
    if el["pct_base"] != "filter" or el["filter"] != "exe ld.lld" or er["pct_base"] != "run" or er["filter"] != "":
        fail("explain bases: filter %r, run %r" % (el["pct_base"], er["pct_base"]))
    if er["self_pct"] != er["self_pct_run"] or er["total_pct"] != er["total_pct_run"]:
        fail("explain without a filter: its pct and pct_run differ")
    on = [x for x in table(run, "samples") if x["event"] == "on_cpu"]
    lld_ids = {p["proc_id"] for p in lld}
    if el["run_total"] != len(on) or er["run_total"] != len(on):
        fail("explain run_total %d / %d, the on-CPU samples are %d" % (el["run_total"], er["run_total"], len(on)))
    if el["filter_total"] != sum(1 for x in on if x["proc_id"] in lld_ids):
        fail("explain filter_total %d is not the ld.lld on-CPU samples" % el["filter_total"])
    if el["total_count"] > el["filter_total"] or el["self_count"] > el["total_count"]:
        fail("explain filtered counts are not nested")
    print("procs: ok: --exe ld.lld: top, report and explain name %d processes, with their bases (run %d on-CPU samples, filter %d)" % (
        len(lld), el["run_total"], el["filter_total"]))

PY

# (a) a clang -> cc1 -> ld.lld tree.
printf '#include <stdio.h>\nint main(void) { puts("hi"); return 0; }\n' > "$T/hello.c"
CLANG_ARGS=(clang -fno-integrated-cc1 -fuse-ld=lld -O1 hello.c -o hello)
(cd "$T" && "$BH" run --quiet --label clang --out runs -- "${CLANG_ARGS[@]}") || fail "run of the clang tree exited non-zero"
RUN_A=$(rundir "$T/runs")
(cd "$T" && strace -f -qq -s 4096 -e trace=execve -o strace.log "${CLANG_ARGS[@]}") || fail "strace of the clang tree exited non-zero"
(cd "$T" && "$BH" top "$RUN_A" --kind processes -n 100000 > top.json) || fail "top --kind processes failed"
uv run --quiet "$T/check.py" clang "$RUN_A" "$T/strace.log" "$T/top.json" || fail "clang tree check"
uv run --quiet "$T/check.py" coherence "$RUN_A" || fail "clang tree: parent links"
uv run --quiet "$T/check.py" summary "$RUN_A" "$T/top.json" || fail "clang tree: summary processes block"

# (d) the filters: --exe ld.lld in top, report and explain name the same processes, each with its base.
(cd "$T" && "$BH" top "$RUN_A" --kind processes -n 100000 --exe ld.lld > top-lld.json) || fail "top --exe ld.lld failed"
(cd "$T" && "$BH" report "$RUN_A" --exe ld.lld > report-lld.json) || fail "report --exe ld.lld failed"
SID=$("$BH" top "$RUN_A" --kind on_cpu -n 1 | jq -r '.rows[0].stack_id')
(cd "$T" && "$BH" explain "$RUN_A" "$SID" > explain-run.json && "$BH" explain "$RUN_A" "$SID" --exe ld.lld > explain-lld.json) || fail "explain of stack $SID failed"
uv run --quiet "$T/check.py" filter "$RUN_A" "$T/top-lld.json" "$T/report-lld.json" "$T/explain-lld.json" "$T/explain-run.json" || fail "--exe ld.lld: top, report and explain"
"$BH" hot-path "$RUN_A" --exe ld.lld --min-pct 1 > "$T/hot-lld.json" || fail "hot-path --exe ld.lld failed"
jq -e --argjson r "$(jq .run_total "$T/explain-run.json")" '.pct_base == "filter" and .filter == "exe ld.lld" and .run_total == $r and .total_count <= .run_total' "$T/hot-lld.json" > /dev/null \
    || fail "hot-path --exe ld.lld: its base is not the filter, with the run's total"
echo "procs: ok: hot-path --exe ld.lld carries pct_base filter and the run's total"

# (b) a blood build of bfx under run: blood's process tree (its bash wrappers, clang-21 and ld.lld) under blood.
# Run from the repo root, as scripts/build-fixtures does. The build is not cached, so the tree is real.
rm -f "$T/bfx-build"
"$BH" run --quiet --label build --out "$T/runs-b" -- blood build bfx.main --release --symbols -o "$T/bfx-build" || fail "run of blood build bfx.main exited non-zero"
RUN_B=$(rundir "$T/runs-b")
uv run --quiet "$T/check.py" build "$RUN_B" || fail "blood build tree check"
uv run --quiet "$T/check.py" coherence "$RUN_B" || fail "blood build tree: parent links"

# (c) the eBPF tier's exec probe (sys_enter_execve copying filename and argv) is not in this stage: it runs as root in
# the KVM test VM (scripts/vm-run), and is not checked here.
echo "procs: (c) eBPF exec probe in the VM: not implemented yet, not checked"
echo "procs: all checks passed"
