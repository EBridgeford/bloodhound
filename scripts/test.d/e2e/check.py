# /// script
# requires-python = ">=3.10"
# dependencies = ["pyarrow"]
# ///
"""Checks the VM runs of scripts/test.d/e2e.sh: spans, in-kernel totals, off-CPU samples and uprobe counts, against
strace -f -c of the same commands and the scenarios' known counts. Reads the run directories that bloodhound wrote."""
import json, re, sys
import pyarrow.ipc as ipc

V = sys.argv[1]
fails = []


def check(name, cond, detail=""):
    print(("PASS " if cond else "FAIL ") + name + ("" if cond or not detail else "  -- " + detail))
    if not cond:
        fails.append(name)


def rows(run, name):
    with open(f"{run}/tables/{name}.arrow", "rb") as f:
        return ipc.open_file(f).read_all().to_pylist()


def run_dir(name):
    # The run directory the case's last run wrote: runs/last under its --out directory names it.
    base = f"{V}/{name}"
    last = open(f"{base}/last").read().strip()
    return f"{base}/{last}"


def load(name):
    run = run_dir(name)
    return run, json.load(open(f"{run}/manifest.json"))


def strace(name):
    out = {}
    for line in open(f"{V}/{name}.strace"):
        p = line.split()
        if len(p) < 5 or not re.match(r"^\d+(\.\d+)?$", p[0]):
            continue
        nums = p[:-1]
        out[p[-1]] = (int(nums[3]), int(nums[4]) if len(nums) >= 5 else 0)
    return out


def totals(run):
    return {r["name"]: (r["calls"], r["errors"], r["total_ns"]) for r in rows(run, "syscall_totals")}


def span_stats(run):
    out = {}
    for r in rows(run, "spans"):
        if r["kind"] != "syscall":
            continue
        c = out.setdefault(r["name"], [0, 0, 0, 0])
        c[0] += 1
        c[1] += r["ret"] < 0
        c[2] += r["dur_ns"]
        c[3] += r["stack_id"] != 0
    return out


def path_names(run, stacks, frames, funcs, node):
    names = []
    while node != 0 and node in stacks:
        parent, frame = stacks[node]
        names.append(funcs.get(frames.get(frame), "?"))
        node = parent
    return names


def trie(run):
    stacks = {r["stack_id"]: (r["parent_id"], r["frame_id"]) for r in rows(run, "stacks")}
    frames = {r["frame_id"]: r["function_id"] for r in rows(run, "frames")}
    funcs = {r["function_id"]: r["name"] for r in rows(run, "functions")}
    return stacks, frames, funcs


def compare_strace(label, name, run, names):
    st = strace(name)
    t = totals(run)
    for n in names:
        if n not in st:
            continue
        ours = t.get(n, (0, 0, 0))
        check(f"{label}: {n} calls and errors equal strace",
              (ours[0], ours[1]) == st[n],
              f"ours {ours[0]} ({ours[1]}), strace {st[n][0]} ({st[n][1]})")


def consistency(label, run, man):
    t = totals(run)
    s = span_stats(run)
    drops = man["bpf"]["drops"]
    total_calls = sum(v[0] for v in t.values())
    total_spans = sum(v[0] for v in s.values())
    check(f"{label}: spans + drops = totals", total_spans + drops == total_calls,
          f"spans {total_spans} + drops {drops} vs totals {total_calls}")
    check(f"{label}: no spool write errors", man["bpf"]["spool"]["write_errors"] == 0)
    if drops != 0:
        return
    for n, (calls, errs, tot_ns) in t.items():
        if n not in s:
            continue
        sc, se, sd, _ = s[n]
        check(f"{label}: {n} spans equal totals (count, errors)", (sc, se) == (calls, errs),
              f"spans {sc} ({se}), totals {calls} ({errs})")
        if tot_ns:
            check(f"{label}: {n} span durations within 1% of total_ns",
                  abs(sd - tot_ns) <= 0.01 * tot_ns, f"spans {sd} ns, total {tot_ns} ns")


