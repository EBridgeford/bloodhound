#!/usr/bin/env python3
# The perf oracle for bloodhound lines (scripts/test.d/lines.sh). perf samples the same bfx binary; llvm-symbolizer names
# the innermost source line of each sample (with inlining); the per-line shares of bfx.spin's leaves are compared with
# bloodhound's lines of the same function. Stdlib only (run with -I). Exits 1 when a line's share differs by more than
# TOL points, or when the top line differs.
import json, os, re, subprocess, sys

perf_data, bfx, bh_json = sys.argv[1], sys.argv[2], sys.argv[3]
sym_bin = os.environ["LLVM_SYMBOLIZER"]
readelf = os.environ["LLVM_READELF"]
# The line-74 share moved 78-88% between four runs of this binary on this host (two bloodhound, two perf), so the
# tolerance is wide; the top line and the dominance are the firm checks.
TOL = 12.0


def run(args):
    return subprocess.run(args, check=True, capture_output=True, text=True).stdout


bfx_abs = os.path.realpath(bfx)
start = pgoff = length = None
for line in run(["perf", "script", "-i", perf_data, "-F", "ip", "--show-mmap-events"]).splitlines():
    m = re.search(r"\[0x([0-9a-f]+)\(0x([0-9a-f]+)\) @ 0x([0-9a-f]+) .*\]: r-xp (.*)$", line)
    if m and m.group(4) == bfx_abs:
        start, length, pgoff = int(m.group(1), 16), int(m.group(2), 16), int(m.group(3), 16)
        break
if start is None:
    sys.exit("lines oracle: no mmap of the binary in the perf data")

# The executable segment's vaddr minus its file offset (the text of a PIE is not at vaddr == offset).
delta = None
for line in run([readelf, "-l", bfx]).splitlines():
    t = line.split()
    if t and t[0] == "LOAD" and "E" in t[6:-1]:
        delta = int(t[2], 16) - int(t[1], 16)
        break
if delta is None:
    sys.exit("lines oracle: no executable LOAD segment")

# The samples in the binary's own text (the loader, libc and the vDSO are not the program).
ips = [int(x, 16) for x in run(["perf", "script", "-i", perf_data, "-F", "ip"]).split()]
ips = [ip for ip in ips if start <= ip < start + length]


def vaddr(ip):
    return ip - start + pgoff + delta


uniq = sorted(set(vaddr(ip) for ip in ips))
inner = {}
for i in range(0, len(uniq), 200):
    chunk = uniq[i:i + 200]
    args = [sym_bin, "--obj=" + bfx, "--relative-address", "--inlining", "--output-style=JSON"] + [hex(v) for v in chunk]
    for rec in json.loads(run(args)):
        syms = rec["Symbol"]
        inner[int(rec["Address"], 16)] = syms[0] if syms else {}

pat = re.compile(r"bfx\.spin([$_]|$)")
counts = {}
leaves = 0
for ip in ips:
    s = inner.get(vaddr(ip))
    if s and pat.search(s.get("FunctionName", "")):
        leaves += 1
        key = (os.path.basename(s.get("FileName", "")), s.get("Line", 0))
        counts[key] = counts.get(key, 0) + 1

bh = json.load(open(bh_json))
bh_rows = {(os.path.basename(l["file"]), l["line"]): l for l in bh["lines"]}
problems = []
report = []
for key in sorted(set(counts) | set(bh_rows), key=lambda k: -counts.get(k, 0)):
    oracle_pct = 100.0 * counts.get(key, 0) / leaves if leaves else 0.0
    bh_pct = bh_rows[key]["self_pct"] if key in bh_rows else 0.0
    report.append({"file": key[0], "line": key[1], "perf_pct": round(oracle_pct, 2), "bloodhound_pct": round(bh_pct, 2)})
    if abs(oracle_pct - bh_pct) > TOL:
        problems.append("line %s:%d: perf %.2f%% vs bloodhound %.2f%% (tolerance %.1f points)" % (key[0], key[1], oracle_pct, bh_pct, TOL))
if bh["lines"]:
    top = (os.path.basename(bh["lines"][0]["file"]), bh["lines"][0]["line"])
    oracle_top = max(counts, key=lambda k: counts[k]) if counts else None
    if top != oracle_top:
        problems.append("top line differs: bloodhound %s:%d, perf %s" % (top[0], top[1], oracle_top))
print(json.dumps({"perf_samples": len(ips), "perf_spin_leaves": leaves, "bloodhound_self_count": bh["self_count"], "rows": report}))
if problems:
    for p in problems:
        print("lines oracle: " + p, file=sys.stderr)
    sys.exit(1)
