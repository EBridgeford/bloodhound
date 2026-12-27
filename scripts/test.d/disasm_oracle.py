#!/usr/bin/env python3
# The mnemonic oracle for bloodhound disasm (scripts/test.d/disasm.sh). Reads llvm-objdump's text of a symbol's range
# (-d -M intel --no-show-raw-insn) and the JSON of bloodhound disasm for the same symbol, and compares the mnemonic at
# each address both list. Facts only: it prints the counts and every disagreement, and exits 0.
#   usage: disasm_oracle.py OBJDUMP_TXT DISASM_JSON
import json
import re
import sys

pat = re.compile(r"^\s*([0-9a-f]+):\s+(.*)$")
oracle = {}
with open(sys.argv[1]) as f:
    for ln in f:
        m = pat.match(ln.rstrip("\n"))
        if not m:
            continue
        text = m.group(2).strip()
        toks = text.split()
        oracle[int(m.group(1), 16)] = (toks[0] if toks else "", text)

with open(sys.argv[2]) as f:
    d = json.load(f)

lo, hi = d["addr"], d["end"]
llvm_in_range = [a for a in oracle if lo <= a < hi]
ours = d["insns"]
matched = 0
agree = 0
only_ours = []
disagree = []
for i in ours:
    a = i["addr"]
    if a not in oracle:
        only_ours.append(hex(a))
        continue
    matched += 1
    om, otext = oracle[a]
    mine = i["mnemonic"] if i["decoded"] else "(unknown)"
    if mine == om:
        agree += 1
    else:
        disagree.append({"addr": hex(a), "bytes": i["bytes"], "ours": mine, "llvm": om, "llvm_text": otext})
only_llvm = [hex(a) for a in sorted(llvm_in_range) if a not in set(i["addr"] for i in ours)]
out = {
    "function": d["function"],
    "symbol": d["symbol"],
    "range": [hex(lo), hex(hi)],
    "our_instructions": len(ours),
    "llvm_instructions": len(llvm_in_range),
    "matched_addresses": matched,
    "mnemonic_agree": agree,
    "agreement_pct": (100.0 * agree / matched) if matched else 0.0,
    "agreement_base": "addresses both list (matched_addresses)",
    "only_ours": only_ours[:20],
    "only_llvm": only_llvm[:20],
    "disagreements": disagree,
}
print(json.dumps(out, indent=1))