# Scenarios under events mode.
for case, fx_names in [
    ("small_writes", ["write", "openat"]),
    ("enoent", ["openat"]),
    ("threads", ["write", "openat"]),
    ("fork", ["execve", "openat"]),
    ("bfx_small_writes", ["write", "openat"]),
]:
    run, man = load(case)
    compare_strace(case, case, run, fx_names)
    consistency(case, run, man)

run, man = load("small_writes")
check("small_writes: 5000 writes, 0 errors (known count)", totals(run).get("write", (0, 0, 0))[:2] == (5000, 0))

# Off-CPU from eBPF in sleepy.
run, man = load("sleepy")
stacks, frames, funcs = trie(run)
w = {}
for r in rows(run, "samples"):
    if r["event"] == "off_cpu_bpf":
        w[r["stack_id"]] = w.get(r["stack_id"], 0) + r["weight"]
total = sum(w.values())
check("sleepy: eBPF off-CPU total >= 150 ms", total >= 150_000_000, f"{total} ns")
events = {r["event"] for r in rows(run, "samples")}
check("sleepy: perf-tier off_cpu rows superseded (none left)", "off_cpu" not in events, str(events))
if w:
    top = max(w, key=w.get)
    names = path_names(run, stacks, frames, funcs, top)
    check("sleepy: top off-CPU stack passes through sleepy", any("sleepy" in n for n in names), " > ".join(names[:6]))

# Uprobe on hot_spin.
run, man = load("hot")
probes = {p["function"]: p for p in man.get("probes", [])}
check("hot: --probe hot_spin counts 50 calls", probes.get("hot_spin", {}).get("calls") == 50,
      str(probes))
fn_spans = [r for r in rows(run, "spans") if r["kind"] == "function"]
check("hot: one function span per probed call, named hot_spin",
      len(fn_spans) == 50 and all(r["name"] == "hot_spin" for r in fn_spans),
      f"{len(fn_spans)} spans, names {sorted({r['name'] for r in fn_spans})}")
tot = probes.get("hot_spin", {}).get("total_ns", 0)
sd = sum(r["dur_ns"] for r in fn_spans)
check("hot: function span durations sum to the probe's total_ns within 1%",
      tot > 0 and abs(sd - tot) <= 0.01 * tot, f"spans {sd} ns, probe {tot} ns")

# Aggregate-only: totals exact, no spans.
run, man = load("aggonly")
check("aggonly: no spans", span_stats(run) == {} and man["bpf"]["spans"] == 0)
check("aggonly: write totals exact (5000, 0)", totals(run).get("write", (0, 0, 0))[:2] == (5000, 0))

# Syscall stacks: each span carries a stack, and it reaches the writing function.
run, man = load("stacks")
s = span_stats(run)
sc = s.get("write", [0, 0, 0, 0])
check("stacks: write spans carry a stack", sc[0] > 0 and sc[3] >= 0.9 * sc[0], f"{sc}")
stacks, frames, funcs = trie(run)
spans_ = rows(run, "spans")
st_ids = {r["stack_id"] for r in spans_ if r["kind"] == "syscall" and r["name"] == "write" and r["stack_id"] != 0}
reach = any(any("small_writes" in n for n in path_names(run, stacks, frames, funcs, sid)) for sid in st_ids)
check("stacks: a write span's stack reaches small_writes", reach)

# Findings from the eBPF data (the analysis reads the aggregates the spans and totals fill).
def codes(name):
    findings = json.load(open(f"{run_dir(name)}/findings.json"))
    return {f["code"] for f in findings}


check("small_writes: syscall.excessive and syscall.small_io fire from eBPF data",
      {"syscall.excessive", "syscall.small_io"} <= codes("small_writes"), str(codes("small_writes")))
check("enoent: syscall.errors fires from eBPF data", "syscall.errors" in codes("enoent"), str(codes("enoent")))
check("fork: syscall.slow fires from eBPF data", "syscall.slow" in codes("fork"), str(codes("fork")))

