#!/usr/bin/env bash
# bloodhound export checks (docs/export.md): the three formats written from a fixture run (rfx hot, perf tier,
# unprivileged) and checked against what they claim. pprof: gzip; `pprof -raw` (nixpkgs' pprof, a test oracle only)
# for the per-sample values, which must sum exactly to the export's totals (on-CPU samples and ns, off-CPU ns);
# `pprof -top` for every function's share against bloodhound's top, within pprof's own display precision. speedscope
# and Chrome trace: parsed as JSON, the fields a viewer reads, and the totals in exact ns (the on-CPU weights and the
# off-CPU intervals). Then the kind and pid filters and the exit statuses. Last, one W3 run, read only, when it is
# present: its three formats, their times and sizes, checked the same way. Exits non-zero on the first failure.
# Artefacts go under out/export/.
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "export: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

fail() { echo "export: FAIL: $*" >&2; exit 1; }
ok() { echo "export: ok: $*"; }

T=out/export
rm -rf "$T"
mkdir -p "$T/runs"
scripts/build-fixtures >/dev/null
blood build bloodhound.main --release --symbols -o out/bin/bloodhound
BH=$PWD/out/bin/bloodhound

# The checks in Python (stdlib only, run isolated with -I).
cat > "$T/check.py" <<'PY'
import json, re, sys

UNITS = {"": 1.0, "ns": 1.0, "us": 1e3, "µs": 1e3, "ms": 1e6, "s": 1e9}

def value_ns(text):
    # A pprof value with its unit: ns, and the tolerance of its last displayed digit (half of it).
    m = re.fullmatch(r"([\d.]+)(\S*)", text.strip())
    if not m or m.group(2) not in UNITS:
        raise SystemExit("cannot read a pprof value: %r" % text)
    unit = UNITS[m.group(2)]
    dec = len(m.group(1).split(".")[1]) if "." in m.group(1) else 0
    return float(m.group(1)) * unit, 0.5 * unit / (10 ** dec)

def pprof_text(path):
    return open(path, encoding="utf-8", errors="replace").read()

def pprof_parse(text):
    total = re.search(r"of (\S+) total", text)
    if not total:
        raise SystemExit("no total in pprof -top output")
    rows = []
    for line in text.splitlines():
        m = re.match(r"^\s*(\S+)\s+[\d.e+-]+%\s+[\d.e+-]+%\s+(\S+)\s+[\d.e+-]+%\s+(.+)$", line)
        if m:
            name = re.sub(r" \((partial-)?inline\)$", "", m.group(3).strip())
            rows.append((m.group(1), name))
    return total.group(1), rows

def load(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)

def check_pprof_raw(raw_path, summary_path):
    # Exact: the per-sample values of the profile, summed by type, are the export's totals.
    lines = open(raw_path, encoding="utf-8", errors="replace").read().splitlines()
    i = lines.index("Samples:")
    types = lines[i + 1].split()
    sums = [0] * len(types)
    n = 0
    for line in lines[i + 2:]:
        if line.startswith("Locations"):
            break
        m = re.match(r"^\s*((?:\d+\s+)+\d+):", line)
        if not m:
            continue
        vals = [int(x) for x in m.group(1).split()]
        if len(vals) != len(types):
            raise SystemExit("raw sample with %d values for %d types" % (len(vals), len(types)))
        for k, v in enumerate(vals):
            sums[k] += v
        n += 1
    t = load(summary_path)["totals"]
    want = {"samples/count": t["on_cpu_samples"], "cpu/nanoseconds": t["on_cpu_ns"], "off_cpu/nanoseconds": t["off_cpu_ns"]}
    for k, name in enumerate(types):
        if name in want and sums[k] != want[name]:
            raise SystemExit("pprof raw %s sums to %d, export says %d" % (name, sums[k], want[name]))
    print("pprof raw: %d samples; %s summed exactly to the export's totals" % (n, ", ".join(types)))

def check_pprof_on(pprof_path, top_path, summary_path):
    total_tok, rows = pprof_parse(pprof_text(pprof_path))
    total = float(total_tok)
    want = load(summary_path)["totals"]["on_cpu_samples"]
    if int(total) != want:
        raise SystemExit("pprof samples total %d != export on_cpu_samples %d" % (total, want))
    flat = {}
    for v, name in rows:
        flat[name] = flat.get(name, 0.0) + float(v)
    top = {}
    for r in load(top_path)["rows"]:
        top[r["name"]] = top.get(r["name"], 0.0) + r["value"] * total / 100.0
    worst = 0.0
    for name in set(flat) | set(top):
        d = abs(flat.get(name, 0.0) - top.get(name, 0.0))
        worst = max(worst, d)
        if d > 0.5:
            raise SystemExit("on-CPU %s: pprof %s vs top %s" % (name, flat.get(name, 0.0), top.get(name, 0.0)))
    print("pprof on-CPU: %d samples, %d functions agree with top (worst count diff %.3f)" % (want, len(top), worst))

