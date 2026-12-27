# /// script
# dependencies = ["pyarrow"]
# ///
# Checks the stack hashes of sealed runs, read with pyarrow. Arguments: a1 a2 b1, where a1 and a2 are two runs of one build
# (a1 with ASLR off) and b1 is a rebuild with an unrelated edit. Prints PASS/FAIL lines and exits 1 on any failure.
import collections
import sys

import pyarrow.ipc as ipc


def table(run, name):
    return ipc.open_file(f"{run}/tables/{name}.arrow").read_all()


def load(run):
    st = table(run, "stacks")
    fr = table(run, "frames")
    fn = table(run, "functions")
    names = dict(zip(fn.column("function_id").to_pylist(), fn.column("name").to_pylist()))
    frame_fn = dict(zip(fr.column("frame_id").to_pylist(), fr.column("function_id").to_pylist()))
    ids = st.column("stack_id").to_pylist()
    # Node 0 is the empty stack (no frame). Frame id 0 is a real frame (ids are dense from 0), so only node 0 is skipped.
    leaf = {i: names.get(frame_fn.get(f), "") for i, f in zip(ids, st.column("frame_id").to_pylist()) if i != 0}
    sa = table(run, "samples")
    cnt = collections.Counter()
    for e, s in zip(sa.column("event").to_pylist(), sa.column("stack_id").to_pylist()):
        if e == "on_cpu":
            cnt[s] += 1
    nodes = {}
    for i, h, p in zip(ids, st.column("hash").to_pylist(), st.column("path_hash").to_pylist()):
        nodes[i] = {"hash": h, "path": p, "leaf": leaf.get(i, ""), "samples": cnt.get(i, 0)}
    return st, nodes


def top(nodes, k):
    hot = [v for v in nodes.values() if v["samples"] > 0]
    hot.sort(key=lambda v: (-v["samples"], v["hash"]))
    return hot[:k]


fails = 0


def check(cond, msg):
    global fails
    print(("PASS " if cond else "FAIL ") + msg)
    if not cond:
        fails += 1


a1, a2, b1 = sys.argv[1:4]
st1, n1 = load(a1)
st2, n2 = load(a2)
stb, nb = load(b1)

for label, st in (("a1", st1), ("a2", st2), ("b1", stb)):
    for col in ("hash", "path_hash"):
        t = st.schema.field(col).type
        check(str(t) == "uint64", f"{label}: stacks.{col} is uint64 (pyarrow reads it: {t})")

check(n1[0]["hash"] == 0 if 0 in n1 else True, "the empty stack (node 0) hashes to 0")

by_hash2 = {v["hash"]: v for v in n2.values()}
by_path_b = collections.defaultdict(list)
for v in nb.values():
    by_path_b[v["path"]].append(v)

top1 = top(n1, 5)
for v in top1[:3]:
    w = by_hash2.get(v["hash"])
    check(w is not None and w["leaf"] == v["leaf"],
          f"same build, ASLR off vs on: top stack {v['leaf']} ({v['samples']} samples) has hash {v['hash']:016x} in both runs")

for v in top1[:3]:
    ws = by_path_b.get(v["path"], [])
    leaves = {w["leaf"] for w in ws}
    moved = "absent" if not ws else f"{ws[0]['hash']:016x}"
    check(v["leaf"] in leaves,
          f"rebuild: top stack {v['leaf']} keeps its path_hash {v['path']:016x} (hash {v['hash']:016x} -> {moved})")

print(f"stacks: {len(n1)} nodes in a1, {len(n2)} in a2, {len(nb)} in b1; {fails} failed check(s)")
sys.exit(1 if fails else 0)