# --unwind cfi: every sample is unwound by CFI on the frame-pointer build, or counted as no_regs (perf gave the sample
# no user registers, so its callchain stands; the manifest says how many). On the build without frame pointers the
# stacks reach main, and the frame-pointer walk on the same binary does not (printed, as the contrast).
def cfi_checks():
    run, man = load("cfi-hot")
    uw = man["unwind"]
    # A frame-pointer fallback is legitimate where no FDE covers the pc; about 1 run in 3 has a few such frames
    # (28 of 4093 once). Allow up to 1 % of frames; which pcs lack FDEs is an open question (docs/ebpf.md).
    fp_ok = uw["frames_fp"] * 100 <= uw["frames_cfi"] + uw["frames_fp"]
    check("cfi-hot: mode cfi, every sample unwound, frame-pointer fallback at most 1 % of frames",
          uw["mode"] == "cfi" and uw["samples"] > 0 and uw["unwound"] + uw["no_regs"] == uw["samples"] and fp_ok, str(uw))
    print(f"INFO cfi-hot: frames by cfi {uw['frames_cfi']}, by frame-pointer fallback {uw['frames_fp']}")
    run, man = load("cfi-nofp")
    uw = man["unwind"]
    check("cfi-nofp: CFI unwinds every sample with registers of the no-frame-pointer build", uw["unwound"] + uw["no_regs"] == uw["samples"] and uw["samples"] > 0 and uw["frames_cfi"] > 0, str(uw))
    stacks, frames, funcs = trie(run)
    deepest = []
    for r in rows(run, "samples"):
        if r["event"] == "on_cpu":
            names = path_names(run, stacks, frames, funcs, r["stack_id"])
            if len(names) > len(deepest):
                deepest = names
    check("cfi-nofp: the deepest stack reaches main", any(n == "main" or n.endswith("::main") for n in deepest),
          " > ".join(deepest[:8]))
    run, man = load("fp-nofp")
    stacks, frames, funcs = trie(run)
    reached = any(any(n == "main" or n.endswith("::main") for n in path_names(run, stacks, frames, funcs, r["stack_id"]))
                  for r in rows(run, "samples") if r["event"] == "on_cpu")
    print(f"INFO fp-nofp (frame-pointer walk, no frame pointers): a stack reaches main: {reached}")


cfi_checks()


# hist (drill-down, docs/tables.md "sketches"): the write syscalls of the small-writes run (eBPF spans), from the
# run's KLL sketch through the hist command, against the exact spans: count, total, min and max exact, the quantiles
# within 2 rank points, and a window over the whole run rebuilds the same count and total.
def hist_write_checks():
    import math
    import subprocess
    run, man = load("small_writes")

    def hist(*extra):
        p = subprocess.run(["out/bin/bloodhound-e2e", "hist", run, "write", "--kind", "syscall", *extra],
                           capture_output=True, text=True)
        return json.loads(p.stdout) if p.returncode == 0 else None

    spans = [r for r in rows(run, "spans") if r["kind"] == "syscall" and r["name"] == "write"]
    durs = sorted(r["dur_ns"] for r in spans)
    h = hist()
    check("hist write: the sketch answers for the write spans (eBPF tier)", man["bpf"]["active"] and h is not None and len(durs) > 0,
          str(h))
    if h is None or not durs:
        return
    check("hist write: count and total are exact", h["count"] == len(durs) and h["total_ns"] == sum(durs),
          f"{h['count']} vs {len(durs)}, {h['total_ns']} vs {sum(durs)}")
    check("hist write: min and max are exact", h["min_ns"] == durs[0] and h["max_ns"] == durs[-1],
          f"{h['min_ns']}/{h['max_ns']} vs {durs[0]}/{durs[-1]}")

    def exact(q):
        return durs[min(len(durs) - 1, max(0, math.ceil(q * len(durs)) - 1))]

    off = []
    for key, q in (("p50_ns", 0.5), ("p90_ns", 0.9), ("p99_ns", 0.99), ("p999_ns", 0.999)):
        lo, hi = exact(max(0.0, q - 0.02)), exact(min(1.0, q + 0.02))
        if not lo <= h[key] <= hi:
            off.append(f"{key} {h[key]} not in [{lo}, {hi}]")
    check("hist write: quantiles within 2 rank points of the exact spans", not off, "; ".join(off))
    inside = [r["dur_ns"] for r in spans if r["start_ns"] >= man["origin_ns"]]
    w = hist("--from-ms", "0", "--to-ms", "100000000")
    check("hist write: a window over the whole run rebuilds the same count and total",
          w is not None and w["count"] == len(inside) and w["total_ns"] == sum(inside),
          str(w and (w["count"], w["total_ns"])) + f" vs {len(inside)}, {sum(inside)}")


