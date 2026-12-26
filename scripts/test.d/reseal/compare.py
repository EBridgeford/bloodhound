# /// script
# dependencies = ["pyarrow"]
# ///
# Compares a re-sealed run with the run it was sealed from. Every table of the manifest must read back equal with
# pyarrow (the same rows, the same dictionaries); the manifests agree except meta.resealed_from; the summaries, metrics
# and findings agree once each run directory (and so its run_id) is replaced by <RUN>.
# Usage: compare.py ORIG_RUN_DIR RESEALED_RUN_DIR
import json
import sys
import pyarrow.ipc as ipc

orig, res = sys.argv[1].rstrip("/"), sys.argv[2].rstrip("/")
fails = []


def load(run, name):
    with open(f"{run}/{name}") as f:
        return f.read()


om = json.loads(load(orig, "manifest.json"))
rm = json.loads(load(res, "manifest.json"))
if rm["meta"].get("resealed_from") != orig.split("/")[-1]:
    fails.append(f"resealed_from is {rm['meta'].get('resealed_from')!r}, not the original run id")
om["meta"].pop("resealed_from", None)
rm["meta"].pop("resealed_from", None)
if om != rm:
    fails.append("manifests differ (other than resealed_from)")

if set(om["tables"]) != set(rm["tables"]):
    fails.append("table sets differ")
for name in sorted(om["tables"]):
    a = ipc.open_file(f"{orig}/tables/{name}.arrow").read_all()
    b = ipc.open_file(f"{res}/tables/{name}.arrow").read_all()
    if not a.equals(b):
        fails.append(f"table {name} differs ({a.num_rows} vs {b.num_rows} rows)")


def normal(run, text):
    return text.replace(run, "<RUN>").replace(run.split("/")[-1], "<RUN>")


for name in ("summary.json", "metrics.json", "findings.json"):
    if json.loads(normal(orig, load(orig, name))) != json.loads(normal(res, load(res, name))):
        fails.append(f"{name} differs (other than the run directory)")

for line in fails:
    print(f"reseal: FAIL: {line}")
if fails:
    sys.exit(1)
print(f"reseal: {len(om['tables'])} tables equal with pyarrow; manifest, summary, metrics and findings agree")