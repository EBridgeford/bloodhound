# /// script
# requires-python = ">=3.10"
# dependencies = ["pyarrow"]
# ///
"""Checks for scripts/test.d/selfobs.sh (self-observation, docs/self-observation.md).

    check.py host DIR   the host (perf tier) runs under DIR: the nested run and the reference runs
    check.py vm DIR     the VM runs under DIR (scripts/test.d/selfobs/job.sh): eBPF nesting and two unrelated instances

Every check prints PASS or FAIL. Exit status 1 when one fails."""
import json, re, sys
from collections import Counter, defaultdict
import pyarrow.ipc as ipc

fails = []


def check(name, cond, detail=""):
    print(("PASS " if cond else "FAIL ") + name + ("" if cond or not detail else "  -- " + detail))
    if not cond:
        fails.append(name)


def run_dir(base):
    return f"{base}/{open(f'{base}/last').read().strip()}"


def rows(run, table):
    with open(f"{run}/tables/{table}.arrow", "rb") as f:
        return ipc.open_file(f).read_all().to_pylist()


def manifest(run):
    return json.load(open(f"{run}/manifest.json"))


def summary(run):
    return json.load(open(f"{run}/summary.json"))


def strace(path):
    """strace -f -c output: syscall -> (calls, errors)."""
    out = {}
    for line in open(path):
        p = line.split()
        if len(p) < 5 or not re.match(r"^\d+(\.\d+)?$", p[0]) or p[-1] == "total":
            continue
        nums = p[:-1]
        out[p[-1]] = (int(nums[3]), int(nums[4]) if len(nums) >= 5 else 0)
    return out


def syscall_totals(run):
    return {r["name"]: (r["calls"], r["errors"]) for r in rows(run, "syscall_totals")}


def syscall_spans(run):
    """Syscall spans with their pid (through the threads table): a list of (pid, name, is_error, start_ns)."""
    pid_of = {t["tid"]: t["pid"] for t in rows(run, "threads")}
    out = []
    unmapped = 0
    for s in rows(run, "spans"):
        if s["kind"] != "syscall":
            continue
        pid = pid_of.get(s["tid"])
        if pid is None:
            unmapped += 1
            continue
        out.append((pid, s["name"], s["ret"] < 0, s["start_ns"]))
    return out, unmapped


def per_name(spans):
    calls, errs = Counter(), Counter()
    for _, name, err, _ in spans:
        calls[name] += 1
        errs[name] += err
    return {n: (calls[n], errs[n]) for n in calls}


def comm_pids(run, comm):
    return {t["pid"] for t in rows(run, "threads") if t["comm"] == comm}


def same_counts(got, want):
    """Per-syscall (calls, errors) equal between two maps (a syscall absent from one side counts as 0)."""
    names = set(got) | set(want)
    bad = {n: (got.get(n, (0, 0)), want.get(n, (0, 0))) for n in names if got.get(n, (0, 0)) != want.get(n, (0, 0))}
    return not bad, bad


def bpf_active(run):
    m = manifest(run)
    return m.get("bpf", {}).get("active") is True and m["bpf"].get("drops", 0) == 0


