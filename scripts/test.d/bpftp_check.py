#!/usr/bin/env python3
# The exec probe's check (scripts/test.d/bpftp.sh runs it in the VM): the processes table and the manifest's processes
# block against strace -f -e trace=execve of the same command. Usage: bpftp_check.py RUN_DIR STRACE_TXT PROCS_JSON
#
# strace is the oracle. A successful execve (= 0) is one process image: its argv is exact when the probe recorded it,
# and the probe flags a record cut to its slots (more than 32 entries, or a string of 255 bytes or more: the first 255
# bytes are kept). A failed execve (= -1) has no image, so it is one exec record without a match.
import json
import re
import sys

run_dir, strace_path, procs_path = sys.argv[1], sys.argv[2], sys.argv[3]
bad = []


def check(cond, msg):
    if not cond:
        bad.append(msg)
    print(("ok   " if cond else "FAIL ") + msg)


ok_execs, failed_execs = [], 0
line_re = re.compile(r'^\d+\s+execve\("[^"]*", \[(.*)\], 0x[0-9a-f]+ /\*')
for line in open(strace_path, encoding="utf-8", errors="replace"):
    if "execve(" not in line:
        continue
    if line.rstrip().endswith("= 0"):
        m = line_re.match(line.rstrip())
        if m is None:
            bad.append("strace line not parsed: " + line.strip())
            continue
        ok_execs.append(json.loads("[" + m.group(1) + "]"))
    elif "= -1" in line:
        failed_execs += 1

probe_cut = lambda argv: len(argv) > 32 or any(len(s.encode()) >= 255 for s in argv)
expect_bpf = sorted(json.dumps(a) for a in ok_execs if not probe_cut(a))
expect_cut = sorted(json.dumps([s.encode()[:255].decode("utf-8", "ignore") for s in a[:32]]) for a in ok_execs if probe_cut(a))

rows = json.load(open(procs_path, encoding="utf-8"))["rows"]
bpf_rows = [r for r in rows if r["argv_source"] == "bpf"]
cut_rows = [r for r in rows if r["argv_source"] == "bpf_truncated"]
partial_rows = [r for r in rows if r["argv_source"] == "bpf_partial"]
got_bpf = sorted(json.dumps(json.loads(r["argv"])) for r in bpf_rows)
got_cut = sorted(json.dumps(json.loads(r["argv"])) for r in cut_rows)

print("strace: %d successful execve, %d failed" % (len(ok_execs), failed_execs))
print("table: %d bpf rows, %d bpf_truncated, %d bpf_partial, %d procfs rows, %d none rows" % (
    len(bpf_rows), len(cut_rows), len(partial_rows),
    sum(1 for r in rows if r["argv_source"] == "procfs"), sum(1 for r in rows if r["argv_source"] == "none")))
check(len(bpf_rows) + len(cut_rows) == len(ok_execs), "every successful execve is one image with a bpf argv (%d == %d)" % (len(bpf_rows) + len(cut_rows), len(ok_execs)))
check(got_bpf == expect_bpf, "bpf argv of each complete exec equals strace's argv (%d rows)" % len(got_bpf))
check(got_cut == expect_cut, "truncated argv is the first 32 entries, strings cut to 255 bytes (%d rows)" % len(got_cut))
check(len(partial_rows) == 0, "no unreadable argv")

manifest = json.load(open(run_dir + "/manifest.json", encoding="utf-8"))
block = manifest["processes"] if "processes" in manifest else {}
if "processes" in manifest and isinstance(block, dict) and "bpf" not in block:
    block = manifest.get("processes", {}).get("block", block)
pb = block.get("bpf", {}) if isinstance(block, dict) else {}
total_execs = len(ok_execs) + failed_execs
check(pb.get("execs") == total_execs, "manifest bpf.execs == strace's execve attempts (%s == %d)" % (pb.get("execs"), total_execs))
check(pb.get("matched") == len(ok_execs), "manifest bpf.matched == successful execve (%s == %d)" % (pb.get("matched"), len(ok_execs)))
check(pb.get("unmatched") == failed_execs, "manifest bpf.unmatched == failed execve (%s == %d)" % (pb.get("unmatched"), failed_execs))
check(pb.get("drops") == 0, "no exec record dropped (drops %s)" % pb.get("drops"))

if bad:
    print("FAILED: %d check(s)" % len(bad))
    sys.exit(1)
print("all exec checks pass")
