#!/usr/bin/env python3
"""Judges the chains that out/remote-check printed, from the target's ELF files alone.

A chain is wrong if it is reported exact and
  - a step's frame does not follow a call that can have entered the function of the frame inside it (from the
    disassembly and symbols: direct, indirect, PLT, ifunc or tail call), or
  - the target recorded its own return addresses (--expect) and they are not in the chain, or
  - it does not reach a thread's first function (--outermost).
"""

import argparse, bisect, collections, os, re, struct, subprocess, sys

ROOTS = {"_start", "__clone3", "__clone", "start_thread"}
OBJECTS = {}
TWINS = {}


def run(*cmd):
    return subprocess.run(cmd, capture_output=True, text=True).stdout


def base(name):
    return name.split("@")[0].replace("__GI_", "").replace("__libc_", "")


class Object:
    """Symbols, instructions and load segments of one file. A stripped file takes the first two from its twin."""

    def __init__(self, path, vdso_base=None):
        real = TWINS.get(os.path.realpath(path), path)
        with open(path, "rb") as f:
            data = f.read()
        phoff, phnum = struct.unpack_from("<Q", data, 32)[0], struct.unpack_from("<H", data, 56)[0]
        self.entry = struct.unpack_from("<Q", data, 24)[0]
        self.loads = []
        for i in range(phnum):
            kind, flags, off, vaddr, _, filesz = struct.unpack_from("<IIQQQQ", data, phoff + 56 * i)
            if kind == 1 and flags & 1:
                self.loads.append((off, vaddr, filesz))
        syms = {}
        for dynamic in ((), ("-D",)):
            for line in run("nm", "-n", "--defined-only", *dynamic, real).split("\n"):
                p = line.split()
                if len(p) == 3 and p[1] in "tTwWi" and not p[2].endswith(("_arch_start", "_arch_end")):
                    syms.setdefault(int(p[0], 16), set()).add(base(p[2]))
        self.ins = {}
        for line in run("objdump", "-d", "--no-show-raw-insn", real).split("\n"):
            m = re.match(r"\s+([0-9a-f]+):\s+(.*)", line)
            if m:
                self.ins[int(m[1], 16)] = m[2]
            m = re.match(r"([0-9a-f]+) <(.*)>:", line)
            if m and not m[2].endswith(("_arch_start", "_arch_end")):
                syms.setdefault(int(m[1], 16), set()).add(base(m[2]))
        self.syms = syms
        self.starts = sorted(syms)
        self.order = sorted(self.ins)

    def vaddr(self, offset):
        for off, vaddr, size in self.loads:
            if off & ~0xFFF <= offset < off + size:
                return offset - off + vaddr
        return None

    def func(self, v):
        i = bisect.bisect_right(self.starts, v) - 1
        return self.starts[i] if i >= 0 else 0

    def names(self, start):
        return self.syms.get(start, {"?"})

    def jumps_out(self, start):
        i = bisect.bisect_left(self.order, start)
        j = bisect.bisect_right(self.starts, start)
        end = self.starts[j] if j < len(self.starts) else 1 << 62
        while i < len(self.order) and self.order[i] < end:
            m = re.match(r"j\w+\s+[0-9a-f]+ <([^>+]+)>", self.ins[self.order[i]])
            if m:
                yield base(m[1])
            i += 1

    def restorer(self, v):
        """Whether v is the signal return trampoline (mov $SYS_rt_sigreturn, %rax; syscall)."""
        i = bisect.bisect_left(self.order, v)
        pair = [self.ins[a] for a in self.order[i : i + 2]]
        return len(pair) == 2 and pair[0].startswith("mov") and "$0xf,%rax" in pair[0] and pair[1].startswith("syscall")

    def reaches(self, name, want, depth=3):
        a = next((a for a, n in self.syms.items() if name in n), None)
        if a is None:
            return False
        out = set(self.jumps_out(a))
        return bool(out & want) or depth > 0 and any(self.reaches(x, want, depth - 1) for x in out if x != name)


def load(path):
    if path not in OBJECTS:
        OBJECTS[path] = Object(path)
    return OBJECTS[path]


