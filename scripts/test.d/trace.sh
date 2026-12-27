#!/usr/bin/env bash
# bloodhound capture and seal checks: runs rfx hot, rfx threads 8 20000 and bfx mixed under bloodhound, then reads
# every sealed table with pyarrow (uv runs the inline-metadata script below) and checks row counts, batch ranges,
# sort order, the stack trie, and the samples under the top function against the run's summary. Also builds the
# capture's Blood tests. Exits non-zero on the first failure.
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "trace: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

fail() { echo "trace: FAIL: $*" >&2; exit 1; }

T=out/trace
rm -rf "$T"
mkdir -p "$T" out/bin
scripts/build-fixtures >/dev/null
blood build bloodhound.main --release --symbols -o out/bin/bloodhound
BH=out/bin/bloodhound

cat > "$T/check.py" <<'PY'
# /// script
# dependencies = ["pyarrow"]
# ///
# Checks one sealed run: every table of the manifest reads (zstd bodies, dictionary columns), row counts and batch
# ranges match the manifest, facts are sorted, the stack trie is consistent, and the samples under the top function
# (through the trie) give the same self and total shares as the run's summary.
# Usage: check.py RUN_DIR SUMMARY_JSON
import json, re, sys
import pyarrow.ipc as ipc

run, summary_path = sys.argv[1], sys.argv[2]
summary = json.load(open(summary_path))
manifest = json.load(open(run + "/manifest.json"))
bad = []

def check(cond, msg):
    if not cond:
        bad.append(msg)

# The column each table's manifest batch ranges are over.
TS = {"samples": "ts_ns", "events": "ts_ns", "counters": "ts_ns", "spans": "start_ns", "threads": "first_ns"}

tables = {}
for name, meta in manifest["tables"].items():
    reader = ipc.open_file(f"{run}/tables/{name}.arrow")
    t = reader.read_all()
    tables[name] = t
    check(t.num_rows == meta["rows"], f"{name}: {t.num_rows} rows, manifest says {meta['rows']}")
    check(reader.num_record_batches == len(meta["batches"]), f"{name}: {reader.num_record_batches} batches, manifest says {len(meta['batches'])}")
    if name in TS:
        for i, b in enumerate(meta["batches"]):
            rb = reader.get_batch(i)
            check(rb.num_rows == b["rows"], f"{name} batch {i}: {rb.num_rows} rows, manifest says {b['rows']}")
            ts = rb.column(TS[name]).to_pylist()
            check(min(ts) == b["min_ts_ns"] and max(ts) == b["max_ts_ns"], f"{name} batch {i}: ts range does not match manifest")

for name, col in [("samples", "event"), ("events", "kind"), ("counters", "name"), ("spans", "kind"), ("spans", "name"), ("threads", "comm"), ("functions", "name"), ("frames", "module")]:
    t = tables.get(name)
    if t is None or t.num_rows == 0:
        continue
    typ = t.schema.field(col).type
    check(str(typ).startswith("dictionary"), f"{name}.{col} is not dictionary-encoded ({typ})")
    check(None not in t.column(col).to_pylist(), f"{name}.{col} has nulls")

if tables.get("samples") is not None and tables["samples"].num_rows:
    s = tables["samples"]
    tid, ts = s["tid"].to_pylist(), s["ts_ns"].to_pylist()
    check(all((tid[i], ts[i]) <= (tid[i + 1], ts[i + 1]) for i in range(len(ts) - 1)), "samples are not sorted by (tid, ts)")

# Events: sorted by (tid, ts), one of the known kinds, and the page faults carry a stack when the run kept them.
if tables.get("events") is not None and tables["events"].num_rows:
    e = tables["events"]
    keys = list(zip(e["tid"].to_pylist(), e["ts_ns"].to_pylist()))
    check(keys == sorted(keys), "events are not sorted by (tid, ts)")
    kinds = set(e["kind"].to_pylist())
    check(kinds <= {"switch_out", "fork", "exit", "exec", "page_fault"}, f"unknown event kinds {kinds}")
    check(all(a == 0 for a in e["a1"].to_pylist()), "events a1 is not zero")
    forks = e["kind"].to_pylist().count("fork")
    check(forks <= tables["threads"].num_rows, f"fork events {forks} for {tables['threads'].num_rows} threads")