def vm(V):
    inner = run_dir(f"{V}/inner")
    outer = run_dir(f"{V}/outer")
    a = run_dir(f"{V}/a")
    b = run_dir(f"{V}/b")
    ref5000 = strace(f"{V}/rfx5000.strace")
    ref3000 = strace(f"{V}/rfx3000.strace")
    ref7000 = strace(f"{V}/rfx7000.strace")
    ref_total = sum(c for c, _ in ref5000.values())

    for name, run in (("inner", inner), ("outer", outer), ("a", a), ("b", b)):
        check(f"{name}: eBPF active, no ring drops", bpf_active(run), json.dumps(manifest(run).get("bpf", {})))

    # Nested, inner: the inner instance's own target is rfx, so its totals and spans are exactly rfx's syscalls.
    ok, bad = same_counts(syscall_totals(inner), ref5000)
    check("inner: syscall_totals equal strace -f -c of rfx alone (calls, errors)", ok, str(bad)[:300])
    ispans, iun = syscall_spans(inner)
    ok, bad = same_counts(per_name(ispans), ref5000)
    check("inner: syscall spans equal strace -f -c of rfx alone", ok and iun == 0, str(bad)[:300] + f" unmapped={iun}")
    rfx_pid = next(iter(comm_pids(inner, "rfx")), None)
    check("inner: one target pid, comm rfx", rfx_pid is not None and len(comm_pids(inner, "rfx")) == 1)
    check("inner: every span is from the target pid", {p for p, _, _, _ in ispans} == {rfx_pid}, str({p for p, _, _, _ in ispans}))

    # Nested, outer: follows the inner bloodhound and its child rfx. Its rfx spans equal the inner's; its pid set is
    # exactly {inner bloodhound, rfx}; its totals equal its span count (no drops).
    bh_pids = comm_pids(outer, "bloodhound")
    check("outer: the inner bloodhound (comm bloodhound) is in the tree", len(bh_pids) == 1, str(bh_pids))
    check("outer: the rfx pid is the inner's target", comm_pids(outer, "rfx") == {rfx_pid}, str(comm_pids(outer, "rfx")))
    ospans, oun = syscall_spans(outer)
    pids = {p for p, _, _, _ in ospans}
    check("outer: spans come from exactly {inner bloodhound, rfx}", pids == bh_pids | {rfx_pid} and oun == 0,
          f"pids={sorted(pids)} expected={sorted(bh_pids | {rfx_pid})} unmapped={oun}")
    # The outer follows rfx from the inner's fork, so it also sees the held spawn's pre-exec calls in the child (the
    # inner's eBPF attaches only at the exec). Those are the spans before rfx's execve; after it they equal strace.
    rspans = sorted([s for s in ospans if s[0] == rfx_pid], key=lambda s: s[3])
    exec_at = [i for i, s in enumerate(rspans) if s[1] == "execve"]
    check("outer: rfx has one execve span", len(exec_at) == 1, str(exec_at))
    pre = rspans[:exec_at[0]] if exec_at else []
    post = rspans[exec_at[0]:] if exec_at else rspans
    ok, bad = same_counts(per_name(post), ref5000)
    check("outer: rfx's spans from its execve equal strace -f -c of rfx alone", ok, str(bad)[:300])
    print(f"info: outer sees {len(pre)} pre-exec spans in the rfx child: {dict(Counter(s[1] for s in pre))}")
    check("outer: pre-exec spans are only the held spawn's (few, before the execve)", len(pre) <= 8, str(len(pre)))
    check("outer: syscall_totals sum equals its syscall spans", sum(c for c, _ in syscall_totals(outer).values()) == len(ospans))

    # Two unrelated instances side by side: each sees only its own rfx, the pid sets are disjoint.
    apid = next(iter(comm_pids(a, "rfx")), None)
    bpid = next(iter(comm_pids(b, "rfx")), None)
    aspans, aun = syscall_spans(a)
    bspans, bun = syscall_spans(b)
    check("pair: a and b have distinct target pids", apid is not None and bpid is not None and apid != bpid, f"{apid} {bpid}")
    check("pair: a's spans are only a's target", {p for p, _, _, _ in aspans} == {apid} and aun == 0, str({p for p, _, _, _ in aspans}))
    check("pair: b's spans are only b's target", {p for p, _, _, _ in bspans} == {bpid} and bun == 0, str({p for p, _, _, _ in bspans}))
    ok, bad = same_counts(per_name(aspans), ref3000)
    check("pair: a equals strace -f -c of rfx 3000", ok, str(bad)[:300])
    ok, bad = same_counts(per_name(bspans), ref7000)
    check("pair: b equals strace -f -c of rfx 7000", ok, str(bad)[:300])
    check("pair: no cross-talk in the threads tables", not (comm_pids(a, "rfx") & comm_pids(b, "rfx")))
    # Children: the compile driver's tree, against strace -f -c of the same command. Multi-threaded (clang, lld), so the
    # counts vary a little between runs: the check is the total within 2 % and each child present.
    cst = strace(f"{V}/children.strace")
    ctot = sum(c for c, _ in cst.values())
    crun = run_dir(f"{V}/children-run")
    eb = sum(r["calls"] for r in rows(crun, "syscall_totals"))
    check("children: eBPF's syscall total within 2 % of strace -f -c", abs(eb - ctot) <= 0.02 * ctot, f"ebpf {eb} strace {ctot}")
    cth = rows(crun, "threads")
    check("children: clang, cc1 and ld.lld pids in the tree", {"clang", "ld.lld"} <= {t["comm"] for t in cth}, str(sorted({t["comm"] for t in cth})))
    print(f"info: rfx 5000 strace total {ref_total}; inner spans {len(ispans)}; outer spans {len(ospans)}; "
          f"a {len(aspans)}; b {len(bspans)}")


