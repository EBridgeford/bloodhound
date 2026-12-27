# stack_totals_check.py RUN_DIR: checks the stack_totals table of a sealed run against its samples and stacks tables.
# A test oracle (pyarrow): the table is built by bloodhound; this reads it back. Exits non-zero on the first mismatch.
# /// script
# requires-python = ">=3.10"
# dependencies = ["pyarrow"]
# ///
import json, os, sys
import pyarrow.ipc as ipc

def load(run, name):
    p = os.path.join(run, "tables", name + ".arrow")
    with open(p, "rb") as f:
        return ipc.open_file(f).read_all()

def fail(msg):
    print("stack_totals_check: FAIL: " + msg, file=sys.stderr)
    sys.exit(1)

run = sys.argv[1]
samples = load(run, "samples")
stacks = load(run, "stacks")
totals = load(run, "stack_totals")
man = json.load(open(os.path.join(run, "manifest.json")))
if "stack_totals" not in man["tables"]:
    fail("manifest has no stack_totals entry")

# Per event kind: the samples table's own counts and weights.
ev = samples.column("event").to_pylist()
wt = samples.column("weight").to_pylist()
want_n, want_w = {}, {}
for e, w in zip(ev, wt):
    want_n[e] = want_n.get(e, 0) + 1
    want_w[e] = want_w.get(e, 0) + w

kinds = totals.column("kind").to_pylist()
sn = totals.column("self_samples").to_pylist()
sw = totals.column("self_weight").to_pylist()
tn = totals.column("total_samples").to_pylist()
tw = totals.column("total_weight").to_pylist()
got_n, got_w = {}, {}
for k, a, b in zip(kinds, sn, sw):
    got_n[k] = got_n.get(k, 0) + a
    got_w[k] = got_w.get(k, 0) + b
for k in set(want_n) | set(got_n):
    if want_n.get(k, 0) != got_n.get(k, 0):
        fail(f"self_samples for {k}: stack_totals {got_n.get(k, 0)}, samples {want_n.get(k, 0)}")
    if want_w.get(k, 0) != got_w.get(k, 0):
        fail(f"self_weight for {k}: stack_totals {got_w.get(k, 0)}, samples {want_w.get(k, 0)}")

for a, b, c, d in zip(sn, tn, sw, tw):
    if b < a or d < c:
        fail("a total below its self")

# Depth-1 nodes (the root's children) partition every non-empty stack: their totals sum to all self counts below the root.
depth = dict(zip(stacks.column("stack_id").to_pylist(), stacks.column("depth").to_pylist()))
ids = totals.column("stack_id").to_pylist()
top_n, below_n = {}, {}
for sid, k, a, b in zip(ids, kinds, sn, tn):
    d = depth.get(sid, 0)
    if d == 1:
        top_n[k] = top_n.get(k, 0) + b
    if d >= 1:
        below_n[k] = below_n.get(k, 0) + a
for k in set(top_n) | set(below_n):
    if top_n.get(k, 0) != below_n.get(k, 0):
        fail(f"depth-1 totals for {k} ({top_n.get(k, 0)}) do not equal the self counts below the root ({below_n.get(k, 0)})")

print(f"stack_totals_check: ok: {totals.num_rows} rows; self counts and weights equal the samples table per kind; totals partition the stacks by their depth-1 node")
