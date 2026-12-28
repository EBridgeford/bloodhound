#!/usr/bin/env python3
# Test oracle: compares names_tool's frames with llvm-symbolizer --inlining for the same addresses.
# usage: compare.py BINARY ADDRESS_FILE OURS_TSV [--min PERCENT] [--show N]
import collections, subprocess, sys


def llvm_frames(binary, addrs):
    cmd = ["llvm-symbolizer", "--obj=" + binary, "--inlining", "--functions=linkage", "--no-demangle", "--verbose"]
    out = subprocess.run(cmd, input="\n".join(addrs) + "\n", capture_output=True, text=True, check=True).stdout
    results, frames, cur = [], [], None
    for line in out.split("\n"):
        if line == "":
            if cur is not None:
                frames.append(cur)
                cur = None
            if frames:
                results.append(frames)
                frames = []
        elif not line.startswith("  "):
            if cur is not None:
                frames.append(cur)
            cur = {"symbol": "" if line == "??" else line, "file": "", "line": 0, "dfile": "", "dline": 0}
        else:
            key, _, value = line.strip().partition(": ")
            field = {"Filename": "file", "Line": "line", "Function start filename": "dfile", "Function start line": "dline"}.get(key)
            if field:
                value = "" if value == "??" else value
                cur[field] = int(value) if field in ("line", "dline") else value
    return results


def our_frames(path, count):
    results = [[] for _ in range(count)]
    with open(path) as f:
        for line in f:
            p = line.rstrip("\n").split("\t")
            if p[1] != "-":
                results[int(p[0])].append({"symbol": p[3], "file": p[4], "line": int(p[5]), "dfile": p[6], "dline": int(p[7])})
    return results


def main():
    binary, addr_file, ours_file = sys.argv[1:4]
    opts = dict(zip(sys.argv[4::2], sys.argv[5::2]))
    addrs = [a for a in open(addr_file).read().split()]
    theirs = llvm_frames(binary, addrs)
    ours = our_frames(ours_file, len(addrs))
    assert len(theirs) == len(addrs), (len(theirs), len(addrs))
    kinds, examples, good, frames, matched = collections.Counter(), {}, 0, 0, collections.Counter()
    quirks = 0
    for addr, a, b in zip(addrs, theirs, ours):
        # llvm prints one frame of unknowns where nothing is known; names_tool prints none.
        if len(a) == 1 and not a[0]["symbol"] and not a[0]["file"]:
            a = []
        frames += len(a)
        bad = []
        if len(a) != len(b):
            bad.append("frame count")
        else:
            for x, y in zip(a, b):
                # Where only the symbol table speaks, llvm takes the file from an STT_FILE symbol (not a path); names_tool
                # says no file there.
                if x["line"] == 0 and x["dline"] == 0 and not x["file"].startswith("/") and not y["file"]:
                    x = dict(x, file="")
                # llvm names no declaring file for gcc's DWARF 5 although llvm-dwarfdump shows one; the line still
                # has to agree.
                if not x["dfile"] and x["dline"] and x["dline"] == y["dline"] and y["dfile"]:
                    quirks += 1
                    x = dict(x, dfile=y["dfile"])
                for field, what in (("symbol", "function"), ("file", "file"), ("line", "line"), ("dfile", "declaring file"), ("dline", "declaring line")):
                    # llvm gives a file with line 0 and no declaration where there is none; "" is our word for unknown.
                    if x[field] != y[field]:
                        bad.append(what)
                    else:
                        matched[what] += 1
        if bad:
            for k in set(bad):
                kinds[k] += 1
                examples.setdefault(k, []).append((addr, a, b))
        else:
            good += 1
    total = len(addrs)
    if quirks:
        print("frames where llvm names no declaring file and names_tool does (same declaring line): %d" % quirks)
    percent = 100.0 * good / total
    print("addresses %d, llvm frames %d, addresses agreeing in every frame and field: %d (%.3f%%)" % (total, frames, good, percent))
    print("fields equal in addresses with equal frame counts: " + ", ".join("%s %d" % kv for kv in sorted(matched.items())))
    for kind, n in kinds.most_common():
        print("differs in %s: %d addresses" % (kind, n))
        for addr, a, b in examples[kind][: int(opts.get("--show", 2))]:
            print("  %s\n    llvm: %s\n    ours: %s" % (addr, brief(a), brief(b)))
    if percent < float(opts.get("--min", 0)):
        sys.exit(1)


def brief(frames):
    return " | ".join("%s %s:%d (decl %s:%d)" % (f["symbol"][-60:], f["file"][-40:], f["line"], f["dfile"][-30:], f["dline"]) for f in frames)


main()
