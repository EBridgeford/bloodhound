#!/usr/bin/env python3
# The mnemonic oracle for bh_disasm (scripts/test.d/disasm.sh): llvm-objdump's text of a file's .text
# (-d -M intel --no-show-raw-insn) against bh_disasm_tool's lines, at each address the tool lists (function
# ranges only). Prints the counts and some disagreements; exits 1 on a decoded mnemonic that differs from
# llvm's or an address llvm does not list. "(unknown)" (no text here) is counted, not failed.
#   usage: disasm_oracle.py OBJDUMP_TXT TOOL_OUT
import re
import sys

# llvm prints a prefix as the first token; it is part of the mnemonic here ("lock or").
PREFIXES = {"lock", "rep", "repe", "repz", "repne", "repnz", "data16", "addr32", "notrack", "bnd", "xacquire", "xrelease"}
pat = re.compile(r"^\s*([0-9a-f]+):\s+(.*)$")
oracle = {}
with open(sys.argv[1]) as f:
    for ln in f:
        m = pat.match(ln.rstrip("\n"))
        if m:
            toks = m.group(2).split()
            mn = toks[0] if toks else ""
            if mn in PREFIXES and len(toks) > 1:
                mn = mn + " " + toks[1]
            oracle[int(m.group(1), 16)] = (mn, len(toks))
# A prefix printed on a line of its own, its instruction at the next address: one instruction here.
keys = sorted(oracle)
for i, a in enumerate(keys[:-1]):
    mn, n = oracle.get(a, ("", 0))
    if mn in PREFIXES and n == 1:
        oracle[a] = (mn + " " + oracle.pop(keys[i + 1])[0], 2)

total = unknown = lined = 0
bad = []
for ln in open(sys.argv[2]):
    addr, mine, line = ln.rstrip("\n").split("\t")
    a = int(addr, 16)
    total += 1
    lined += line != "0"
    if a not in oracle:
        bad.append(f"{addr}: {mine}: llvm has no instruction here")
    elif mine == "(unknown)":
        unknown += 1
    elif mine != oracle[a][0]:
        bad.append(f"{addr}: ours {mine}, llvm {oracle[a][0]}")
print(f"instructions {total}, no text {unknown}, with a source line {lined}, disagreements {len(bad)}")
for b in bad[:10]:
    print("  " + b)
sys.exit(1 if bad or total == 0 or lined == 0 else 0)