def check_pprof_off(pprof_path, top_path, summary_path):
    total_tok, rows = pprof_parse(pprof_text(pprof_path))
    total, total_tol = value_ns(total_tok)
    want = load(summary_path)["totals"]["off_cpu_ns"]
    if abs(total - want) > total_tol + 1.0:
        raise SystemExit("pprof off-CPU total %s ns != export off_cpu_ns %s" % (total, want))
    flat, tol = {}, {}
    for v, name in rows:
        ns, t = value_ns(v)
        flat[name] = flat.get(name, 0.0) + ns
        tol[name] = tol.get(name, 0.0) + t
    top = {}
    for r in load(top_path)["rows"]:
        top[r["name"]] = top.get(r["name"], 0.0) + r["value"] * 1e6
    for name in set(flat) | set(top):
        a, b = flat.get(name, 0.0), top.get(name, 0.0)
        if abs(a - b) > tol.get(name, 0.5) + 1.0:
            raise SystemExit("off-CPU %s: pprof %s ns vs top %s ns" % (name, a, b))
    print("pprof off-CPU: %.0f ns total, %d functions agree with top within pprof's display digits" % (want, len(top)))

def check_speedscope(path, summary_path):
    d = load(path)
    if not d.get("$schema", "").startswith("https://www.speedscope.app/"):
        raise SystemExit("speedscope: no schema")
    frames = d["shared"]["frames"]
    for f in frames:
        if not isinstance(f.get("name"), str):
            raise SystemExit("speedscope: a frame without a name")
        if "line" in f and not isinstance(f["line"], int):
            raise SystemExit("speedscope: a frame line is not a number")
    profs = d["profiles"]
    if not profs or not (0 <= d["activeProfileIndex"] < len(profs)):
        raise SystemExit("speedscope: no profiles or a bad activeProfileIndex")
    on = off = 0
    for p in profs:
        if p["type"] != "sampled" or p["unit"] != "nanoseconds":
            raise SystemExit("speedscope: profile %r is not sampled in ns" % p.get("name"))
        s, w = p["samples"], p["weights"]
        if len(s) != len(w):
            raise SystemExit("speedscope: samples and weights differ in %r" % p["name"])
        for st in s:
            for i in st:
                if not isinstance(i, int) or not (0 <= i < len(frames)):
                    raise SystemExit("speedscope: frame index %r out of range" % (i,))
        if any((not isinstance(x, int)) or x <= 0 for x in w):
            raise SystemExit("speedscope: a weight is not a positive integer in %r" % p["name"])
        if p["endValue"] != p["startValue"] + sum(w):
            raise SystemExit("speedscope: endValue of %r is not the sum of its weights" % p["name"])
        if p["name"].endswith("on-CPU"):
            on += sum(w)
        elif p["name"].endswith("off-CPU"):
            off += sum(w)
    summary = load(summary_path)["totals"]
    if on != summary["on_cpu_ns"] or off != summary["off_cpu_ns"]:
        raise SystemExit("speedscope totals %d/%d != export %d/%d" % (on, off, summary["on_cpu_ns"], summary["off_cpu_ns"]))
    print("speedscope: %d profiles, %d frames; on-CPU %d ns, off-CPU %d ns (exact)" % (len(profs), len(frames), on, off))

