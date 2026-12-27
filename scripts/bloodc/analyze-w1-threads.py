# /// script
# dependencies = ["pyarrow"]
# ///
# Thread balance of one run, from its tables (pyarrow: a test oracle reading Arrow IPC; uv runs the header's script).
#   nix shell nixpkgs#uv -c uv run scripts/bloodc/analyze-w1-threads.py RUNDIR [--brief]
# Prints JSON: the threads in the table, how many ran on CPU, the share of the busiest, the threads that make 90 % of the
# on-CPU samples, and (without --brief) the twelve busiest threads with their first and last time (ms from the first thread).
import sys, collections, json
import pyarrow.ipc as ipc

args = [a for a in sys.argv[1:] if not a.startswith("--")]
brief = "--brief" in sys.argv
run = args[0]
t = f"{run}/tables"

def load(name):
    return ipc.open_file(f"{t}/{name}.arrow").read_all()

samples = load("samples")
threads = load("threads")
tid = samples.column("tid").to_pylist()
event = samples.column("event").to_pylist()
cnt = collections.Counter(tid[i] for i, e in enumerate(event) if e == "on_cpu")
total = sum(cnt.values())
names = dict(zip(threads.column("tid").to_pylist(), threads.column("comm").to_pylist()))
first = dict(zip(threads.column("tid").to_pylist(), threads.column("first_ns").to_pylist()))
last = dict(zip(threads.column("tid").to_pylist(), threads.column("last_ns").to_pylist()))
t0 = min(v for v in first.values() if v) if first else 0
rows = sorted(cnt.items(), key=lambda kv: -kv[1])
acc, need90 = 0, None
for k, (_, n) in enumerate(rows, 1):
    acc += n
    if need90 is None and acc >= 0.9 * total:
        need90 = k
out = {
    "run": run.rstrip("/").split("/")[-1],
    "threads_in_table": threads.num_rows,
    "threads_with_on_cpu": len(rows),
    "on_cpu_samples": total,
    "max_share_pct": round(100 * rows[0][1] / total, 2) if rows else None,
    "mean_per_running_thread": round(total / len(rows), 1) if rows else None,
    "threads_for_90pct": need90,
}
if not brief:
    out["by_thread"] = [
        {"tid": th, "comm": names.get(th), "on_cpu": n, "share_pct": round(100 * n / total, 2),
         "first_ms": round(((first.get(th) or t0) - t0) / 1e6, 1), "last_ms": round(((last.get(th) or t0) - t0) / 1e6, 1)}
        for th, n in rows[:12]
    ]
print(json.dumps(out))