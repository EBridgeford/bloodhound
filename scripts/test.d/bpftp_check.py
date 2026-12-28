#!/usr/bin/env python3
# The checks of scripts/test.d/bpftp.sh: bh_bpf_tool's exec records against strace -f -e trace=execve of the same
# command, and its block records against the known dd workload. Usage: bpftp_check.py DIR
import json
import re
import sys

d = sys.argv[1]
bad = []


def check(cond, msg):
    if not cond:
        bad.append(msg)
    print(("ok   " if cond else "FAIL ") + msg)


# 1. exec: every execve attempt is one record, the failed ones included.
report = json.load(open(f"{d}/exec.json"))
want = []
line_re = re.compile(r'^\d+\s+execve\("[^"]*", \[(.*)\], 0x[0-9a-f]+ /\*')
for line in open(f"{d}/strace.txt", errors="replace"):
    m = line_re.match(line)
    if m:
        want.append(json.loads("[" + m.group(1) + "]"))
# A string of 255 bytes or more keeps its first 255 bytes; only 32 entries are read.
cut = lambda a: len(a) > 32 or any(len(s) >= 255 for s in a)
expect = sorted((json.dumps([s[:255] for s in a[:32]]), cut(a)) for a in want)
records = report["execs"]["records"]
# The held child execs sh once, before strace's command does the same.
got = sorted((json.dumps(r["argv"]), r["truncated"]) for r in records)
check(len(want) > 40, f"strace saw {len(want)} execve calls")
check(got == expect, f"exec records equal strace's argv, cut and flagged where the probe cuts ({len(got)} records, {len(expect)} calls)")
check(not any(r["unreadable"] for r in records), "no unreadable argv")
check(report["execs"]["drops"] == 0, "no exec record dropped")

# 2. block I/O on the loop device.
report = json.load(open(f"{d}/blk.json"))
minor = int(open(f"{d}/minor").read())
mine = [b for b in report["blocks"]["records"] if b["target"] and b["major"] == 7 and b["minor"] == minor]
ops = sorted((b["op"], b["sector"], b["bytes"]) for b in mine)
# REQ_OP_READ is 0, REQ_OP_WRITE is 1.
exp = sorted([(1, 128 * i, 65536) for i in range(16)] + [(0, 128 * i, 65536) for i in range(8)])
check(ops == exp, f"16 writes and 8 reads of 65536 bytes at the sequential sectors ({len(ops)} target requests)")
check(all(b["error"] == 0 and b["dur_ns"] > 0 for b in mine), "status 0 and a positive latency")
check(report["blocks"]["drops"] == 0, "no block record dropped")

if bad:
    print(f"FAILED: {len(bad)} check(s)")
    sys.exit(1)
print("all exec and block I/O checks pass")