hist_write_checks()


# drops (docs/findings.md, data.dropped): a run that dropped eBPF records says so in its headline and in findings.json,
# keeps the exact syscall totals, and has fewer write spans than calls. The 200000-write scenario drops in the VM; when
# e2e.sh has not written that run, this case says SKIP (it does not pass silently).
def drops_checks():
    import os
    if not os.path.exists(f"{V}/small_writes_big/last"):
        print("SKIP drops: no small_writes_big run (e2e.sh must run 200000 small writes under bloodhound)")
        return
    run, man = load("small_writes_big")
    summ = json.load(open(f"{run}/summary.json"))
    finds = json.load(open(f"{run}/findings.json"))
    dropped = man["bpf"]["drops"]
    check("drops: the 200000-write run dropped eBPF records", dropped > 0, f"bpf.drops {dropped}")
    check("drops: the headline counts them", summ["headline"]["drops"] >= dropped, str(summ["headline"]["drops"]))
    fd = [f for f in finds if f["code"] == "data.dropped"]
    check("drops: data.dropped is a finding with the headline's total",
          len(fd) == 1 and fd[0]["value"] == summ["headline"]["drops"], str(fd))
    calls, errs, _ = totals(run).get("write", (0, 0, 0))
    check("drops: syscall totals stay exact (200000 writes, 0 errors)", calls == 200000 and errs == 0,
          f"{calls} calls, {errs} errors")
    spans = [r for r in rows(run, "spans") if r["kind"] == "syscall" and r["name"] == "write"]
    check("drops: the write spans are incomplete", len(spans) < calls, f"{len(spans)} spans for {calls} calls")


drops_checks()

# fingerprint (docs/tables.md, "Run metadata"): every run's manifest has the schema_version and the environment; in the VM,
# as root, the eBPF tier's four tracepoints have readable format hashes (tracefs is readable there, not on the host).
def fingerprint_checks():
    import glob, os
    names = [os.path.basename(os.path.dirname(p)) for p in sorted(glob.glob(f"{V}/*/last"))]
    ebpf = []
    for name in names:
        run, man = load(name)
        check(f"fingerprint: {name}: manifest schema_version", man.get("schema_version") == "bloodhound.manifest.v1",
              str(man.get("schema_version")))
        check(f"fingerprint: {name}: the environment and the target's build fingerprint are recorded",
              man["meta"]["env"]["env_hash"].startswith("xxh64:") and man["meta"]["binaries"][0]["build_fingerprint"].startswith("xxh64:"),
              str(man["meta"]["env"].get("env_hash")))
        if man["meta"]["ebpf"]:
            ebpf.append(name)
    check("fingerprint: some run had the eBPF tier active", len(ebpf) > 0, ", ".join(names))
    for name in ebpf:
        run, man = load(name)
        tps = man["meta"]["tracepoints"]
        check(f"fingerprint: {name}: the eBPF tracepoints have readable format hashes",
              len(tps) == 4 and all(t["hash"].startswith("xxh64:") for t in tps),
              "; ".join(f"{t['name']}={t['hash']}" for t in tps))


fingerprint_checks()

print(f"{len(fails)} failed")
sys.exit(1 if fails else 0)