def check_chrome(path, summary_path):
    d = load(path)
    ev = d["traceEvents"]
    if d.get("displayTimeUnit") not in ("ns", "ms"):
        raise SystemExit("chrome: displayTimeUnit")
    off = 0.0
    off_n = 0
    for e in ev:
        if e.get("ph") not in ("X", "M", "C"):
            raise SystemExit("chrome: unexpected ph %r" % e.get("ph"))
        if not isinstance(e.get("pid"), int) or not isinstance(e.get("tid"), int):
            raise SystemExit("chrome: pid and tid must be integers: %r" % e)
        if e["ph"] == "X":
            if not (isinstance(e["ts"], (int, float)) and e["ts"] >= 0 and e["dur"] >= 0):
                raise SystemExit("chrome: bad ts or dur: %r" % e)
            if e["cat"].startswith("off_cpu"):
                off += e["dur"]
                off_n += 1
        elif e["ph"] == "M" and not isinstance(e.get("args", {}).get("name"), str):
            raise SystemExit("chrome: metadata without a name")
    summary = load(summary_path)["totals"]
    off_ns = round(off * 1000)
    if off_ns != summary["off_cpu_ns"]:
        raise SystemExit("chrome off-CPU total %d ns != export %d ns" % (off_ns, summary["off_cpu_ns"]))
    if any(e.get("cat") == "on_cpu" for e in ev):
        raise SystemExit("chrome: on-CPU samples must not be events")
    print("chrome: %d events (%d off-CPU intervals, %d ns exact)" % (len(ev), off_n, off_ns))

def main():
    mode = sys.argv[1]
    a = sys.argv[2:]
    if mode == "pprof-raw": check_pprof_raw(*a)
    elif mode == "pprof-on": check_pprof_on(*a)
    elif mode == "pprof-off": check_pprof_off(*a)
    elif mode == "speedscope": check_speedscope(*a)
    elif mode == "chrome": check_chrome(*a)
    else: raise SystemExit("unknown mode %s" % mode)

main()
PY

# The exit status of a command, which must be the one given (its output is dropped).
expect_status() {
    local want=$1; shift
    set +e
    "$@" >/dev/null 2>&1
    local got=$?
    set -e
    [ "$got" -eq "$want" ] || fail "expected exit $want, got $got: $*"
}

# The checks of one run's exports: pprof against go tool pprof (raw sums, exact; top, within display digits) and
# top; speedscope and Chrome by their fields and totals.
check_run() {
    local R=$1 tag=$2 dir="$T/$2"
    mkdir -p "$dir"
    local t0 t1
    t0=$(date +%s%N)
    "$BH" export "$R" --format pprof -o "$dir/all.pb.gz" > "$dir/pprof.json"
    t1=$(date +%s%N)
    echo "export: $tag pprof $(stat -c %s "$dir/all.pb.gz") bytes in $(( (t1 - t0) / 1000000 )) ms"
    gzip -t "$dir/all.pb.gz" || fail "$tag: pprof is not gzip"
    "$BH" export "$R" --format pprof --kind off_cpu -o "$dir/off.pb.gz" > "$dir/pprof-off.json"
    "$BH" export "$R" --format pprof --kind on_cpu -o "$dir/on.pb.gz" > "$dir/pprof-on.json"
    "$BH" top "$R" --kind function --by self -n 100000 > "$dir/top-on.json"
    "$BH" top "$R" --kind off_cpu --by self -n 100000 > "$dir/top-off.json"
    nix shell nixpkgs#pprof -c pprof -raw "$dir/all.pb.gz" > "$dir/raw.txt" 2>/dev/null
    python3 -I "$T/check.py" pprof-raw "$dir/raw.txt" "$dir/pprof.json" || fail "$tag: pprof raw sums"
    nix shell nixpkgs#pprof -c pprof -top -nodecount=100000 -nodefraction=0 -edgefraction=0 -sample_index=samples "$dir/all.pb.gz" > "$dir/pprof-on.txt" 2>/dev/null
    python3 -I "$T/check.py" pprof-on "$dir/pprof-on.txt" "$dir/top-on.json" "$dir/pprof.json" || fail "$tag: pprof on-CPU"
    nix shell nixpkgs#pprof -c pprof -top -nodecount=100000 -nodefraction=0 -edgefraction=0 -sample_index=off_cpu "$dir/all.pb.gz" > "$dir/pprof-off.txt" 2>/dev/null
    python3 -I "$T/check.py" pprof-off "$dir/pprof-off.txt" "$dir/top-off.json" "$dir/pprof.json" || fail "$tag: pprof off-CPU"
    "$BH" export "$R" --format speedscope -o "$dir/all.speedscope.json" > "$dir/speedscope.json"
    python3 -I "$T/check.py" speedscope "$dir/all.speedscope.json" "$dir/speedscope.json" || fail "$tag: speedscope"
    "$BH" export "$R" --format chrome -o "$dir/all.chrome.json" > "$dir/chrome.json"
    python3 -I "$T/check.py" chrome "$dir/all.chrome.json" "$dir/chrome.json" || fail "$tag: chrome"
}