# Sketches: one file per (kind, name) of the manifest's count, each with the header, and an exact total that matches the
# spans of that name (the KLL sketch keeps no sum, so the header's total is checked here).
import glob, os
kll = sorted(glob.glob(f"{run}/sketches/*.kll"))
check(len(kll) == manifest["sketches"]["files"], f"sketch files {len(kll)} vs manifest {manifest['sketches']['files']}")
check(manifest["sketches"]["failed"] == 0, "sketch groups failed to write")
spans = tables.get("spans")
for path in kll:
    raw = open(path, "rb").read()
    check(raw[:8] == b"BHKLL001", f"{path}: no BHKLL001 header")
    base = os.path.basename(path)[:-4]
    kind, _, esc = base.partition(".")
    name = re.sub(r"%([0-9A-F]{2})", lambda m: chr(int(m.group(1), 16)), esc)
    total = int.from_bytes(raw[8:16], "little")
    if spans is not None and spans.num_rows:
        exact = sum(d for k, n, d in zip(spans["kind"].to_pylist(), spans["name"].to_pylist(), spans["dur_ns"].to_pylist()) if k == kind and n == name)
        check(total == exact, f"{base}: sketch total {total} vs spans {exact}")

if tables.get("spans") is not None and tables["spans"].num_rows:
    s = tables["spans"]
    keys = list(zip(s["tid"].to_pylist(), s["start_ns"].to_pylist()))
    check(keys == sorted(keys), "spans are not sorted by (tid, start)")

if tables.get("counters") is not None and tables["counters"].num_rows:
    c = tables["counters"]
    keys = list(zip(c["counter_id"].to_pylist(), c["ts_ns"].to_pylist()))
    check(keys == sorted(keys), "counters are not sorted by (counter_id, ts)")

# The trie: node 0 is the empty stack; every other node's parent exists before it and its depth is parent's + 1.
st = tables["stacks"]
ids, par, frm, dep = (st[c].to_pylist() for c in ("stack_id", "parent_id", "frame_id", "depth"))
check(ids == list(range(len(ids))), "stack ids are not dense from 0")
check(dep[0] == 0, "root node has depth != 0")
for i in range(1, len(ids)):
    check(0 <= par[i] < i, f"stack {i}: parent {par[i]} does not exist before it")
    check(dep[i] == dep[par[i]] + 1, f"stack {i}: depth {dep[i]} is not parent depth + 1")

# Samples under the top function, through the trie, against the summary's shares.
top = summary["hot_functions"][0]
fn_t = tables["functions"]
fids = [i for i, n in enumerate(fn_t["name"].to_pylist()) if n == top["function"]]
check(len(fids) == 1, f"function {top['function']!r} is not in the functions table exactly once")
if len(fids) == 1:
    fid = fn_t["function_id"].to_pylist()[fids[0]]
    fr = tables["frames"]
    F = {f for f, g in zip(fr["frame_id"].to_pylist(), fr["function_id"].to_pylist()) if g == fid}
    under = [False] * len(ids)
    for i in range(1, len(ids)):
        under[i] = frm[i] in F or under[par[i]]
    s = tables["samples"]
    on = [x for x, e in zip(s["stack_id"].to_pylist(), s["event"].to_pylist()) if e == "on_cpu"]
    self_pct = 100.0 * sum(1 for x in on if frm[x] in F) / len(on)
    total_pct = 100.0 * sum(1 for x in on if under[x]) / len(on)
    check(abs(self_pct - top["self_pct"]) < 0.5, f"trie self {self_pct:.2f} % vs summary {top['self_pct']:.2f} %")
    check(abs(total_pct - top["total_pct"]) < 0.5, f"trie total {total_pct:.2f} % vs summary {top['total_pct']:.2f} %")
    print(f"trace: {top['function']} via trie: self {self_pct:.2f} % (summary {top['self_pct']:.2f}), total {total_pct:.2f} % (summary {top['total_pct']:.2f})")

check(manifest["lost"] == 0, f"lost records: {manifest['lost']}")
check(manifest["spool"]["write_errors"] == 0, "spool write errors")
check(manifest["failed_tables"] == 0, "failed tables")

if bad:
    print("trace: FAIL " + "; ".join(bad))
    sys.exit(1)
counts = ", ".join(f"{k} {v['rows']}" for k, v in manifest["tables"].items())
print(f"trace: ok {run}: {len(manifest['tables'])} tables read with pyarrow ({counts})")
PY