def place(maps, addr):
    """(path, link address) of a runtime address."""
    for start, end, off, path in maps:
        if start <= addr < end:
            if not path.startswith("/"):
                return path, addr - start
            v = load(path).vaddr(addr - start + off)
            return (path, v) if v is not None else (None, addr)
    return None, addr


def symbol(maps, addr):
    path, v = place(maps, addr)
    if path is None or not path.startswith("/"):
        return path or "?"
    o = load(path)
    return sorted(o.names(o.func(v)), key=len)[0]


def judge(maps, chain):
    """Why a chain cannot be right, or None."""
    interrupted = False
    for k in range(1, len(chain)):
        path, v = place(maps, chain[k])
        ipath, iv = place(maps, chain[k - 1] - (0 if k == 1 or interrupted else 1))
        interrupted = False
        if path == "[vdso]" or ipath is None:
            continue
        if path is None:
            return "frame %d is in no code" % k
        o = load(path)
        if o.restorer(v):
            continue
        inner = load(ipath) if ipath.startswith("/") else None
        if inner and inner.restorer(iv):
            interrupted = True  # frame k is where the signal struck, not a return address
            continue
        i = bisect.bisect_left(o.order, v) - 1
        text = o.ins[o.order[i]].removeprefix("addr32 ") if i >= 0 else ""
        if not text.startswith("call"):
            return "frame %d: no call before it (%s)" % (k, text)
        m = re.match(r"call\s+([0-9a-f]+) <([^>+]+)(\+0x[0-9a-f]+)?>", text)
        # a file without symbols shows only that a call precedes each return address
        if not m or "*" in text.split("<")[0] or inner is None or inner.names(inner.func(iv)) == {".text"}:
            continue
        target, want = base(m[2]), inner.names(inner.func(iv))
        if target in want or o.reaches(target, want):
            continue
        if "@plt" in m[2]:
            plain = {re.sub("_(avx2|avx512|evex|sse2|sse4|erms|generic).*", "", n.lstrip("_")) for n in want}
            if any(p.startswith(target) for p in plain) or ipath != path and reaches_in(ipath, target, want):
                continue
        return "frame %d calls %s but the frame inside is %s" % (k, target, sorted(want))
    return None


def at_root(maps, addr):
    """Whether a return address is in a thread's first function (the program's entry, if it has no symbols)."""
    path, v = place(maps, addr - 1)
    return symbol(maps, addr - 1) in ROOTS or bool(path) and path.startswith("/") and 0 <= v - load(path).entry < 64


def reaches_in(path, target, want):
    return load(path).reaches(target, want)


def parse(text):
    rounds, pid, tail = [], 0, collections.defaultdict(list)
    for line in text.split("\n"):
        word, _, rest = line.partition(" ")
        if word == "ROUND" or word == "M" and not rounds:
            rounds.append({"maps": [], "threads": []})
        if word == "M":
            p = rest.split(None, 5)
            start, end = (int(x, 16) for x in p[0].split("-"))
            rounds[-1]["maps"].append((start, end, int(p[2], 16), p[5] if len(p) > 5 else ""))
        elif word == "T":
            p = rest.split(" ", 4)
            rounds[-1]["threads"].append({"tid": int(p[0]), "state": p[1], "ns": int(p[3]), "why": p[4], "chain": []})
        elif word == "F":
            rounds[-1]["threads"][-1]["chain"] = [int(x) for x in rest.split()]
        elif word in ("PID", "TIME", "STATS", "DEAD", "WHY"):
            tail[word].append(rest)
    return rounds, tail


