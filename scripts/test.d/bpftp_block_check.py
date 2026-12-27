# /// script
# requires-python = ">=3.10"
# dependencies = ["pyarrow"]
# ///
# The block I/O proof (scripts/test.d/bpftp.sh runs it on the host after the VM job): the blockio table of a run that did
# 16 direct writes and 8 direct reads of 65536 bytes on a loop device, against strace -y of the same commands (the oracle:
# its lines name the file each call used). Usage: bpftp_block_check.py RUN_DIR STRACE_TXT LOOP_MINOR
#
# The table holds every request the run saw on any device. The target's requests (issuer "target") are the oracle's:
# their counts and bytes equal strace's calls on the loop device, their device is the loop's (7:MINOR), their sectors are
# the sequential offsets (write i at sector 128 i, read i likewise), and each has status 0 and a positive latency. The
# other requests (issuer "other") are reported as facts, not checked: in the VM they are reads of the new loop device by
# another task (device probing when the device appears). The io.latency sketch and the manifest count every request; top
# --kind io reports each op's count over every request, and its target_requests over the target's.
import json
import re
import subprocess
import sys
from collections import Counter

import pyarrow.ipc as ipc

run_dir, strace_path, minor = sys.argv[1], sys.argv[2], sys.argv[3]
WRITES, READS, BYTES = 16, 8, 65536
bad = []


def check(cond, msg):
    if not cond:
        bad.append(msg)
    print(("ok   " if cond else "FAIL ") + msg)


# strace oracle: write and read calls on the loop device that returned 65536 bytes.
loop_re = re.compile(r"^\d+\s+(read|write)\(\d+</dev/loop%s>.*\)\s+= (\d+)$" % minor)
calls = Counter()
for line in open(strace_path, encoding="utf-8", errors="replace"):
    m = loop_re.match(line.rstrip())
    if m:
        calls[(m.group(1), int(m.group(2)))] += 1
print("strace on /dev/loop%s: write %s, read %s (65536-byte calls)" % (minor, calls[("write", BYTES)], calls[("read", BYTES)]))
check(calls[("write", BYTES)] == WRITES, "strace: %d direct writes of 65536 bytes on the loop device" % WRITES)
check(calls[("read", BYTES)] == READS, "strace: %d direct reads of 65536 bytes on the loop device" % READS)

t = ipc.open_file(run_dir + "/tables/blockio.arrow").read_all()
d = t.to_pydict()
n = t.num_rows
tg = [i for i in range(n) if d["issuer"][i] == "target"]
ot = [i for i in range(n) if d["issuer"][i] != "target"]
print("table: %d requests, %d by the target, %d by other tasks; by other: %s" % (
    n, len(tg), len(ot), sorted(Counter((d["op"][i], d["bytes"][i], d["dev"][i]) for i in ot).items())))
tgt_ops = Counter((d["op"][i], d["bytes"][i]) for i in tg)
check(tgt_ops == Counter({("write", BYTES): WRITES, ("read", BYTES): READS}),
      "target requests: %d writes and %d reads of 65536 bytes (%s)" % (WRITES, READS, sorted(tgt_ops.items())))
check(all(d["dev"][i] == "7:%s" % minor for i in tg), "target requests on the loop device 7:%s" % minor)
secs = sorted((d["op"][i], d["sector"][i]) for i in tg)
exp = sorted([("write", 128 * i) for i in range(WRITES)] + [("read", 128 * i) for i in range(READS)])
check(secs == exp, "target sectors are the sequential offsets (write i at 128 i, read i likewise)")
check(all(d["error"][i] == 0 for i in tg), "target requests have status 0")
check(all(d["dur_ns"][i] > 0 for i in tg), "target requests have a positive latency (min %s ns)" % min(d["dur_ns"][i] for i in tg))

manifest = json.load(open(run_dir + "/manifest.json", encoding="utf-8"))
bio = manifest["bpf"]["block_io"]
check(bio["requests"] == n, "manifest block_io.requests == table rows (%s == %d)" % (bio["requests"], n))
check(bio["drops"] == 0, "manifest block_io.drops is 0 (%s)" % bio["drops"])
hist = json.loads(subprocess.run(["out/bin/bloodhound", "hist", run_dir, "io.latency"], check=True, capture_output=True, text=True).stdout)
check(hist["count"] == n, "hist io.latency count == table rows (%s == %d)" % (hist["count"], n))
top = json.loads(subprocess.run(["out/bin/bloodhound", "top", run_dir, "--kind", "io"], check=True, capture_output=True, text=True).stdout)
per_op = Counter()
per_op_t = Counter()
for r in top["rows"]:
    per_op[r["op"]] += r["requests"]
    per_op_t[r["op"]] += r["target_requests"]
all_op = Counter(d["op"][i] for i in range(n))
tgt_op = Counter(d["op"][i] for i in tg)
check(per_op == all_op and per_op_t == tgt_op, "top --kind io per op: requests %s, target %s (table: %s, %s)" % (dict(per_op), dict(per_op_t), dict(all_op), dict(tgt_op)))
check(sum(r["errors"] for r in top["rows"]) == 0 and top["note"] == "", "top --kind io: no errors, no note")

if bad:
    print("FAILED: %d check(s)" % len(bad))
    sys.exit(1)
print("all block I/O checks pass")