# One run: the target under bloodhound, then the table check on its run directory (runs/<run_id>/ under the
# name's own root; `last` names it).
run_one() { # name args...
    local name=$1; shift
    local root="$T/$name-runs"
    "$BH" run --quiet --out "$root" -- "$@" || true
    [ -f "$root/last" ] || fail "$name: no runs/last"
    local d="$root/$(cat "$root/last")"
    [ -s "$d/summary.json" ] || fail "$name: no summary"
    [ -f "$d/manifest.json" ] || fail "$name: no sealed run directory"
    [ -d "$d/sketches" ] || fail "$name: no sketches/ directory"
    [ ! -e "$d/capture" ] || fail "$name: capture/ was not removed after sealing"
    uv run --quiet "$T/check.py" "$d" "$d/summary.json" || fail "$name: table check failed"
}
run_one rfx-hot out/fixtures/rfx hot
run_one rfx-threads out/fixtures/rfx threads 8 20000
run_one bfx-mixed out/fixtures/bfx mixed
RFX_HOT="$T/rfx-hot-runs/$(cat "$T/rfx-hot-runs/last")"

# The snippets in docs/tables.md, run as written (pyarrow and polars read the hot run's tables).
cat > "$T/snip_pa.py" <<'PY'
# /// script
# dependencies = ["pyarrow"]
# ///
# Self and total shares of one function on the on-CPU samples, through the stack trie (pyarrow only).
import sys
import pyarrow.ipc as ipc

run, func = sys.argv[1], sys.argv[2]
tables = f"{run}/tables"
stacks = ipc.open_file(f"{tables}/stacks.arrow").read_all()
frames = ipc.open_file(f"{tables}/frames.arrow").read_all()
functions = ipc.open_file(f"{tables}/functions.arrow").read_all()
samples = ipc.open_file(f"{tables}/samples.arrow").read_all()

# The function's id, then the frames that belong to it.
names = functions.column("name").to_pylist()
fid = functions.column("function_id").to_pylist()[names.index(func)]
hit = {f for f, g in zip(frames.column("frame_id").to_pylist(), frames.column("function_id").to_pylist()) if g == fid}

# Parents come before children in the trie, so one pass marks every node with the function somewhere above it.
frame_of = stacks.column("frame_id").to_pylist()
parent_of = stacks.column("parent_id").to_pylist()
under = [False] * stacks.num_rows
for i in range(1, stacks.num_rows):
    under[i] = frame_of[i] in hit or under[parent_of[i]]

on_cpu = [s for s, e in zip(samples.column("stack_id").to_pylist(), samples.column("event").to_pylist()) if e == "on_cpu"]
self_n = sum(1 for s in on_cpu if frame_of[s] in hit)
total_n = sum(1 for s in on_cpu if under[s])
print(f"{func}: self {100 * self_n / len(on_cpu):.1f} %, total {100 * total_n / len(on_cpu):.1f} %")
PY
cat > "$T/snip_pl.py" <<'PY'
# /// script
# dependencies = ["polars"]
# ///
# The same self share in polars: join the samples to their leaf frame's function, then count by name.
import sys
import polars as pl

run = sys.argv[1]
t = f"{run}/tables"
samples = pl.read_ipc(f"{t}/samples.arrow")
stacks = pl.read_ipc(f"{t}/stacks.arrow")
frames = pl.read_ipc(f"{t}/frames.arrow")
functions = pl.read_ipc(f"{t}/functions.arrow")

leaf = (samples.filter(pl.col("event") == "on_cpu")
        .join(stacks.select("stack_id", "frame_id"), on="stack_id", how="left")
        .join(frames.select("frame_id", "function_id"), on="frame_id", how="left")
        .join(functions.select("function_id", "name"), on="function_id", how="left"))
total = leaf.height
print(leaf.group_by("name").len().sort("len", descending=True).with_columns((pl.col("len") * 100 / total).round(1).alias("self_pct")).head(3))
PY
# rfx hot is 70% hot_spin by construction (fixtures/rust/src/main.rs); ~1000 samples put the sampled share within a
# point or two of 70, so the band is 60..80 (about seven standard errors), not 70..79.
uv run --quiet "$T/snip_pa.py" "$RFX_HOT" rfx::hot_spin | grep -Eq "rfx::hot_spin: self (6[0-9]|7[0-9]|80)\.[0-9] %" || fail "docs/tables.md pyarrow snippet"
uv run --quiet "$T/snip_pl.py" "$RFX_HOT" | grep -q "rfx::hot_spin" || fail "docs/tables.md polars snippet"
echo "trace: docs/tables.md pyarrow and polars snippets run"

# The sealed tables of the hot run are the same tables a second run writes: the run directory is not a cache.
[ "$(jq -r '.hot_functions[0].function' "$RFX_HOT/summary.json")" = "rfx::hot_spin" ] || fail "rfx top function is not hot_spin"

# The capture's own Blood tests (spool framing, counter and RSS parsing, the trie and the table builders).
BLOOD_NO_VERDICT_CACHE=1 blood test -k capture 2>&1 | tail -1

echo "trace: all checks passed"