def main():
    a = argparse.ArgumentParser()
    a.add_argument("--tool", required=True)
    a.add_argument("--name", required=True)
    a.add_argument("--tally", required=True, help="counts are appended here")
    a.add_argument("--expect", help="file the target writes its own chains to; passed to it as its argument")
    a.add_argument("--twin", action="append", default=[], help="STRIPPED=UNSTRIPPED")
    a.add_argument("--in-round", action="append", default=[], help="ROUND:FUNCTION that an exact chain must contain")
    a.add_argument("--min-exact", type=int, default=1, help="exact chains needed in every round")
    a.add_argument("--outermost", action="store_true")
    a.add_argument("--options", default="", help="options of the tool")
    a.add_argument("command", nargs="+")
    args = a.parse_args()
    for t in args.twin:
        s, u = t.split("=")
        TWINS[os.path.realpath(s)] = u
    command = args.command
    if args.expect:
        if os.path.exists(args.expect):
            os.remove(args.expect)
        command = command + [args.expect]
    done = subprocess.run([args.tool, *args.options.split(), *command], capture_output=True, text=True, timeout=120)
    if done.returncode:
        sys.exit("%s: the tool failed: %d %s" % (args.name, done.returncode, done.stderr))
    rounds, tail = parse(done.stdout)

    expected = {}
    if args.expect:
        for line in open(args.expect):
            p = line.split()
            expected[int(p[2])] = (p[0], p[1], [int(x) for x in p[3:]])

    wrong, states, reasons, failed, exact_frames = [], collections.Counter(), collections.Counter(), [], 0
    for n, r in enumerate(rounds):
        exact, names = 0, set()
        for t in r["threads"]:
            states[t["state"]] += 1
            if t["state"] != "exact":
                reasons[t["why"]] += 1
                continue
            exact += 1
            exact_frames += len(t["chain"])
            chain = t["chain"]
            names.update(symbol(r["maps"], x - (i > 0)) for i, x in enumerate(chain))
            why = judge(r["maps"], chain)
            if not why and args.outermost and not at_root(r["maps"], chain[-1]):
                why = "stops at " + symbol(r["maps"], chain[-1] - 1)
            if not why and t["tid"] in expected:
                case, leaf, want = expected[t["tid"]]
                rest = iter(chain)
                if not all(w in rest for w in want):
                    why = "%s: the recorded returns are not in the chain" % case
                elif not any(symbol(r["maps"], x - (i > 0)).startswith(leaf) for i, x in enumerate(chain)):
                    why = "%s: %s is not in the chain" % (case, leaf)
            if why:
                wrong.append((n, t["tid"], why, [symbol(r["maps"], x - (i > 0)) for i, x in enumerate(chain)]))
        if exact < args.min_exact and "--live" not in args.options:
            failed.append("round %d: %d exact chains, %d needed" % (n, exact, args.min_exact))
        for want in args.in_round:
            k, fn = want.split(":")
            if int(k) == n and fn not in names:
                failed.append("round %d: no exact chain through %s" % (n, fn))
    for w in tail["WHY"]:
        count, state, why = w.split(" ", 2)
        states[state] += int(count)
        reasons[why] += int(count)
    if not tail["DEAD"] or not tail["DEAD"][0].startswith("refused"):
        failed.append("reading the dead process was not refused: %s" % tail["DEAD"])
    missing = [expected[t][0] for t in expected if not any(x["tid"] == t for r in rounds for x in r["threads"])]
    if missing:
        failed.append("threads not read: %s" % missing)
    if expected:
        proved = {expected[x["tid"]][0] for r in rounds for x in r["threads"] if x["state"] == "exact" and x["tid"] in expected}
        unproved = sorted({c for c, _, _ in expected.values()} - proved)
        print("  %s: %d of %d recorded cases exact; not exact: %s" % (args.name, len(proved), len(expected), " ".join(unproved) or "none"))

    stats = dict(zip(*[iter(tail["STATS"][0].split())] * 2))
    print("  %s: %s %s, %d frames in exact chains checked, wrong %d" % (args.name, dict(states), " (exact: distinct chains)" if tail["WHY"] else "", exact_frames, len(wrong)))
    for why, c in reasons.most_common():
        print("      %5d %s" % (c, why))
    for t in tail["TIME"]:
        print("      " + t)
    for w in wrong[:5]:
        print("  WRONG round %d thread %d: %s\n      %s" % (w[0], w[1], w[2], " < ".join(w[3])))
    for f in failed:
        print("  FAILED " + f)
    with open(args.tally, "a") as f:
        f.write("reads %s\nwrong %d\n" % (stats["reads"], len(wrong)))
        for k in ("exact", "inexact", "running", "refused"):
            f.write("state %s %s\n" % (stats[k], k))
        for why, c in reasons.items():
            f.write("why %d %s\n" % (c, why))
    sys.exit(1 if wrong or failed else 0)


if __name__ == "__main__":
    main()