# 1. the fixture run (rfx hot): the perf tier, unprivileged.
"$BH" run --quiet --out "$T/runs" -- out/fixtures/rfx hot >/dev/null
R="$T/runs/$(cat "$T/runs/last")"
ok "run $R"
check_run "$R" rfx
ok "rfx: pprof agrees with go tool pprof (raw sums exact; top within display digits); speedscope and Chrome checked"

# 1b. the build-id: the Blood fixture (bfx) has one, and the pprof mapping of its binary carries it.
"$BH" run --quiet --out "$T/runs" -- out/fixtures/bfx hot >/dev/null
B="$T/runs/$(cat "$T/runs/last")"
BID=$(python3 -I -c 'import json,sys; m=json.load(open(sys.argv[1])); print(m["meta"]["binaries"][0]["build_id"])' "$B/manifest.json")
[ -n "$BID" ] || fail "bfx: no build-id in its manifest"
"$BH" export "$B" --format pprof -o "$T/bfx.pb.gz" > /dev/null
gzip -dc "$T/bfx.pb.gz" > "$T/bfx.pb"
grep -aq "$BID" "$T/bfx.pb" || fail "bfx: the pprof mapping does not carry the manifest's build-id $BID"
ok "pprof mapping carries the build-id $BID (bfx)"

# 2. the kind and pid filters: off-CPU only, the run's own process (all of it), and a pid it does not have.
"$BH" export "$R" --format speedscope --kind off_cpu -o "$T/rfx/off-only.speedscope.json" > "$T/rfx/off-only.json"
python3 -I "$T/check.py" speedscope "$T/rfx/off-only.speedscope.json" "$T/rfx/off-only.json" || fail "rfx: off_cpu speedscope"
PID=$("$BH" top "$R" --kind processes | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print([r["pid"] for r in d["rows"] if r["exe"].endswith("/rfx")][0])')
"$BH" export "$R" --format chrome --pid "$PID" -o "$T/rfx/pid.chrome.json" > "$T/rfx/pid.json"
"$BH" export "$R" --format chrome -o "$T/rfx/all2.chrome.json" > "$T/rfx/all2.json"
python3 - "$T/rfx/pid.json" "$T/rfx/all2.json" <<'PY' || fail "rfx: --pid of the run's own process changed the totals"
import json, sys
a = json.load(open(sys.argv[1]))["totals"]
b = json.load(open(sys.argv[2]))["totals"]
assert a == b, (a, b)
PY
"$BH" export "$R" --format pprof --pid 1 -o "$T/rfx/nopid.pb.gz" > "$T/rfx/nopid.json"
python3 - "$T/rfx/nopid.json" <<'PY' || fail "rfx: --pid 1 (not in the run) kept samples"
import json, sys
t = json.load(open(sys.argv[1]))["totals"]
assert t["on_cpu_samples"] == 0 and t["off_cpu_ns"] == 0, t
PY
gzip -t "$T/rfx/nopid.pb.gz" || fail "rfx: empty pprof is not gzip"
ok "filters: --kind off_cpu, --pid of the run's process (same totals), --pid 1 (empty)"

# 3. the exits: a usage error is 2, an unknown run is 1, a bad format is 2.
expect_status 2 "$BH" export "$R" --format svg -o "$T/rfx/x"
expect_status 2 "$BH" export "$R" --format pprof
expect_status 1 "$BH" export "$T/runs/no-such-run" --format pprof -o "$T/rfx/x"
ok "exit statuses: 2 for a bad format or missing -o, 1 for an unknown run"

# 4. one W3 run, read only, when it is present (the cold blood build of bloodhound: 1.5M samples).
W3=$(ls -d "$HOME"/.cache/bloodhound/bloodc/runs/w3/w3-host-r1-* 2>/dev/null | head -1 || true)
if [ -n "$W3" ] && [ -d "$W3/tables" ]; then
    ok "W3 run $(basename "$W3") (read only)"
    check_run "$W3" w3
    for f in speedscope chrome; do
        t0=$(date +%s%N)
        "$BH" export "$W3" --format $f -o "$T/w3/timed.$f.json" > "$T/w3/timed.$f.summary.json"
        t1=$(date +%s%N)
        echo "export: w3 $f $(stat -c %s "$T/w3/timed.$f.json") bytes in $(( (t1 - t0) / 1000000 )) ms"
    done
    ok "W3: pprof agrees with go tool pprof (raw sums exact; top within display digits); speedscope and Chrome checked"
else
    echo "export: skip: no W3 run under ~/.cache/bloodhound/bloodc/runs/w3 (the W3 checks need it)"
fi

ok "export checks passed"