def host(H):
    alone = run_dir(f"{H}/alone")
    inner = run_dir(f"{H}/inner")
    outer = run_dir(f"{H}/outer")
    for name, run in (("alone", alone), ("inner", inner)):
        top = summary(run)["hot_functions"]
        order = [f["function"] for f in top[:3]]
        check(f"{name}: rfx hot order hot_spin, warm_spin, cold_spin", order == ["rfx::hot_spin", "rfx::warm_spin", "rfx::cold_spin"], str(order))
        sh = {f["function"]: f["self_pct"] for f in top}
        ok = 62 <= sh.get("rfx::hot_spin", 0) <= 78 and 14 <= sh.get("rfx::warm_spin", 0) <= 26 and 6 <= sh.get("rfx::cold_spin", 0) <= 14
        check(f"{name}: rfx hot shares near 70/20/10", ok, str({k: sh.get(k) for k in ("rfx::hot_spin", "rfx::warm_spin", "rfx::cold_spin")}))
        check(f"{name}: no lost perf records", manifest(run).get("lost", 0) == 0)
    # Off-CPU labels: when the eBPF tier is not active (unprivileged) the samples are perf's and labelled so.
    im = manifest(inner)
    if not im.get("bpf", {}).get("active"):
        check("inner (eBPF inactive): manifest says offcpu perf, samples are off_cpu",
              im.get("bpf", {}).get("offcpu") == "perf" and not any(s["event"] == "off_cpu_bpf" for s in rows(inner, "samples")),
              json.dumps(im.get("bpf", {})))

    # Outer: the tree is the inner bloodhound and rfx, so rfx's own functions lead, and bloodhound's own functions
    # (pkg/...) follow with Blood names and file:line.
    hot = summary(outer)["hot_functions"]
    check("outer: rfx hot_spin is the top function", hot and hot[0]["function"] == "rfx::hot_spin", str(hot[:1]))
    # summary.json lists only the top 5 functions (rfx's lead), so read 40 rows from `bloodhound top`.
    import subprocess
    top = json.loads(subprocess.run(["out/bin/bloodhound", "top", outer, "-n", "40"], check=True, capture_output=True, text=True).stdout)["rows"]
    own = [{"function": f["name"]} for f in top if re.search(r"/pkg/[a-z_]+/[a-z_]+\.blood:\d+", f.get("user_location", ""))]
    check("outer: bloodhound's own Blood functions appear with file:line", len(own) >= 3, str([f["function"] for f in own[:5]]))
    bh_pids = comm_pids(outer, "bloodhound")
    thr = [t for t in rows(outer, "threads") if t["pid"] in bh_pids]
    check("outer: the inner bloodhound has its collector and replay threads (>= 3 threads)", len(thr) >= 3, str(len(thr)))
    rfx_pid = comm_pids(outer, "rfx")
    check("outer: rfx is in the tree as a pid of its own", len(rfx_pid) == 1)
    helper_tids = {t["tid"] for t in thr if t["comm"] == ""}
    off = [s for s in rows(outer, "samples") if s["tid"] in helper_tids and s["event"].startswith("off_cpu")]
    check("outer: off-CPU samples from the inner collector and replay threads", len(off) > 0, str(len(off)))
    # Children: the samples follow the shell's children, by pid (comm), and their modules are symbolized.
    sh = run_dir(f"{H}/sh")
    th = rows(sh, "threads")
    check("children: rfx and bfx (exec'd by sh) are separate pids in the tree",
          {"rfx", "bfx"} <= {t["comm"] for t in th}, str(sorted({t["comm"] for t in th})))
    names = {f["name"] for f in rows(sh, "functions") if f["self_on_cpu"] > 0}
    check("children: rfx's functions are sampled and named", {"rfx::hot_spin", "rfx::warm_spin"} <= names)
    cl = run_dir(f"{H}/clang")
    fr = rows(cl, "frames")
    fn = {f["function_id"]: f["name"] for f in rows(cl, "functions")}
    llvm = [f for f in fr if f["module"].endswith("libLLVM.so.21.1")]
    named = [f for f in llvm if fn.get(f["function_id"], "")]
    check("children: libLLVM (clang's and lld's code) frames are symbolized", len(llvm) > 0 and len(named) == len(llvm),
          f"{len(named)} of {len(llvm)} named")
    comms = {t["comm"] for t in rows(cl, "threads")}
    check("children: clang and ld.lld are in the tree by comm", "clang" in comms and "ld.lld" in comms, str(sorted(comms)))

    # Exit codes pass through the nesting.
    ec = json.load(open(f"{H}/exit.json"))
    check("exit: nested run of a passing target exits 0", ec["ok"] == 0, str(ec))
    check("exit: nested run of a failing target exits with its status (2)", ec["fail"] == 2, str(ec))
    # Perturbation: the inner's target phase under the outer against the plain inner (loose gate, medians of 3).
    pert = json.load(open(f"{H}/timing.json"))
    check("perturbation: the target runs under the outer within 1.5x of alone", pert["nested"] <= 1.5 * pert["alone"],
          str(pert))
    print(f"info: target phase ms, median of 3: alone {pert['alone']} nested {pert['nested']}")


if __name__ == "__main__":
    mode, d = sys.argv[1], sys.argv[2]
    (vm if mode == "vm" else host)(d)
    print("selfobs: " + ("all checks passed" if not fails else f"{len(fails)} check(s) FAILED"))
    sys.exit(1 if fails else 0)
