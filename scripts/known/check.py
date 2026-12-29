#!/usr/bin/env python3
"""Compares what bloodhound reports with what a program with a known answer says about itself.

    check.py NAME...        run NAME under $BLOODHOUND and compare ("all" for every name)
    check.py --truth NAME   no profiler: compare the program's own numbers with perf, strace and time
    check.py --self-test    test this checker against a hand-made stand-in for bloodhound
    check.py --list

One line for each comparison: name, truth, measured, difference, limit, ok or FAIL ("info": no limit).
Exit status 1 when any line is FAIL.
"""

import bisect
import collections
import csv
import io
import json
import os
import re
import resource
import select
import shlex
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BIN = ROOT / "out" / "known"

# Limits, all from docs/profiler-spec.md section 3 (and 7 for the summary's size).
P1 = 0.01       # of a lifetime
P2 = 2.0        # points of share
SUMMARY = 2048  # bytes
ROWS = 10_000_000

failures = 0
passed = 0
judging = True   # False while the gate runs a program whose checks it leaves out
unjudged = []    # the verdicts of those checks
known = []       # the known misses met

# Misses that are known, stay shown and do not fail the gate (docs/profiler-results.md). Any other miss does.
KNOWN = [
    # AMD's precise sampler, in cycle mode, puts the time of one tight chain of multiplies 7 to 11 points from the
    # answer that instruction latency gives.
    re.compile(r"tiny: (tiny_[ab] share among the named|furthest of the 16 multiply lines)"),
]
# Their limits (1 % of a lifetime or of running time, shares of runs under 10 ms) hold only on a quiet machine, and
# shorts misses some there too: the gate runs them and prints how they did, but does not judge them.
LEFT_OUT = ("crowd", "shorts")
# True once bloodhound records who ended a wait (the tables wakes and locks and the last columns of events). Until then
# "gate" and "all" do not run the cases that need it; they still run when named.
WAKES = True
WAKE_CASES = ("wakers", "contend")


def line(name, truth, measured, diff, limit, ok):
    global failures, passed
    verdict = "info" if ok is None else "ok" if ok else "FAIL"
    if ok is not None and not judging:
        unjudged.append(bool(ok))
        verdict += " (not judged)"
    elif verdict == "FAIL" and any(k.match(name) for k in KNOWN):
        known.append(name)
        verdict = "FAIL (known miss)"
    failures += verdict == "FAIL"
    passed += verdict == "ok"
    text = f"{name} | truth {truth} | measured {measured} | diff {diff} | limit {limit} | {verdict}"
    print(text.replace("\n", "\\n"))


def exact(name, truth, measured):
    line(name, truth, measured, "-" if truth == measured else "differs", "exact", truth == measured)


def near(name, truth, measured, limit, unit="ns", judged=True):
    """|measured - truth| <= limit, all three in the same unit. judged=False where the truth is not exact
    enough for the limit: the line is then information."""
    if measured is None:
        return line(name, f"{truth:.0f} {unit}", "NULL", "-", f"{limit:.0f} {unit}", False)
    d = measured - truth
    digits = 2 if unit in ("points", "%") else 0
    line(name, f"{truth:.{digits}f} {unit}", f"{measured:.{digits}f}", f"{d:+.{digits}f}",
         f"{limit:.{digits}f}", abs(d) <= limit if judged else None)


# ---- reading what the profiler says: the only code that knows its output format ----

def parse_rows(text):
    """Rows as dicts from a JSON list of objects, {"columns": [...], "rows": [[...]]}, or CSV."""
    text = text.strip()
    if not text:
        return []
    if text[0] in "[{":
        data = json.loads(text)
        if isinstance(data, list):
            return data
        if left := data.get("left_out") or data.get("omitted") or data.get("truncated"):
            raise RuntimeError(f"the query left rows out: {left}")
        rows = data["rows"]
        return [r if isinstance(r, dict) else dict(zip(data["columns"], r)) for r in rows]

    def value(v):
        if v in ("", "NULL"):
            return None
        for kind in (int, float):
            try:
                return kind(v)
            except ValueError:
                pass
        return v

    return [{k: value(v) for k, v in r.items()} for r in csv.DictReader(io.StringIO(text))]


def bloodhound():
    cmd = os.environ.get("BLOODHOUND")
    if not cmd:
        sys.exit("check.py: set BLOODHOUND to the profiler to check")
    return shlex.split(cmd)


def query(home, table):
    # the LIMIT lifts the cap on rows shown; events past a million need --from/--to, more than these programs make
    p = subprocess.run([*bloodhound(), "query", "--json", f"SELECT * FROM {table} LIMIT {ROWS}"],
                       env={**os.environ, "BLOODHOUND_HOME": str(home)}, capture_output=True, text=True, timeout=120)
    if p.returncode and table == "events":
        # too much for one answer: in slices of time
        rows, at, step = [], 0, 50_000_000
        end = query(home, "(SELECT max(end_ns) AS e FROM threads)")[0]["e"]
        while at <= end:
            rows += query(home, f"events WHERE t_ns>={at} AND t_ns<{at + step}")
            at += step
        return rows
    if p.returncode:
        raise RuntimeError(f"query {table}: exit {p.returncode}: {p.stderr.strip()[:200]}")
    return parse_rows(p.stdout)


class Tables:
    def __init__(self, load):
        self.load, self.seen = load, {}

    def __getitem__(self, name):
        if name not in self.seen:
            self.seen[name] = self.load(name)
        return self.seen[name]

    def run(self):
        rows = self["runs"]
        if len(rows) != 1:
            raise RuntimeError(f"runs has {len(rows)} rows, expected 1")
        return rows[0]

    def function_names(self):
        return {str(r["id"]): r["name"] for r in self["functions"]}


def is_function(name, short):
    """True when a table's function name is the source function `short` (module or crate prefixes allowed)."""
    return bool(re.search(rf"(^|[.:]){re.escape(short)}$", str(name)))


def names_in(text, short):
    return bool(re.search(rf"(?<![A-Za-z0-9_]){re.escape(short)}(?![A-Za-z0-9_])", str(text)))


# ---- running ----

# Without --full a run opens its locks late, or never when it is short, and samples page faults from the start. The
# cases about programs that are over in a second or two, and those that count every fault, run with it; their limits are
# those they had. The default is the case "late".
FULL = ("--full",)

Result = collections.namedtuple("Result", "status stdout stderr truth tables home")


def read_truth(path):
    return [json.loads(x) for x in path.read_text().splitlines()] if path.exists() else []


def exe(name):
    p = BIN / name
    if not p.exists():
        sys.exit(f"check.py: {p} is missing; run scripts/known/build")
    return str(p)


class Workdir:
    def __enter__(self):
        self.path = Path(tempfile.mkdtemp(prefix="known-"))
        self.home, self.truth = self.path / "home", self.path / "truth"
        self.env = {**os.environ, "BLOODHOUND_HOME": str(self.home), "KNOWN_TRUTH": str(self.truth)}
        return self

    def __exit__(self, *_):
        shutil.rmtree(self.path, ignore_errors=True)

    def result(self, status, stdout, stderr):
        home = self.home
        return Result(status, stdout, stderr, read_truth(self.truth), Tables(lambda t: query(home, t)), home)


def profile(w, argv, options=(), preexec=None):
    p = subprocess.run([*bloodhound(), "run", *options, *argv], env=w.env, capture_output=True, text=True,
                       errors="replace", timeout=600, preexec_fn=preexec)
    return w.result(p.returncode, p.stdout, p.stderr)


def guarded(label, check, *args):
    try:
        check(*args)
    except Exception as e:  # a missing table or column is a failed comparison, not a crash of the checker
        line(label, "a comparison", f"{type(e).__name__}: {str(e)[:200]}", "-", "-", False)


# ---- comparisons shared by every program ----

def basics(label, res, status=0, stdout=None):
    exact(f"{label}: exit status (P8)", status, res.status)
    if stdout is not None:
        exact(f"{label}: stdout (P8)", stdout, res.stdout)
    # it starts with the run's ID, after whatever the program itself wrote
    starts = [m.start() for m in re.finditer(r"(?m)^r\d+\s", res.stderr)]
    size = len(res.stderr[starts[-1]:].encode()) if starts else 0
    line(f"{label}: summary size", f"<= {SUMMARY} B", f"{size} B", "-", SUMMARY, 0 < size <= SUMMARY)


def common(label, res):
    """The run is whole, losses and reductions are shown, each thread's time adds up, events are in order."""
    run = res.tables.run()
    exact(f"{label}: run complete", True, bool(run["complete"]))
    lost = run["lost_records"] or 0
    # sampling page faults is said where they are shown (show memory), not in the summary
    reduced = [r for r in res.tables["reductions"] if r["what"] not in ("faults_sampled", *ALLOC_NOTES)]
    line(f"{label}: lost records (P7)", 0, lost, "-", "shown if any", lost == 0 or "lost" in res.stderr)
    if reduced:
        words = ("reduced", "partial", "dropped", "closed", "stopped", "halved", "rate")
        shown = any(x in res.stderr for x in words)
        line(f"{label}: reductions shown (P7)", len(reduced), "in summary" if shown else "not in summary",
             "-", "shown", shown)
    threads = res.tables["threads"]
    worst, at = 0.0, None
    for t in threads:
        life = t["end_ns"] - t["start_ns"]
        gap = abs(t["running_ns"] + t["pushed_off_ns"] + t["blocked_ns"] - life)
        if life > 0 and gap / life >= worst:
            worst, at = gap / life, t["tid"]
    line(f"{label}: worst thread's running+pushed+blocked vs lifetime, {len(threads)} threads (P1)", "0 %",
         f"{100 * worst:.3f} % (tid {at})", "-", f"{100 * P1:.0f} %", bool(threads) and worst <= P1)
    events = res.tables["events"]
    order = [e["t_ns"] for e in events]
    exact(f"{label}: {len(events)} events in time order (P3)", True, order == sorted(order))
    ends, overlaps = {}, 0
    for e in events:
        if is_stop(e):
            overlaps += e["t_ns"] < ends.get(e["thread"], 0)
            ends[e["thread"]] = e["t_ns"] + e["dur_ns"]
    exact(f"{label}: stops of one thread that overlap (P3)", 0, overlaps)


def is_wait(e):
    return e["kind"] == "blocked"


def is_stop(e):
    return e["kind"] in ("blocked", "pushed off CPU")


def shares(label, res, truth_ns, all_ns=None, column="total_share", normalise=True):
    """truth_ns: function -> ns. The functions exclude each other and do their work in an inlined loop, which is a
    function of its own, so it is their totals that hold the time. Shares among the named functions, and (given all_ns, the CPU time of all of
    the program) the named functions' part of program code."""
    names = res.tables.function_names()
    rows = res.tables["cpu"]
    got = {f: 100.0 * sum(r[column] or 0 for r in rows
                          if is_function(names.get(str(r["function"]), r["function"]), f)) for f in truth_ns}
    total_truth, total_got = sum(truth_ns.values()), sum(got.values())
    for f, ns in truth_ns.items():
        if normalise:
            near(f"{label}: {f} share among the named (P2)", 100 * ns / total_truth,
                 100 * got[f] / total_got if total_got else 0.0, P2, "points")
        else:
            near(f"{label}: {f} {column} (P2)", 100 * ns / all_ns, got[f], P2, "points")
    if all_ns and normalise:
        near(f"{label}: named functions' share of program code (P2)", min(100.0, 100 * total_truth / all_ns),
             total_got, P2, "points")


def thread_rows(res):
    return {t["tid"]: t for t in res.tables["threads"]}


def thread_times(label, res, truths, min_life=100e6, judged=True):
    """Each thread's running time against its own CPU clock. Short threads are left to the sums: the program
    cannot measure a thread's start and exit."""
    rows = thread_rows(res)
    long = [t for t in truths if t["life_ns"] >= min_life]
    exact(f"{label}: threads of the program found", len(truths), sum(t["tid"] in rows for t in truths))
    worst = None
    for t in long:
        if t["tid"] in rows:
            d = abs(rows[t["tid"]]["running_ns"] - t["cpu_ns"]) / t["life_ns"]
            if worst is None or d >= worst[0]:
                worst = d, t, rows[t["tid"]]
    if worst:
        _, t, row = worst
        near(f"{label}: worst thread running vs its CPU clock, {len(long)} threads (P1)", t["cpu_ns"],
             row["running_ns"], P1 * t["life_ns"], judged=judged)


def switch_counts(label, res, truths):
    """The kernel's own count of voluntary switches against the waits recorded for the thread."""
    rows = thread_rows(res)
    waits = collections.Counter(e["thread"] for e in res.tables["events"] if is_wait(e))
    for t in truths:
        got = waits[rows[t["tid"]]["id"]] if t["tid"] in rows else 0
        # the kernel counts one more for the first thread: it was held until the profiler was ready
        if t["tid"] == t.get("pid", res.truth[0]["pid"]):
            got += 1
        # the program reads its count before it ends, so thread exit (and for the first thread, the joins
        # and the exit of the process) come after it
        line(f"{label}: tid {t['tid']} waits vs nvcsw (P3)", t["nvcsw"], got, f"{got - t['nvcsw']:+d}",
             "0..+5 (after the program's read)", 0 <= got - t["nvcsw"] <= 5)


def strace_counts(argv):
    with tempfile.TemporaryDirectory() as d:
        out = Path(d) / "strace"
        subprocess.run(["strace", "-f", "-c", "-o", str(out), *argv], check=True, stdout=subprocess.DEVNULL,
                       env={**os.environ, "KNOWN_TRUTH": str(Path(d) / "truth")}, timeout=600)
        counts = {}
        for x in out.read_text().splitlines():
            f = x.split()
            if len(f) >= 5 and f[0][0].isdigit() and f[-1] != "total":
                counts[f[-1]] = int(f[3])
        return counts


def family(counts, *names):
    return sum(counts.get(n, 0) for n in names)


READS = ("read", "pread64", "readv", "preadv", "preadv2")
WRITES = ("write", "pwrite64", "writev", "pwritev", "pwritev2")


# ---- the programs ----

def simple(label, argv, check, options=(), stdout=None):
    with Workdir() as w:
        res = profile(w, argv, options)
        guarded(label, basics, label, res, 0, stdout)
        guarded(label, common, label, res)
        if not res.truth:
            return line(label, "a truth line", "none", "-", "-", False)
        guarded(label, check, res)


def case_split():
    for label, argv in (("split-c 1", ["split-c"]), ("split-c 8", ["split-c", "8"]),
                        ("split-rs 1", ["split-rs"]), ("split-rs 8", ["split-rs", "8"]),
                        ("split-blood 1", ["known-blood", "split"]), ("split-blood 8", ["known-blood", "split", "8"])):
        def check(res, label=label):
            t = res.truth[0]
            shares(label, res, t["funcs"], t["cpu_ns"])
            thread_times(label, res, t["threads"])
        simple(label, [exe(argv[0]), *argv[1:]], check, stdout=None if "blood" in label else "split done\n")


def imul_lines():
    lines, function = {}, None
    for n, text in enumerate((ROOT / "fixtures/known/tiny.S").read_text().splitlines(), 1):
        if m := re.match(r"(tiny_\w+):", text):
            function = m[1]
        if text.strip().startswith("imul"):
            lines[n] = function
    return lines


def case_tiny():
    def check(res):
        t = res.truth[0]
        # by construction: tiny_a has 4 and tiny_b 12 of the 16 chained multiplies (latency, not measured)
        shares("tiny", res, {"tiny_a": 4, "tiny_b": 12})
        wanted = imul_lines()
        samples = collections.Counter()
        for r in res.tables["lines"]:
            if str(r["file"]).endswith("tiny.S"):
                samples[r["line"]] += r["samples"]
        total = sum(samples[n] for n in wanted)
        got = [100 * samples[n] / total if total else 0.0 for n in wanted]
        off = max(got, key=lambda v: abs(v - 100 / 16))
        near(f"tiny: furthest of the 16 multiply lines, share of them (P2)", 100 / 16, off, P2, "points")
        total_instructions = sum(t["instructions"].values())
        line("tiny: instructions, the program's own three functions vs the run's counter", total_instructions,
             res.tables.run()["instructions"], "-", "none in the spec", None)
    simple("tiny", [exe("tiny")], check, stdout="tiny done\n")


def match_stops(stops, events, limit):
    """Pairs each of a thread's bracketed stops with one recorded wait, in order. stops: (from, dur).
    The profiler counts from the run's start, so the offset is the one that pairs the most stops."""
    best, best_error = [], 0
    longest = max(stops, key=lambda s: s[1])
    offsets = [e["t_ns"] - longest[0] for e in events if abs(e["dur_ns"] - longest[1]) <= limit]
    for off in offsets:
        pairs, used = [], 0
        for s in stops:
            # the closest one within the limit: a short stop just before must not take a longer one's place
            near_ones = []
            for i in range(used, len(events)):
                e = events[i]
                dt = e["t_ns"] - off - s[0]
                if dt > limit:
                    break
                if abs(dt) <= limit and abs(e["dur_ns"] - s[1]) <= limit:
                    near_ones.append((abs(dt) + abs(e["dur_ns"] - s[1]), i, dt))
            if near_ones:
                _, i, dt = min(near_ones)
                pairs.append((s, events[i], dt))
                used = i + 1
        error = sum(abs(dt) + abs(e["dur_ns"] - s[1]) for s, e, dt in pairs)
        if len(pairs) > len(best) or (len(pairs) == len(best) and error < best_error):
            best, best_error = pairs, error
    return best


def check_waits(res):
    t = res.truth[0]
    limit = P1 * t["lifetime_ns"]
    places = {str(w["id"]): w["place"] for w in res.tables["waits"]}
    threads = {x["id"]: x["tid"] for x in res.tables["threads"]}
    exact_ones = {str(r["wait"]) for r in res.tables["wait_times"] if r["stack_is"] == "exact"}
    mine = ("nap_long", "nap_short", "lock_long", "lock_short")
    by_tid, events = collections.defaultdict(list), collections.defaultdict(list)
    for tid, place, start, dur in t["stops"]:
        by_tid[tid].append((start, dur, place))
    for e in res.tables["events"]:
        if is_wait(e):
            events[threads[e["thread"]]].append(e)
    for tid, stops in by_tid.items():
        pairs = match_stops(stops, events[tid], limit)
        exact(f"waits: tid {tid} stops found in order with matching times (P3)", len(stops), len(pairs))
        if pairs:
            start = max(abs(dt) for _, _, dt in pairs)
            dur = max(abs(e["dur_ns"] - s[1]) for s, e, _ in pairs)
            line(f"waits: tid {tid} largest difference in start, in length", "0", f"{start:.0f} ns, {dur:.0f} ns",
                 "-", f"{limit:.0f} ns", max(start, dur) <= limit)
            right = sum(names_in(places.get(str(e["wait"]), ""), s[2]) for s, e, _ in pairs)
            # a stop under 5 ms outside a traced call has only the thread's last sample, or none, and is marked so
            unknown = sum(s[1] < 5e6 and str(e["wait"]) not in exact_ones
                          and not names_in(places.get(str(e["wait"]), ""), s[2]) for s, e, _ in pairs)
            wrong = collections.Counter((s[2], places.get(str(e["wait"]), ""), str(e["wait"]) in exact_ones) for s, e, _ in pairs
                                        if not names_in(places.get(str(e["wait"]), ""), s[2]))
            if wrong:
                line(f"waits: tid {tid} stops placed elsewhere: (true, recorded, exact)", "-", dict(wrong), "-", "-", None)
            exact(f"waits: tid {tid} stops with the right place, or short and not marked exact", len(stops), right + unknown)
            line(f"waits: tid {tid} short stops with no exact place", "-", unknown, "-", "-", None)
    for place in mine:
        durs = [d for _, p, _, d in t["stops"] if p == place]
        rows = [r for r in res.tables["wait_times"]
                if names_in(places.get(str(r["wait"]), ""), place)]
        count = sum(r["count"] for r in rows)
        if place == "nap_short" and not rows:
            line(f"waits: {place} (sleeps of 2 ms)", len(durs), "no place recorded", "-", "-", None)
            continue
        if place == "nap_short":
            # Too short to be read from outside: one is placed only when the thread's last sample happened to be in
            # nap_short, so some of them are here, never more than there were, and never marked exact.
            some = sum(r["count"] for r in rows)
            line(f"waits: {place} placed by the last sample, at most all", len(durs), some, "-", "-", some <= len(durs))
            exact(f"waits: {place} marked exact", 0, sum(r["count"] for r in rows if r["stack_is"] == "exact"))
            continue
        exact(f"waits: {place} count", len(durs), count)
        near(f"waits: {place} total (P1, 1 % of lifetime)", sum(durs), sum(r["total_ns"] for r in rows), limit)
        ids = {str(r["wait"]) for r in rows}
        lengths = sum(r["count"] for r in res.tables["wait_lengths"] if str(r["wait"]) in ids)
        exact(f"waits: {place} count over all lengths", count, lengths)
        line(f"waits: {place} stack is", "-", ",".join(sorted({str(r["stack_is"]) for r in rows})) or "none",
             "-", "-", None)
    switch_counts("waits", res, t["threads"])
    thread_times("waits", res, t["threads"])


def case_waits():
    simple("waits", [exe("waits")], check_waits, FULL, stdout="waits done\n")


def check_crowd(res):
    t = res.truth[0]
    thread_times("crowd", res, t["threads"])
    rows = thread_rows(res)
    queued, blocked = [], []
    for x in t["threads"]:
        r = rows[x["tid"]]
        # the program's life starts before the thread does, so it includes the wait for a first CPU
        # not judged when its creator lost the CPU while creating it: that time is in the truth and not the thread's
        if not x.get("unsure"):
            queued.append((abs(r["pushed_off_ns"] - (x["life_ns"] - x["cpu_ns"])) / x["life_ns"], x, r))
        blocked.append((r["blocked_ns"] / x["life_ns"], x, r))
    _, x, r = max(queued, key=lambda q: q[0])
    near("crowd: worst thread waiting for a CPU vs life - CPU (P1)", x["life_ns"] - x["cpu_ns"],
         r["pushed_off_ns"], P1 * x["life_ns"])
    _, x, r = max(blocked, key=lambda q: q[0])
    near("crowd: most blocked thread, not queued time (P1)", 0, r["blocked_ns"], P1 * x["life_ns"])


def case_crowd():
    simple("crowd", [exe("crowd")], check_crowd, stdout="crowd done\n")


def case_pingpong():
    argv = [exe("pingpong"), "20000"]
    counts = strace_counts(argv)

    def check(res):
        t = res.truth[0]
        switch_counts("pingpong", res, t["threads"])
        # a thread's CPU clock includes part of each of its ~20000 switches, which switch records do not
        thread_times("pingpong", res, t["threads"], judged=False)
        run = res.tables.run()
        reads("pingpong", counts, run)
        exact("pingpong: write calls (strace)", family(counts, *WRITES), run["write_calls"])
        line("pingpong: futex traced share of the run", "-", run["futex_traced"], "-", "-", None)
    simple("pingpong", argv, check, stdout="pingpong 20000 done\n")


def case_memory():
    def check(res):
        t = res.truth[0]
        shares("memory", res, t["funcs"])
        misses = res.tables.run()["cache_misses"]
        line("memory: cache misses recorded", "not NULL", misses, "-", "-", misses is not None and misses > 0)
    simple("memory", [exe("memory")], check, stdout="memory done\n")


def check_recurse(label):
    def check(res):
        t = res.truth[0]
        shares(label, res, t["funcs"], t["cpu_ns"])
        shares(label, res, t["under"], t["cpu_ns"], column="total_share", normalise=False)
        names = res.tables.function_names()
        over = [r for r in res.tables["cpu"] if (r["total_ns"] or 0) < (r["self_ns"] or 0)]
        exact(f"{label}: functions with total below self", [], [names.get(str(r["function"])) for r in over])
        for f in ("down", "even_step"):
            most = max((sum(is_function(p, f) for p in str(r["path"]).split(" > ")) for r in res.tables["stacks"]),
                       default=0)
            # folded by call site: once for the call from outside, once for its own call of itself
            line(f"{label}: most times {f} appears on one folded path", "<= 2", most, "-", "2", 1 <= most <= 2)
    return check


def case_recurse():
    simple("recurse", [exe("recurse")], check_recurse("recurse"), stdout="recurse done\n")
    simple("recurse-blood", [exe("known-blood"), "recurse"], check_recurse("recurse-blood"))


def case_shorts():
    def threads(res):
        t = res.truth[0]
        run = res.tables.run()
        exact("shorts: threads", t["count"] + 1, run["threads"])
        exact("shorts: threads under 10 ms", t["short_n"], run["short_threads"])
        # process CPU clock minus the first thread is all the others, start and exit included
        others = t["cpu_ns"] - t["main_ns"]
        overhead = max(0, others - t["own_ns"]) / t["count"]
        short = t["short_own_ns"] + overhead * t["short_n"]
        near("shorts: CPU time of threads under 10 ms (1 %)", short, run["short_threads_ns"], P1 * short)
        near("shorts: running time of the run (1 %)", t["cpu_ns"], run["running_ns"], P1 * t["cpu_ns"])
        line("shorts: samples in threads under 10 ms", "-", run["short_threads_samples"], "-", "-", None)
        shares("shorts", res, t["funcs"])

    def procs(res):
        t = res.truth[0]
        run = res.tables.run()
        exact("shorts-procs: processes", t["count"] + 1, run["processes"])
        exact("shorts-procs: process rows", t["count"] + 1, len(res.tables["processes"]))
        cpu = t["children_ns"] + t["cpu_ns"]
        near("shorts-procs: running time of the run vs wait4 (1 %)", cpu, run["running_ns"], P1 * cpu)
        shares("shorts-procs", res, {"short_a": 7, "short_b": 3})  # by construction, not measured

    simple("shorts threads", [exe("shorts"), "threads", "2000"], threads, stdout="shorts done\n")
    simple("shorts procs", [exe("shorts"), "procs", "1000"], procs, stdout="shorts done\n")


def reads(label, counts, run):
    # /proc/PID/io also counts the reads the kernel makes itself in execve (5 here): not system calls
    got, traced = run["read_calls"], family(counts, *READS)
    line(f"{label}: read calls vs strace", traced, got, f"{got - traced:+d}", "0..+10 (execve's own)",
         0 <= got - traced <= 10)


def check_io(n, counts):
    def check(res):
        t = res.truth[0]
        run = res.tables.run()
        own_line = len(json.dumps(t, separators=(",", ":"))) + 1
        # /proc/self/io counts, plus the truth line written after they were read
        exact("io: read calls (/proc/self/io)", t["syscr"], run["read_calls"])
        reads("io", counts, run)
        exact("io: read bytes", t["rchar"], run["read_bytes"])
        exact("io: write calls (/proc/self/io)", t["syscw"] + 1, run["write_calls"])
        exact("io: write calls (strace)", family(counts, *WRITES), run["write_calls"])
        exact("io: write bytes", t["wchar"] + own_line, run["write_bytes"])
        line("io: other calls without --calls", "not recorded", len(res.tables["calls"]), "-", "-", None)
    return check


def check_calls(n):
    numbers = {"read": 0, "write": 1, "openat": 257, "stat": 262, "getpid": 39}
    where = {"read": "do_reads", "write": "do_writes", "openat": "do_opens", "stat": "do_stats",
             "getpid": "do_getpids"}
    aliases = {"stat": ("stat", "newfstatat", "fstatat", "statx")}

    def check(res):
        names = res.tables.function_names()
        for call, function in where.items():
            rows = [r for r in res.tables["calls"]
                    if (str(r["call"]) in aliases.get(call, (call,)) or r["call"] == numbers[call])
                    and is_function(names.get(str(r["function"]), r["function"]), function)]
            if call == "getpid":
                # not one of the calls --calls traces, so its absence is what the summary must state
                line(f"io --calls: {call} in {function}", n, sum(r["count"] for r in rows), "-", "not in the set", None)
                line("io --calls: calls outside the set named as not recorded", "named", "-", "-", "-",
                     "outside the traced set" in res.stderr)
                continue
            exact(f"io --calls: {call} in {function}", n, sum(r["count"] for r in rows))
            exact(f"io --calls: {call} counted", ["exact"], sorted({str(r["counted"]) for r in rows}))
    return check


def case_io():
    n = 100000
    argv = [exe("io"), str(n)]
    counts = strace_counts(argv)
    for call, got in (("openat", family(counts, "openat", "open")),
                      ("getpid", family(counts, "getpid"))):
        line(f"io: the program's {call} count against strace", n, got, f"{got - n:+d}", "0..+50 (loader)",
             0 <= got - n <= 50)
    simple("io", argv, check_io(n, counts), stdout="io done\n")
    simple("io --calls", argv, check_calls(n), options=("--calls",), stdout="io done\n")


def case_nofp():
    def full(label):
        def check(res):
            t = res.truth[0]
            shares(label, res, t["funcs"], t["cpu_ns"])
            shares(label, res, t["under"], t["cpu_ns"], column="total_share", normalise=False)
        return check

    def noline(res):
        t = res.truth[0]
        shares("noline", res, t["funcs"], t["cpu_ns"])
        names = res.tables.function_names()
        rows = [r for r in res.tables["lines"]
                if any(is_function(names.get(str(r["function"]), r["function"]), f) for f in t["funcs"])
                and r["line"]]
        exact("noline: line rows for functions without line information", 0, len(rows))

    def stripped(res):
        t = res.truth[0]
        names = res.tables.function_names()
        named = sorted({n for n in names.values() for f in t["funcs"] if is_function(n, f)})
        exact("stripped: names invented for a program without symbols", [], named)
        own = {str(f["id"]) for f in res.tables["functions"] if str(f["module"]).endswith("stripped")}
        rows = [r for r in res.tables["cpu"] if str(r["function"]) in own]
        near("stripped: share of program code in the program's file (P2)", 100.0,
             100.0 * sum(r["self_share"] or 0 for r in rows), P2, "points")

    simple("nofp", [exe("nofp")], full("nofp"), stdout="nofp done\n")
    simple("noline", [exe("noline")], noline, stdout="nofp done\n")
    simple("stripped", [exe("stripped")], stripped, stdout="nofp done\n")


def check_tree(res):
    rows = res.tables["processes"]
    exact("tree: processes", len(res.truth), len(rows))
    exact("tree: processes in runs", len(res.truth), res.tables.run()["processes"])
    by_pid = {r["pid"]: r for r in rows}
    by_id = {str(r["id"]): r["pid"] for r in rows}
    for t in sorted(res.truth, key=lambda x: x["pid"]):
        r = by_pid.get(t["pid"])
        label = f"tree: {t['role']} pid {t['pid']}"
        if not r:
            line(label, "a row", "none", "-", "-", False)
            continue
        if t["role"] != "root":
            exact(f"{label} parent", t["ppid"], by_id.get(str(r["parent"]), r["parent"]))
        life = r["end_ns"] - r["start_ns"]
        near(f"{label} running vs its CPU clock (P1)", t["cpu_ns"], r["running_ns"], P1 * life)


def case_tree():
    simple("tree", [exe("tree")], check_tree, stdout="tree done\n")


def case_calls_more():
    for build in ("base", "often", "slow"):
        def check(res, build=build):
            t = res.truth[0]
            shares(f"calls-{build}", res, t["funcs"], t["cpu_ns"])
            line(f"calls-{build}: calls of target (not among the facts recorded)", t["calls"], "-", "-", "-", None)
        simple(f"calls-{build}", [exe(f"calls-{build}")], check, stdout="calls_more done\n")


# ---- who ended a wait (docs/profiler-design.md): wakers.c, its Rust and Blood twins, and contend.c ----

# The waits each program makes by construction, by phase. None: as many as happened to sleep (contend's hot phases).
WAKE_COUNTS = {
    "wakers": {"mx_static": 6, "mx_box": 6, "mx_heap": 6, "cv_signal": 5, "cv_broadcast": 15, "barrier": 15,
               "sem_ring": 16, "join": 4, "timeout": 8, "pshared": 10, "wait_pid": 4, "wait_any": 3, "eintr": 4},
    "wakers-rs": {"r_mutex": 6, "r_condvar": 5, "r_mpsc": 5, "r_join": 3, "r_scope": 3},
    "wakers-blood": {"blood_lock": 5, "blood_channel": 5, "blood_join": 3},
    "contend": {"anchor": 1, "hot1": None, "hot3": None},
}
# Phases with several wakers in flight: "one of several" and the like are allowed there, a wrong answer is not.
MANY_WAKERS = ("hot1", "hot3")
UNANSWERED = ("one of several", "not traced", "not seen")
WOKEN = ("thread", "thread exit", "child exit")
WAKE_MARGIN = 100_000  # ns, for the program's clock reads against the profiler's times


def none(v):
    return v in (None, "", 0)


def clock_offset(waits, events):
    """The profiler's times are the program's monotonic clock less one number. Each pairing of a wait with an event
    of its thread bounds that number (the event lies inside the two clock reads around the call); it is where the
    most bounds overlap. events: tid -> [(start, end, event)] in order."""
    def best(bounds):
        if not bounds:
            return None
        edges = sorted([(lo, -1) for lo, _ in bounds] + [(hi, 1) for _, hi in bounds])
        depth, most, span = 0, 0, None
        for i, (at, kind) in enumerate(edges):
            depth -= kind
            if depth > most:
                most, span = depth, (at, edges[i + 1][0])
        return (span[0] + span[1]) // 2

    def bounds(some, near_to=None):
        out = []
        for w in some:
            mine = events.get(w["tid"], [])
            starts = [e[0] for e in mine]
            a, b = 0, len(mine)
            if near_to is not None:
                a = bisect.bisect_left(starts, w["from"] - near_to - 1_000_000)
                b = bisect.bisect_right(starts, w["to"] - near_to + 1_000_000)
            for start, end, _ in mine[a:b]:
                lo, hi = end - w["to"], start - w["from"]
                # here lo and hi bound start_on_profiler - start_on_program
                # the waits of milliseconds sleep for most of them: a shorter event of the thread near one is another's,
                # and would fit at many offsets
                length = w["to"] - w["from"]
                if lo <= hi and (end - start >= length // 2 or (near_to is not None and length < 3_000_000)):
                    out.append((lo, hi))
        return out

    long_ones = [w for w in waits if w["to"] - w["from"] >= 3_000_000][:200]
    first = best(bounds(long_ones))
    if first is None:
        return None
    # many short waits pin it far closer than a few long ones
    sample = waits[::max(1, len(waits) // 3000)]
    second = best(bounds(sample, near_to=-first))
    return first if second is None else second


def match_waits(res, waits, timed=None):
    """(offset to add to the program's clock, one event or None for each wait, waits whose events have no `how`)."""
    tids = {x["id"]: x["tid"] for x in res.tables["threads"]}
    word_of = {str(r["id"]): int(r["address"], 16) for r in res.tables["locks"]}
    events = collections.defaultdict(list)
    for e in res.tables["events"]:
        if is_wait(e):
            events[tids[e["thread"]]].append((e["t_ns"], e["t_ns"] + e["dur_ns"], e))
    off = clock_offset(timed or waits, events)
    found = [None] * len(waits)
    bare = set()
    if off is None:
        return 0, found, bare
    by_tid = collections.defaultdict(list)
    for i, w in enumerate(waits):
        by_tid[w["tid"]].append((w["from"] + off, w["to"] + off, i))
    for tid, brackets in by_tid.items():
        brackets.sort()
        starts = [b[0] for b in brackets]
        for start, end, e in events.get(tid, []):
            at = bisect.bisect_right(starts, end)
            over = [(min(end, hi) - max(start, lo), i, lo, hi) for lo, hi, i in brackets[max(0, at - 3):at]]
            if not over:
                continue
            _, i, lo, hi = max(over)
            if start < lo - WAKE_MARGIN or end > hi + WAKE_MARGIN:
                continue
            # the call's own sleep is the first on the word it names; a later one in the same bracket is another (a lock
            # taken back), and so is a short one on another word before it (a lock taken on the way in)
            def on_word(x):
                return word_of.get(str(x["lock"])) == waits[i].get("addr")
            if e["how"] is None:
                bare.add(i)
            elif found[i] is None or (on_word(e) and not on_word(found[i])):
                found[i] = e
    return off, found, bare - {i for i, e in enumerate(found) if e is not None}


def grade_wait(res, w, e, off, names, tids):
    """What is wrong with the event of one wait: a list of (kind, detail)."""
    bad = []
    how, by = e["how"], e["woken_by"]
    if not none(by) and tids.get(str(by)) != w["waker"]:
        bad.append(("thread", f"woken_by {tids.get(str(by), by)}, truth {w['waker'] or 'none'}"))
    if how in UNANSWERED:
        if not none(by):
            bad.append(("how", f"{how} with a waker"))
        return bad
    if how != w["how"]:
        bad.append(("how", f"{how}, truth {w['how']}"))
    elif how not in WOKEN:
        if not (none(by) and none(e["woken_at"]) and none(e["waker_function"])):
            bad.append(("how", f"{how} with a waker"))
    else:
        if none(by):
            bad.append(("thread", f"no woken_by, truth {w['waker']}"))
        at = e["woken_at"]
        if at is None or not w["wfrom"] + off - WAKE_MARGIN <= at <= w["wto"] + off + WAKE_MARGIN:
            late = "none" if at is None else f"{at - off - w['wfrom']:+d} ns from the call's start"
            bad.append(("woken_at", f"{late}, call took {w['wto'] - w['wfrom']} ns"))
        if "fn" in w:
            got = names.get(str(e["waker_function"]), e["waker_function"])
            if not is_function(got, w["fn"]):
                bad.append(("waker_function", f"{got}, truth {w['fn']}"))
    return bad


def check_locks(label, res, matched):
    """One lock for each word waited on, with its name and address. matched: (wait, event) with a futex word."""
    ids = collections.defaultdict(set)
    named = {}
    for w, e in matched:
        key = (w["pid"], w["addr"])
        ids[key].add(None if none(e["lock"]) else str(e["lock"]))
        if "name" in w:
            named[key] = w["name"]
    split = [(hex(k[1]), sorted(map(str, v))) for k, v in ids.items() if len(v) != 1 or None in v]
    exact(f"{label}: words whose waits have no one lock, of {len(ids)}", [], split[:3])
    one = [next(iter(v)) for v in ids.values() if len(v) == 1]
    exact(f"{label}: locks that stand for two words", [], sorted({x for x in one if x and one.count(x) > 1})[:3])
    rows = {str(r["id"]): r for r in res.tables["locks"]}
    pids = {str(p["id"]): p["pid"] for p in res.tables["processes"]}
    wrong_name, wrong_place = [], []
    for key, got in ids.items():
        row = rows.get(next(iter(got)) or "")
        if len(got) != 1 or row is None:
            continue
        address = row["address"]
        address = int(address, 0) if isinstance(address, str) else address
        if address != key[1] or pids.get(str(row["process"])) != key[0]:
            wrong_place.append((hex(key[1]), key[0], address, pids.get(str(row["process"]))))
        if key not in named:
            continue
        want, have = named[key], row["name"]
        if want is None:
            if not none(have):
                wrong_name.append(("no name", have))
            continue
        m = re.fullmatch(r"(.*?)(?:\+(0x[0-9a-fA-F]+|\d+))?", str(have))
        if none(have) or not names_in(m[1], want[0]) or int(m[2] or "0", 0) != want[1]:
            wrong_name.append((f"{want[0]}+{want[1]}", have))
    exact(f"{label}: locks with another address or process", [], wrong_place[:3])
    exact(f"{label}: locks named wrongly, of {len(named)} graded (truth, table)", [], wrong_name[:4])


def check_wake_tables(label, res):
    """The tables wakes and locks against the events they sum."""
    names = res.tables.function_names()
    events = res.tables["events"]
    ends = [e for e in events if e["how"] is not None]
    dropped = any(r["what"] in ("events_dropped", "events_stopped") for r in res.tables["reductions"])

    def key(wait, how, function, lock):
        function = None if none(function) else names.get(str(function), function)
        return str(wait), how, function, None if none(lock) else str(lock)

    from_events, from_table = {}, {}
    for e in ends:
        n = from_events.setdefault(key(e["wait"], e["how"], e["waker_function"], e["lock"]), [0, 0, 0])
        n[0], n[1], n[2] = n[0] + 1, n[1] + e["dur_ns"], max(n[2], e["dur_ns"])
    for r in res.tables["wakes"]:
        n = from_table.setdefault(key(r["wait"], r["how"], r["function"], r["lock"]), [0, 0, 0])
        n[0], n[1], n[2] = n[0] + r["count"], n[1] + r["total_ns"], max(n[2], r["max_ns"])
    if dropped:  # the table counts the events no longer kept
        off = [k for k, n in from_events.items() if k not in from_table or from_table[k][0] < n[0]]
    else:
        off = [k for k in from_events.keys() | from_table.keys() if from_events.get(k) != from_table.get(k)]
    exact(f"{label}: rows of wakes that do not sum the events (wait, how, function, lock)", [], sorted(map(str, off))[:3])
    waits = collections.Counter()
    for r in res.tables["wait_times"]:
        waits[str(r["wait"])] += r["count"]
    woken = collections.Counter()
    for r in res.tables["wakes"]:
        woken[str(r["wait"])] += r["count"]
    exact(f"{label}: waits with more in wakes than in wait_times", [],
          sorted((w, n, waits[w]) for w, n in woken.items() if n > waits[w])[:3])
    exact(f"{label}: rows of wakes with a function but no waker", 0,
          sum(r["how"] not in WOKEN and not none(r["function"]) for r in res.tables["wakes"]))
    exact(f"{label}: events with a waker's fields where how names no waker", 0,
          sum(e["how"] not in WOKEN and not (none(e["woken_by"]) and none(e["woken_at"]) and none(e["waker_function"]))
              for e in events))
    locks = {str(r["id"]): r for r in res.tables["locks"]}
    used = collections.defaultdict(lambda: [0, 0])
    for e in ends:
        if not none(e["lock"]):
            used[str(e["lock"])][0] += 1
            used[str(e["lock"])][1] += e["dur_ns"]
    refs = used.keys() | {str(r["lock"]) for r in res.tables["wakes"] if not none(r["lock"])}
    exact(f"{label}: locks referred to and not in locks", [], sorted(refs - locks.keys())[:3])
    if not dropped:
        off = [(i, used[i], (r["waits"], r["total_ns"])) for i, r in locks.items()
               if tuple(used[i]) != (r["waits"], r["total_ns"])]
        exact(f"{label}: locks whose waits and total_ns are not those of their events", [], off[:3])


def check_wakes(label, res, counts):
    truth = res.truth[0]
    waits = truth["waits"]
    by_phase = collections.defaultdict(list)
    for i, w in enumerate(waits):
        by_phase[w["phase"]].append(i)
    # a phase of MANY_WAKERS has no wait when its threads never overlapped, as when starting one takes long
    exact(f"{label}: phases of the truth", sorted(p for p in counts if counts[p] is not None or p in by_phase),
          sorted(by_phase))
    # Calls made as fast as contend makes them are traced in windows (the cost limit). A wait whose call was not seen
    # has an event and no `how`: those phases are then not asked for every wait, only for no wrong one.
    windowed = any(r["what"] == "futex_partial" for r in res.tables["reductions"])
    off, found, bare = match_waits(res, waits)
    names = res.tables.function_names()
    tids = {str(x["id"]): x["tid"] for x in res.tables["threads"]}
    futex = []
    for phase, mine in by_phase.items():
        at = f"{label}: {phase}"
        if counts.get(phase) is not None:
            exact(f"{at} waits in the truth", counts[phase], len(mine))
        many = phase in MANY_WAKERS
        seen = [i for i in mine if found[i] is not None]
        if many:
            # a thread woken before it left the CPU has no wait
            line(f"{at} waits with an event", len(mine), len(seen), "-", "at least one",
                 None if windowed and not seen else bool(seen))
        else:
            exact(f"{at} waits with an event", len(mine), len(seen))
        if many and windowed:
            line(f"{at} waits blocked with no `how` (tracing in windows)", "-", sum(i in bare for i in mine), "-", "-", None)
        else:
            exact(f"{at} waits blocked with no `how`", 0, sum(i in bare for i in mine))
        bad = collections.defaultdict(list)
        unanswered = collections.Counter()
        for i in seen:
            w, e = waits[i], found[i]
            for kind, detail in grade_wait(res, w, e, off, names, tids):
                bad[kind].append(detail)
            if e["how"] in UNANSWERED:
                unanswered[e["how"]] += 1
            if w["addr"] and w["how"] in ("thread", "signal"):
                futex.append((w, e))
            elif w["how"] == "child exit" and not none(e["lock"]):
                bad["lock"].append(f"a child's wait with lock {e['lock']}")
        for kind, what in (("thread", "wrong or missing thread"), ("how", "wrong how"),
                           ("woken_at", "woken_at outside the waker's call"), ("waker_function", "wrong waker_function"),
                           ("lock", "lock where there is none")):
            if kind != "lock" or bad[kind]:
                line(f"{at} {what}", 0, len(bad[kind]), "; ".join(bad[kind][:2]) or "-", "0", not bad[kind])
        total = sum(unanswered.values())
        if many:
            share = 100 * (len(seen) - total) / len(seen) if seen else 0.0
            line(f"{at} share answered", "-", f"{share:.1f} % of {len(seen)}", dict(unanswered) or "-", "-", None)
        else:
            line(f"{at} unanswered", 0, total, dict(unanswered) or "-", "0", total == 0)
    check_locks(label, res, futex)
    check_wake_tables(label, res)


def wake_case(program):
    def check(res):
        check_wakes(program, res, WAKE_COUNTS[program])
    simple(program, [exe(program)], check, FULL,
           stdout="contend done\n" if program == "contend" else "wakers done\n")


def case_wakers():
    for program in ("wakers", "wakers-rs", "wakers-blood"):
        wake_case(program)


def case_contend():
    wake_case("contend")


# ---- the chain of waits that leads to the end of the main thread ----
# A boundary is graded against the two clock reads around the call that hands on, which holds however busy the machine
# is. Times of whole calls and functions also hold what the kernel ran in between, a few time slices when it is busy.
CHAIN_SLACK = 100_000       # ns, for the clock reads against the profiler's times
CHAIN_MARGIN = 25_000_000   # ns
CHAIN_STATES = ("running_ns", "pushed_off_ns", "waking_ns", "timer_ns", "unknown_ns")


def show(home, *args):
    p = subprocess.run([*bloodhound(), "show", *args], env={**os.environ, "BLOODHOUND_HOME": str(home)},
                       capture_output=True, text=True, timeout=120)
    if p.returncode:
        raise RuntimeError(f"show {' '.join(args)}: exit {p.returncode}: {p.stderr.strip()[:200]}")
    return p.stdout


def check_chain(label, res):
    truth = res.truth[0]
    text = show(res.home, "chain")
    c = json.loads(show(res.home, "chain", "--json"))
    pieces, length = c["pieces"], c["to_ns"] - c["from_ns"]
    exact(f"{label}: pieces left out", 0, c["pieces_left_out"])
    exact(f"{label}: the states add up to the length, ns", length, sum(c[k] for k in CHAIN_STATES))
    edges = [c["from_ns"], *(p["to_ns"] for p in pieces)]
    exact(f"{label}: {len(pieces)} pieces cover the range once, in order", [],
          [(a, p["from_ns"]) for a, p in zip(edges, pieces) if a != p["from_ns"]][:3])
    line(f"{label}: text size", "<= 3000 B", f"{len(text.encode())} B", "-", 3000, len(text.encode()) <= 3000)

    tids = {str(t["id"]): t["tid"] for t in res.tables["threads"]}
    got = []
    for p in pieces:
        tid = tids[p["thread"]]
        if got and got[-1][0] == tid:
            got[-1][2] = p["to_ns"]
        else:
            got.append([tid, p["from_ns"], p["to_ns"]])
    want = truth["segments"]
    exact(f"{label}: threads of the chain in order", [s["tid"] for s in want], [g[0] for g in got])
    exact(f"{label}: threads on the chain that nothing waited for", [],
          sorted(set(truth["never"]) & {g[0] for g in got}))
    if [s["tid"] for s in want] != [g[0] for g in got]:
        print(text)
        return
    # A boundary lies between the program's two clock reads around the call or exit that hands on. One offset between
    # the program's clock and the run's must hold for all of them.
    ends = [(s["end"], g[2]) for s, g in zip(want, got)]
    least = max(before - at for (before, _), at in ends)
    most = min(after - at for (_, after), at in ends if after)
    line(f"{label}: boundaries outside their calls' clock reads", "0", f"{max(0, least - most) / 1e3:.1f} us", "-",
         f"{CHAIN_SLACK / 1e3:.0f} us", least - most <= CHAIN_SLACK)
    width = max(after - before for (before, after), _ in ends if after)
    line(f"{label}: widest pair of clock reads", "-", f"{width / 1e6:.3f} ms", "-", "-", None)

    def stayed(kind):
        return [p for p in pieces if p["kind"] == kind]

    def longest(kind):
        return max(stayed(kind), key=lambda p: p["to_ns"] - p["from_ns"], default=None)

    def held(what, truth_, kind):
        """The longest piece of `kind` lies inside the program's two reads around the call, and is nearly all of it."""
        p, call = longest(kind), truth_["to"] - truth_["from"]
        if p is None:
            return line(f"{label}: {what}", f"{call} ns", "no piece", "-", "-", False)
        # by how much no offset that the boundaries allow puts the piece inside
        over = max(max(least, truth_["from"] - p["from_ns"]) - min(most, truth_["to"] - p["to_ns"]), 0)
        near(f"{label}: {what}, outside its call", 0, over, CHAIN_SLACK)
        near(f"{label}: {what}, length", call, p["to_ns"] - p["from_ns"], CHAIN_MARGIN)

    held("the sleep, as a timer", truth["timer"], "timer")
    unknown = sum(p["to_ns"] - p["from_ns"] for p in stayed("not known"))
    if gap := truth["gap"]:
        held("the pipe read, not known who ended it", gap, "not known")
        near(f"{label}: all that is not known", gap["to"] - gap["from"], unknown, CHAIN_MARGIN)
        line(f"{label}: the gap in the text", "named", "read" if " read " in text else "not named", "-", "-",
             "not known who ended the wait, so the chain stays" in text)
    else:
        near(f"{label}: all that is not known", 0, unknown, CHAIN_MARGIN)

    listed = {f["name"]: f["ns"] for f in c["functions"]}
    for short, cpu in truth["functions"].items():
        mine = [ns for name, ns in listed.items() if is_function(name, short)]
        near(f"{label}: {short} running on the chain", cpu, sum(mine), max(CHAIN_MARGIN, cpu // 5))
    exact(f"{label}: functions of threads not on the chain", [],
          [f for f in truth["not_on_chain"] if any(is_function(n, f) for n in listed)])


def check_held(label, res):
    """Every sleep and every long lock wait has its call, and so has the chain of waits."""
    truth = res.truth[0]
    tids = {str(t["id"]): t["tid"] for t in res.tables["threads"]}
    calls = {w["id"]: w["call"] for w in res.tables["waits"]}
    waits = [(tids[e["thread"]], calls.get(e["wait"]), e["dur_ns"]) for e in res.tables["events"] if is_wait(e)]
    # a wait under 6 ms may be over before the recorder looks
    long = [w for w in waits if w[2] >= 6e6]
    exact(f"{label}: waits of 6 ms or more with no call named", 0, sum(c in (None, "") for _, c, _ in long))

    def compare(what, spans, call):
        mine = {s["tid"] for s in spans}
        want = [s["ns"] for s in spans if s["ns"] >= 6e6]
        got = [ns for tid, c, ns in long if tid in mine and c == call]
        exact(f"{label}: {what}, waits in {call}", len(want), len(got))
        near(f"{label}: {what}, total", sum(want), sum(got), max(CHAIN_MARGIN, sum(want) // 20))

    compare("sleeps under the lock", truth["sleeps"], "clock_nanosleep")
    compare("waits for the lock", truth["locks"], "futex")
    c = json.loads(show(res.home, "chain", "--json"))
    # which of several exits ended the join of the sleeper is not always known: the chain then stays on the main
    # thread's join, whose call is named
    # Judged against the time asleep: the chain also holds the program's start-up.
    asleep = sum(s["ns"] for s in truth["sleeps"]) + truth["last_sleep_ns"]
    named = sum(u["ns"] for u in c["not_known"] if u["call"] in ("futex", "clock_nanosleep"))
    line(f"{label}: chain's timer or waits with their call", f">= 95 % of the {asleep} ns asleep",
         f"{c['timer_ns'] + named} ns ({c['timer_ns']} timer)", "-", "-", c["timer_ns"] + named >= 0.95 * asleep)


def case_held():
    programs = [("held", [exe("held")]), ("held-nofp", [exe("held-nofp")])]
    if python := shutil.which("python3"):
        programs.append(("held-py", [python, "-I", str(ROOT / "fixtures" / "known" / "held.py")]))
    else:
        print("known: held-py: skipped, no python3")
    for label, argv in programs:
        simple(label, argv, lambda res, l=label: check_held(l, res), FULL, stdout="held done\n")


def case_chain():
    for program in ("chain", "chain-rs"):
        simple(program, [exe(program)], lambda res, p=program: check_chain(p, res), FULL, stdout="chain done\n")


# ---- ends, signals, a killed profiler, a full disk, no program ----

def masked(text):
    return re.sub(r"ready \d+", "ready PID", text)


def ended(label, res, status):
    run = res.tables.run()
    want = (None, -status) if status < 0 else (status, None)
    got = (run["exit_code"], run["signal"])
    # an absent one may be NULL or 0
    ok = (got[1] == want[1] and not got[0]) if status < 0 else (got[0] == want[0] and not got[1])
    line(f"{label}: exit_code and signal in runs", want, got, "-", "exact", ok)


def direct_and_profiled(mode, status):
    label = f"deaths {mode}"
    with tempfile.TemporaryDirectory() as d:
        own = subprocess.run([exe("deaths"), mode], capture_output=True, text=True,
                             env={**os.environ, "KNOWN_TRUTH": f"{d}/t"}, timeout=60,
                             preexec_fn=lambda: resource.setrlimit(resource.RLIMIT_CORE, (0, 0)))
    exact(f"{label}: exit status without the profiler", status, own.returncode)
    with Workdir() as w:
        res = profile(w, [exe("deaths"), mode], preexec=lambda: resource.setrlimit(resource.RLIMIT_CORE, (0, 0)))
        guarded(label, basics, label, res, status)
        exact(f"{label}: stdout (P8)", masked(own.stdout), masked(res.stdout))
        exact(f"{label}: target's stderr passes through (P8)", True, res.stderr.startswith(own.stderr))
        guarded(label, ended, label, res, status)
        guarded(label, common, label, res)


class Live:
    """A profiled program that waits to be told what to do."""

    def __init__(self, w, argv):
        self.proc = subprocess.Popen([*bloodhound(), "run", *argv], env=w.env, stdout=subprocess.PIPE,
                                     stderr=open(w.path / "stderr", "w+b"), bufsize=0, start_new_session=True)
        self.stderr, self.out = w.path / "stderr", b""
        self.pid = int(self.line().split()[1])
        self.ready_at = time.monotonic()

    def line(self):
        data = b""
        end = time.monotonic() + 30
        while not data.endswith(b"\n"):
            if not select.select([self.proc.stdout], [], [], max(0, end - time.monotonic()))[0]:
                raise RuntimeError(f"no line from the program; got {data!r}")
            c = self.proc.stdout.read(1)
            if not c:
                raise RuntimeError(f"program's output ended; got {data!r}: {self.stderr.read_text()[:200]}")
            data += c
        self.out += data
        return data.decode()

    def finish(self):
        self.out += self.proc.stdout.read()
        return self.proc.wait(timeout=30)

    def close(self):
        try:
            os.killpg(self.proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        self.proc.wait()


def signalled(label, mode, signals, status, stdout):
    """signals: (signal, line the program prints after it, or None)."""
    with Workdir() as w:
        live = Live(w, [exe("deaths"), mode])
        try:
            time.sleep(0.3)
            for sig, answer in signals:
                live.proc.send_signal(sig)
                if answer:
                    exact(f"{label}: program's answer", answer, live.line())
            got = live.finish()
        finally:
            live.close()
        res = w.result(got, live.out.decode(), live.stderr.read_text(errors="replace"))
        guarded(label, basics, label, res, status)
        exact(f"{label}: stdout (P8)", stdout, masked(res.stdout))
        guarded(label, ended, label, res, status)
        guarded(label, common, label, res)


def kill_target():
    label = "SIGKILL of the target"
    with Workdir() as w:
        live = Live(w, [exe("deaths"), "forever"])
        try:
            time.sleep(1)
            os.kill(live.pid, signal.SIGKILL)
            got = live.finish()
        finally:
            live.close()
        res = w.result(got, live.out.decode(), live.stderr.read_text(errors="replace"))
        guarded(label, basics, label, res, -9)
        guarded(label, ended, label, res, -9)
        guarded(label, common, label, res)


def kill_profiler():
    label = "SIGKILL of the profiler"
    with Workdir() as w:
        beat = w.path / "beat"
        live = Live(w, [exe("deaths"), "forever", str(beat)])
        try:
            time.sleep(2)
            live.proc.kill()
            ran = time.monotonic() - live.ready_at
            live.proc.wait()
            before = beat.stat().st_size
            time.sleep(0.5)
            alive = Path(f"/proc/{live.pid}/stat").exists() and " T " not in Path(f"/proc/{live.pid}/stat").read_text()
            after = beat.stat().st_size
            line(f"{label}: the target goes on (P8)", "alive, writing", f"alive {alive}, {after - before} bytes more",
                 "-", "> 0", alive and after > before)
        finally:
            live.close()
        res = w.result(live.proc.returncode, "", "")

        def readable():
            run = res.tables.run()
            exact(f"{label}: run marked incomplete", False, bool(run["complete"]))
            wall = run["wall_ns"] or 0
            line(f"{label}: run holds all but the last half second", f">= {ran - 0.5:.2f} s", f"{wall / 1e9:.2f} s",
                 "-", "0.5 s", wall >= (ran - 0.5) * 1e9)
            line(f"{label}: threads readable", ">= 1", len(res.tables["threads"]), "-", "-",
                 len(res.tables["threads"]) >= 1)
            exact(f"{label}: some CPU samples readable", True, (run["samples"] or 0) > 0)
        guarded(label, readable)


def case_deaths():
    for mode, status in (("abort", -6), ("segv", -11), ("exit7", 7), ("term", -15)):
        direct_and_profiled(mode, status)
    for name, sig in (("SIGTERM", signal.SIGTERM), ("SIGINT", signal.SIGINT)):
        signalled(f"{name} to the profiler, caught", "catch", [(sig, f"got {int(sig)}\n")], 3,
                  f"ready PID\ngot {int(sig)}\n")
        signalled(f"{name} to the profiler, default", "forever", [(sig, None)], -int(sig), "ready PID\n")
    signalled("ignores SIGTERM once", "ignore-once", [(signal.SIGTERM, "ignored\n"), (signal.SIGTERM, "leaving\n")],
              3, "ready PID\nignored\nleaving\n")
    kill_target()
    kill_profiler()


def case_full_disk():
    """No small filesystem without root, so `ulimit -f` (RLIMIT_FSIZE, 64 KiB a file) on the profiler.
    The target inherits it and writes no file that large."""
    label = "full disk (ulimit -f 64 KiB)"

    def limit():
        resource.setrlimit(resource.RLIMIT_FSIZE, (65536, 65536))

    with Workdir() as w:
        res = profile(w, [exe("pingpong"), "200000"], preexec=limit)
        exact(f"{label}: exit status (P8)", 0, res.status)
        exact(f"{label}: stdout (P8)", "pingpong 200000 done\n", res.stdout)

        def readable():
            run = res.tables.run()
            what = sorted({r["what"] for r in res.tables["reductions"]})
            line(f"{label}: reduction recorded (P7)", "events_stopped or events_dropped", what, "-", "-",
                 bool({"events_stopped", "events_dropped"} & set(what)))
            exact(f"{label}: processes and threads kept", (1, 2), (run["processes"], run["threads"]))
        guarded(label, readable)


def case_missing():
    with Workdir() as w:
        name = str(w.path / "no-such-program")
        p = subprocess.run([*bloodhound(), "run", name], env=w.env, capture_output=True, text=True, timeout=60)
        line("no such program: exit status", "not 0", p.returncode, "-", "-", p.returncode != 0)
        exact("no such program: stdout", "", p.stdout)
        said = "no-such-program" in p.stderr and len(p.stderr) <= SUMMARY
        line("no such program: stderr names it", "named", p.stderr.strip()[:80], "-", f"<= {SUMMARY} B", said)


def case_leaf():
    def check(res):
        under = res.truth[0]["under"]
        by_caller = collections.Counter()
        for r in res.tables["stacks"]:
            path = str(r["path"]).split(" > ")
            at = next((i for i, f in enumerate(path) if is_function(f, "leaf")), 0)
            if r["kind"] == "sample" and at:
                by_caller[next((c for c in (*under, "grand") if is_function(path[at - 1], c)), path[at - 1])] += r["total_ns"]
        total = sum(by_caller.values()) or 1
        for f, ns in under.items():
            near(f"{label}: {f} share of the calls of leaf", 100 * ns / sum(under.values()), 100 * by_caller[f] / total,
                 P2, "points")
        exact(f"{label}: callers of leaf other than the two", [], sorted(set(by_caller) - set(under)))

    for label in ("leaf-c", "leaf-rs"):
        simple(label, [exe(label)], check, stdout="leaf done\n")


def check_phases(label, steady):
    def check(res):
        phases = res.truth[0]["phases"]
        run, names = res.tables.run(), res.tables.function_names()
        made = sum(p["calls"] for p in phases)
        rows = [r for r in res.tables["calls"] if is_function(names.get(str(r["function"])), "hammer")]
        counted = sum(r["count"] for r in rows)
        line(f"{label}: futex calls counted of those made", made, counted, "-", "never more", 0 < counted <= made)
        exact(f"{label}: counts marked partial", ["partial"], sorted({r["counted"] for r in rows}))
        share = run["futex_traced"]
        line(f"{label}: windows were needed", "share < 0.9", share, "-", "-", 0 < share < 0.9)
        windows = [r["detail"] for r in res.tables["reductions"] if r["what"] == "futex_partial"]
        line(f"{label}: one reduction for the windows", 1, len(windows), "-", "exact",
             len(windows) == 1 and " windows" in windows[0])
        exact(f"{label}: summary says in how many windows", True,
              bool(re.search(r"counted for \d+ % of the run, in [\d,]+ windows", res.stderr)))
        calls = [e["t_ns"] for e in res.tables["events"] if e["kind"] == "call"]
        for i, p in enumerate(phases):
            got = sum(p["from_ns"] <= t < p["to_ns"] for t in calls)
            # the program's clock starts a moment after the run's: a few calls fall into the next phase
            most = p["calls"] + max(q["calls"] for q in phases) // 100
            line(f"{label}: calls counted in phase {i + 1}", p["calls"], got, "-", "some, no more than made", 0 < got <= most)
        if steady:
            near(f"{label}: share of calls counted vs share of the run traced", 100 * share, 100 * counted / made,
                 10 * share + 2, "points")
    return check


def case_phases():
    for args in ([], ["steady"]):
        label = " ".join(["phases", *args])
        simple(label, [exe("phases"), *args], check_phases(label, bool(args)), FULL, stdout="phases done\n")


# A fault of a page the program names may be one more or less for each region: its first byte, malloc's header.
PAGES_SLACK = 3
MB = 1 << 20


def faults_by_name(res):
    names = res.tables.function_names()
    out = collections.defaultdict(lambda: {"own": 0, "own_share": 0.0, "own_range": 0.0, "counted": None})
    for r in res.tables["faults"]:
        name = str(names.get(str(r["function"])))
        out[name] = {k: r[k] for k in ("own", "total", "own_share", "own_range", "total_share", "total_range", "counted")}
    return out


def check_mem_text(label, res):
    text = show(res.home, "memory")
    line(f"{label}: show memory size", "<= 3000 B", f"{len(text.encode())} B", "-", 3000, len(text.encode()) <= 3000)
    exact(f"{label}: JSON and text have the same functions", True,
          all(f"  {f['id']}  " in text for f in json.loads(show(res.home, "memory", "--json"))["functions"][:2]))


def check_exact_faults(label, res, want):
    got = faults_by_name(res)
    exact(f"{label}: every fault recorded", ["exact"], sorted({f["counted"] for f in got.values()}))
    for name, pages in want.items():
        # with callees: in Rust the write itself is a library function inlined into the program's
        total = sum(f["total"] for n, f in got.items() if is_function(n, name))
        near(f"{label}: faults in {name}", pages, total, PAGES_SLACK, "faults")
    check_mem_text(label, res)


def check_mem_phases(res, label="mem phases", faults=None):
    """mem.c's phases, or the same in Rust."""
    truth = res.truth[0]
    check_exact_faults(label, res, truth["faults"]) if faults == "exact" else check_mem_shares(label, res)
    sums = sorted((r["t_ns"], r["resident_bytes"]) for r in res.tables["memory"] if r["process"] is None)
    before = 0
    for step in truth["steps"]:
        # the last reading in the pause before the program read its own; the two clocks start a moment apart
        read = [b for t, b in sums if before < t <= step["t_ns"]]
        near(f"{label}: resident after {step['step']}", step["resident"] / MB, read[-1] / MB if read else None,
             1.0, "MB")
        before = step["t_ns"]
    highest = max(s["resident"] for s in truth["steps"])
    near(f"{label}: highest sum", highest / MB, res.tables.run()["peak_rss"] / MB, 1.0, "MB")


def check_mem_shares(label, res):
    """Sampled: the counter's faults near the truth, what the records stand for too, and each share within its
    range (half again, so that a gate does not fail once in twenty)."""
    want = res.truth[0]["faults"]
    got, made = faults_by_name(res), sum(want.values())
    sampled = json.loads(show(res.home, "memory", "--json"))
    exact(f"{label}: sampled", False, sampled["exact"])
    near(f"{label}: faults stood for and without a record", made, sampled["faults"] + sampled["unseen"], 0.02 * made,
         "faults")
    near(f"{label}: faults stood for", made, sampled["faults"], 0.06 * made, "faults")
    for name, pages in want.items():
        mine = [f for n, f in got.items() if is_function(n, name)]
        near(f"{label}: share of {name}", 100 * pages / made, 100 * sum(f["total_share"] for f in mine),
             150 * max((f["total_range"] for f in mine), default=0) + 0.5, "points")
    check_mem_text(label, res)


def check_mem_large(res):
    check_mem_shares("mem large", res)
    exact("mem large: reached 1 in 599", True, any("1 in 599 " in r["detail"] for r in res.tables["reductions"]))


def check_mem_procs(res):
    """Many short processes: nearly every fault of the counter is stood for, and each share is within its range of
    its part of them (half again, as in check_mem_shares)."""
    want = res.truth[0]["faults"]
    got, counted = faults_by_name(res), res.tables.run()["page_faults"]
    sampled = json.loads(show(res.home, "memory", "--json"))
    near("mem procs: faults counted", sum(want.values()), counted, 0.05 * counted, "faults")
    near("mem procs: faults stood for", counted, sampled["faults"], 0.03 * counted, "faults")
    for name, pages in want.items():
        mine = [f for n, f in got.items() if is_function(n, name)]
        limit = 150 * max((f["total_range"] for f in mine), default=0)
        near(f"mem procs: share of {name}", 100 * pages / counted, 100 * sum(f["total_share"] for f in mine),
             limit, "points")
        line(f"mem procs: range of {name}", "<= 3 points", f"{limit / 1.5:.2f} points", "-", 3, limit / 1.5 <= 3)


def check_mem_tree(res, label="mem tree", faults=None):
    truth = res.truth[0]
    check_exact_faults(label, res, truth["faults"]) if faults == "exact" else check_mem_shares(label, res)
    peaks = sorted(r["peak_rss"] or 0 for r in res.tables["processes"])
    exact(f"{label}: two processes with a peak", True, len(peaks) == 2 and peaks[0] > 0)
    # the child holds its own pages and the parent's, which it shares
    near(f"{label}: child's highest", sum(truth["faults"].values()) * 4096 / MB, peaks[-1] / MB, 3.0, "MB")


def check_mem_default(res):
    """Without --full: one fault in 37 from the start, never called exact, and the kernel's total whole."""
    want = res.truth[0]["faults"]
    sampled = json.loads(show(res.home, "memory", "--json"))
    exact("mem default: sampled", False, sampled["exact"])
    exact("mem default: faults never called exact", True,
          all(f["counted"] != "exact" for f in faults_by_name(res).values()))
    near("mem default: faults counted by the kernel", sum(want.values()), res.tables.run()["page_faults"],
         0.05 * sum(want.values()), "faults")
    check_mem_shares("mem default", res)


def case_mem():
    for args, check in (
        (["phases", "small"], lambda res: check_mem_phases(res, "mem phases small", "exact")),
        (["phases"], check_mem_phases),
        (["large"], check_mem_large),
        (["beat", "2"], lambda res: check_mem_shares("mem beat 2", res)),
        (["beat", "8"], lambda res: check_mem_shares("mem beat 8", res)),
        (["tree", "small"], lambda res: check_mem_tree(res, "mem tree small", "exact")),
        (["tree"], check_mem_tree),
        (["procs"], check_mem_procs),
    ):
        simple(" ".join(["mem", *args]), [exe("mem"), *args], check, FULL)
    simple("mem rust", [exe("mem-rs")], lambda res: check_mem_phases(res, "mem rust"), FULL)
    simple("mem phases, default", [exe("mem"), "phases"], check_mem_default)


# ---- locks opened during the run (late.c): the default, without --full ----

# a wait that began this long after the locks were opened is answered
LATE_SETTLED = 100_000_000


def late_opened(res):
    """When the locks were opened, on the run's clock; None when they never were."""
    found = [r for r in res.tables["reductions"] if r["what"] == "futex_late"]
    return found[0]["from_ns"] if found else None


def check_late(label, res, by):
    """No wait has a wrong answer; those begun after the locks were opened have one; calls since then are those made."""
    truth = res.truth[0]
    waits, opened = truth["waits"], late_opened(res)
    line(f"{label}: locks opened", f"within {by / 1e9:.1f} s",
         "never" if opened is None else f"after {opened / 1e9:.2f} s", "-", "-", opened is not None and opened <= by)
    if opened is None:
        return
    # the clocks are matched by the threads that wait for nothing else: the others also nap in loops
    off, found, _ = match_waits(res, waits, [w for w in waits if w["phase"] in ("worker", "pair")])
    names = res.tables.function_names()
    tids = {str(x["id"]): x["tid"] for x in res.tables["threads"]}
    wrong, unanswered, answered, late = collections.defaultdict(list), collections.Counter(), 0, 0
    for w, e in zip(waits, found):
        after = w["from"] + off >= opened + LATE_SETTLED
        if after:
            late += 1
        if e is None or e["how"] is None:
            if after:
                unanswered[f"{w['phase']}: no event" if e is None else f"{w['phase']}: no how"] += 1
            continue
        for kind, detail in grade_wait(res, w, e, off, names, tids):
            wrong[kind].append(f"{w['phase']}: {detail}")
        if e["how"] in UNANSWERED:
            if after:
                unanswered[f"{w['phase']}: {e['how']}"] += 1
        elif after:
            answered += 1
    for kind in ("thread", "how", "woken_at", "waker_function"):
        line(f"{label}: wrong {kind}", 0, len(wrong[kind]), "; ".join(wrong[kind][:3]) or "-", "0", not wrong[kind])
    # the wait of a thread that had not left its CPU when it was woken has no event
    line(f"{label}: waits answered of those begun after the locks were opened", late, answered,
         dict(unanswered) or "-", "95 %", answered >= 0.95 * late)
    called = sorted(t + off for t in truth["calls"])
    since = opened + LATE_SETTLED
    want = len(called) - bisect.bisect_left(called, since)
    got = sum(e["kind"] == "call" and e["t_ns"] >= since and str(names.get(str(e.get("function")))) in
              ("late_wait", "late_wake") for e in res.tables["events"])
    if not got:  # events name their place through sites
        got = sum(r["count"] for r in res.tables["calls"] if str(r["name"]) in ("late_wait", "late_wake"))
        want = len(called) - bisect.bisect_left(called, opened)
    near(f"{label}: futex calls since the locks were opened (never counted twice)", want, got, max(3, want // 100), "calls")


def check_late_short(res):
    label = "late short"
    exact(f"{label}: locks opened", None, late_opened(res))
    exact(f"{label}: share of the run traced", None, res.tables.run()["futex_traced"])
    exact(f"{label}: futex calls counted", 0, sum(r["call"] == "futex" for r in res.tables["calls"]))
    exact(f"{label}: waits with a waker", 0, sum(e["how"] is not None for e in res.tables["events"]))
    exact(f"{label}: summary says they are not recorded", True,
          "Locks and wake-ups are not recorded" in res.stderr and "--full" in res.stderr)


def case_late():
    for mode, check in (("churn", lambda res: check_late("late churn", res, 1_500_000_000)),
                        ("race", lambda res: check_late("late race", res, 1_200_000_000)),
                        ("idle", lambda res: check_late("late idle", res, 1_500_000_000)),
                        ("tree", lambda res: check_late("late tree", res, 1_500_000_000)),
                        ("short", check_late_short)):
        simple(f"late {mode}", [exe("late"), mode], check, stdout="late done\n")


# ---- run --allocs: estimates with a 95 % range, so each is held against twice its range (4 standard errors) ----

ALLOC_NOTES = ("allocs", "allocs_own", "allocs_not_counted")
# refusals that say the machine was busy, not anything about the program
ALLOC_BUSY = ("locked memory", "switching a window took")
ALLOC_WIDE = 2.0


def alloc_run(w, argv, env=None):
    """A run with --allocs, again while the machine was too busy for it: its result, the run's row, the rows of
    allocs by function name, and why nothing was counted (None when it was)."""
    w.env.update(env or {})
    for _ in range(12):
        shutil.rmtree(w.home, ignore_errors=True)
        w.truth.unlink(missing_ok=True)
        res = profile(w, argv, ["--allocs"])
        why = next((r["detail"] for r in res.tables["reductions"] if r["what"] == "allocs_not_counted"), None)
        if why is None or not any(x in why for x in ALLOC_BUSY):
            break
        time.sleep(10)
    names = res.tables.function_names()
    rows = {str(names.get(str(r["function"]))): r for r in res.tables["allocs"]}
    return res, res.tables.run(), rows, why


def alloc_quantities(truth, run, rows):
    """(name, truth, estimate, range) of the totals, and of each place its count, bytes and shares."""
    places = truth["places"]
    n, b = sum(p[0] for p in places.values()), sum(p[1] for p in places.values())
    out = [("count", n, run["alloc_count"], run["alloc_count_range"]),
           ("bytes", b, run["alloc_bytes"], run["alloc_bytes_range"])]
    for f, (count, size) in places.items():
        r = next((r for name, r in rows.items() if is_function(name, f)), None)
        for column, want in (("count", count), ("bytes", size), ("count_share", count / n),
                             ("bytes_share", size / b)):
            out.append((f"{f} {column}", want, r and r[column], r and r[f"{column}_range"]))
    return out


def check_alloc_numbers(label, res, run, rows, why, ranged=True):
    exact(f"{label}: why not counted", None, why)
    for name, want, got, half in alloc_quantities(res.truth[-1], run, rows):
        share = "share" in name
        unit, k = ("points", 100) if share else ("", 1)
        if got is None or (half is None and ranged):
            line(f"{label}: {name}", f"{k * want:.2f} {unit}", "no estimate" if got is None else "no range", "-", "-",
                 False)
        elif half is not None:
            near(f"{label}: {name}", k * want, k * got, k * ALLOC_WIDE * half, unit)


def check_alloc_text(label, res):
    text = show(res.home, "memory")
    exact(f"{label}: show memory says what was estimated", True,
          "allocations through the C library, estimated from" in text and "watched: malloc" in text)
    line(f"{label}: show memory size", "<= 3000 B", f"{len(text.encode())} B", "-", 3000, len(text.encode()) <= 3000)
    exact(f"{label}: the summary has one line of it", 1,
          len(re.findall(r"(?m)^allocations through the C library, estimated:", res.stderr)))


def alloc_case(label, argv, ranged=True, more=None, env=None):
    with Workdir() as w:
        res, run, rows, why = alloc_run(w, argv, env)
        basics(label, res)
        check_alloc_numbers(label, res, run, rows, why, ranged)
        if more:
            more(label, res, run, rows)


def alloc_refused(label, argv, reason):
    """No number anywhere, and the reason."""
    with Workdir() as w:
        res, run, rows, why = alloc_run(w, argv)
        exact(f"{label}: status", 0, res.status)
        exact(f"{label}: no totals", [None] * 4,
              [run[c] for c in ("alloc_count", "alloc_count_range", "alloc_bytes", "alloc_bytes_range")])
        exact(f"{label}: no rows", 0, len(rows))
        exact(f"{label}: why says '{reason}'", True, reason in str(why))
        exact(f"{label}: show memory says it", True, "not counted" in show(res.home, "memory"))


def alloc_arena(label):
    with Workdir() as w:
        res, run, rows, why = alloc_run(w, [exe("alloc"), "arena", "2"])
        exact(f"{label}: why not counted", None, why)
        blocks, half = res.truth[0]["blocks"], run["alloc_count_range"]
        near(f"{label}: calls of malloc are its blocks", blocks, run["alloc_count"], ALLOC_WIDE * half, "")


def alloc_blood(label):
    with Workdir() as w:
        res, run, rows, why = alloc_run(w, [exe("known-blood"), "split"])
        exact(f"{label}: the Blood runtime is named", True,
              any(r["what"] == "allocs_own" and "Blood" in r["detail"] for r in res.tables["reductions"]))
        exact(f"{label}: its allocations are said not to be counted", True,
              "NOT" in show(res.home, "memory") or why is not None)


def alloc_without(label):
    with Workdir() as w:
        res = profile(w, [exe("alloc"), "heap", "1", "0.5", "200"])
        run = res.tables.run()
        exact(f"{label}: nothing recorded", [None, 0, 0],
              [run["alloc_count"], len(res.tables["allocs"]),
               sum(r["what"] in ALLOC_NOTES for r in res.tables["reductions"])])
        exact(f"{label}: the summary says nothing of allocations", False, "allocations" in res.stderr)
        exact(f"{label}: show memory says how to have them", 1, show(res.home, "memory").count("--allocs"))


def case_allocs():
    heap = [exe("alloc"), "heap"]
    alloc_case("allocs heap 1", [*heap, "1", "3", "200"],
               more=lambda label, res, run, rows: check_alloc_text(label, res))
    alloc_case("allocs heap 8", [*heap, "8", "2", "200"])
    alloc_case("allocs phases", [*heap, "1", "4", "600", "phases"])
    alloc_case("allocs rust", [exe("alloc-rs"), "3", "200"])
    alloc_case("allocs short", [*heap, "1", "0.3", "200"], ranged=False)
    alloc_case("allocs nest", [exe("alloc"), "nest", "2"], ranged=False)
    guarded("allocs arena", alloc_arena, "allocs arena")
    guarded("allocs blood", alloc_blood, "allocs blood")
    guarded("allocs off", alloc_without, "allocs off")
    alloc_refused("allocs exec", [exe("alloc"), "exec", "1"], "exec'd")
    alloc_refused("allocs fork and exec", [exe("alloc"), "fork", "1"], "exec'd")
    alloc_refused("allocs two aligned", [exe("alloc-two"), "heap", "1", "1", "200"], "one of them only")
    if (BIN / "alloc-static").exists():
        alloc_refused("allocs stripped static", [exe("alloc-static"), "heap", "1", "1", "200"], "statically")


# ---- repeated comparisons: diff --runs ----

# the columns of runs that diff compares
REPEAT_METRICS = ("wall_ns", "threads", "processes", "running_ns", "program_ns", "kernel_ns", "pushed_off_ns",
                  "blocked_ns", "instructions", "cycles", "cache_misses", "branch_misses", "page_faults",
                  "read_calls", "read_bytes", "write_calls", "write_bytes", "peak_rss")


def repeat_diff(w, n, a, b, json_out=True):
    """`diff --runs n` of two commands of the repeat program, each a list of its arguments."""
    commands = [shlex.join([exe("repeat"), *map(str, c)]) for c in (a, b)]
    return subprocess.run([*bloodhound(), "diff", *(["--json"] if json_out else []), "--runs", str(n), *commands],
                          env=w.env, capture_output=True, text=True, errors="replace", timeout=900)


def repeat_compared(w, label, n, a, b):
    """The facts of the comparison and each side's rows of runs."""
    p = repeat_diff(w, n, a, b)
    exact(f"{label}: exit status", 0, p.returncode)
    if p.returncode:
        raise RuntimeError(p.stderr.strip()[-300:])
    facts = json.loads(p.stdout)
    rows = []
    for side in ("a_runs", "b_runs"):
        sql = f"SELECT * FROM runs WHERE run IN ({','.join(repr(r) for r in facts[side])})"
        q = subprocess.run([*bloodhound(), "query", "--json", *facts[side], sql], env=w.env, capture_output=True,
                           text=True, check=True, timeout=300)
        rows.append(parse_rows(q.stdout))
    exact(f"{label}: runs compared a side", [n, n], [len(rows[0]), len(rows[1])])
    return facts, rows[0], rows[1]


def apart(a, b, column):
    """Whether the lowest to highest of the two sides do not overlap; None when a side lacks the column."""
    x, y = [r[column] for r in a], [r[column] for r in b]
    if None in x or None in y:
        return None
    return max(x) < min(y) or max(y) < min(x)


def median(rows, column):
    return statistics.median(r[column] for r in rows)


def ratio(label, a, b, truth, limit):
    got = median(b, "instructions") / median(a, "instructions")
    line(f"{label}: instructions, B / A", f"{truth:.3f}", f"{got:.3f}", f"{got - truth:+.3f}", limit,
         abs(got - truth) <= limit)


def case_repeat():
    with Workdir() as w:
        label = "repeat, B does 20 % more"
        facts, a, b = repeat_compared(w, label, 5, ["work", 50], ["work", 60])
        # the program's startup is in both sides' counts, a few parts in a thousand of them
        ratio(label, a, b, 1.2, 0.01)
        exact(f"{label}: ranges of instructions apart", True, apart(a, b, "instructions"))
        busy = [f for f in facts["functions"] + facts["own_code"] if f["name"] == "busy"]
        exact(f"{label}: busy is listed", 1, len(busy))
        line(f"{label}: own time of busy, B / A", 1.2,
             f"{busy[0]['own_b']['median'] / busy[0]['own_a']['median']:.3f}" if busy else "-", "-", "CPU time", None)
    with Workdir() as w:
        label = "repeat, B equals A"
        _, a, b = repeat_compared(w, label, 3, ["work", 50], ["work", 50])
        ratio(label, a, b, 1.0, 0.005)
    with Workdir() as w:
        label = "repeat, slow first run"
        _, a, b = repeat_compared(w, label, 3, ["cached", w.path / "a", 30], ["cached", w.path / "b", 30])
        cold = [t["call"] for t in read_truth(w.truth)]
        exact(f"{label}: the slow calls are the two warm-ups", [1, 1, 0, 0, 0, 0, 0, 0], cold)
        counts = [r["instructions"] for r in a + b]
        line(f"{label}: most / fewest instructions of the compared runs", "1.00 (the slow one: 2)",
             f"{max(counts) / min(counts):.3f}", "-", "1.01", max(counts) / min(counts) < 1.01)
    with Workdir() as w:
        label = "repeat, 2 % drift a run"
        _, a, b = repeat_compared(w, label, 6, ["drift", w.path / "k", 50], ["drift", w.path / "k", 50])
        iters = [t["iters"] for t in read_truth(w.truth)][2:]
        side = [i % 4 in (0, 3) for i in range(len(iters))]
        x, y = ([v for v, s in zip(iters, side) if s is want] for want in (True, False))
        ratio(label, a, b, statistics.median(y) / statistics.median(x), 0.005)
        exact(f"{label}: ranges of instructions overlap", False, apart(a, b, "instructions"))
        line(f"{label}: all A then all B would have given", "-",
             f"{statistics.median(iters[6:]) / statistics.median(iters[:6]):.3f}", "-", "-", None)
    with Workdir() as w:
        label = "repeat, third run fails"
        # calls 1 and 2 are the warm-ups
        fail = ["fail", w.path / "k", 5, 5]
        p = repeat_diff(w, 5, fail, fail, json_out=False)
        exact(f"{label}: exit status", 1, p.returncode)
        exact(f"{label}: no comparison", "", p.stdout)
        for what in ("run 3 of 10 (B, r5) failed: exit code 5", "repeat: broke at call 5",
                     "A 1 of 5 (r3), B 1 of 5 (r4); no comparison"):
            exact(f"{label}: says '{what}'", True, what in p.stderr)
    with Workdir() as w:
        label = "repeat, B blocks 200 ms longer"
        facts, _, _ = repeat_compared(w, label, 3, ["block", 50], ["block", 250])
        here = [x for x in facts["waits"] if "wait_here" in x["place"]]
        exact(f"{label}: the place is listed", 1, len(here))
        if here:
            near(f"{label}: blocked there, B - A", 200e6, here[0]["b"]["median"] - here[0]["a"]["median"], 30e6)
            exact(f"{label}: ranges apart", True, here[0]["a"]["high"] < here[0]["b"]["low"])
    with Workdir() as w:
        p = subprocess.run([*bloodhound(), "diff", "--runs", "3", "true | cat", "true"], env=w.env,
                           capture_output=True, text=True, timeout=60)
        exact("repeat, a pipe: refused", 2, p.returncode)
        exact("repeat, a pipe: nothing recorded", False, (w.home / "runs").exists())


def case_repeat_equal():
    """Not in the gate: it measures chance. 20 comparisons of equal programs with N = 5."""
    total = separate = 0
    by = collections.Counter()
    for _ in range(20):
        with Workdir() as w:
            _, a, b = repeat_compared(w, "repeat equal", 5, ["work", 50], ["work", 50])
            for column in REPEAT_METRICS:
                got = apart(a, b, column)
                if got is None:
                    continue
                total += 1
                if got:
                    separate += 1
                    by[column] += 1
    line("repeat equal, N = 5, 20 comparisons: metrics whose ranges do not overlap", "0.8 % by chance",
         f"{separate} of {total} = {100 * separate / total:.1f} % ({dict(by)})", "-", "-", None)


# ---- a pipe that closed during a wait in epoll: pipes.c. Observed, never proved (docs/profiler-design.md) ----

def check_pipes(label, res):
    """Every observation against the program's own account of what each round of a wait found closed."""
    rounds = [t for t in res.truth]
    threads = {x["id"]: x for x in res.tables["threads"]}
    pids = {p["id"]: p["pid"] for p in res.tables["processes"]}
    events = collections.defaultdict(list)
    for e in res.tables["events"]:
        if is_wait(e):
            events[threads[e["thread"]]["tid"]].append((e["t_ns"], e["t_ns"] + e["dur_ns"], e))
    off = clock_offset(rounds, events)
    mine = events[rounds[0]["tid"]]
    seen, wrong, waker, talk = set(), [], 0, 0
    for start, end, e in mine:
        if e["pipe_closed_by"] is None:
            continue
        waker += e["woken_by"] is not None or e["woken_at"] is not None or e["how"] != "pipe closed (not proved)"
        named = pids[threads[e["pipe_closed_by"]]["process"]]
        i = max(range(len(rounds)), key=lambda i: min(end, rounds[i]["to"] + off) - max(start, rounds[i]["from"] + off))
        r = rounds[i]
        seen.add(i)
        later = not r["enders"] and not r["data"] and i + 1 < len(rounds) and named in rounds[i + 1]["enders"]
        if named not in r["enders"] and not later:
            # the case made to go wrong: data from one child ended the round as another child ended
            if r["phase"] == "talk":
                talk += 1
            else:
                wrong.append((r["phase"], named))
    exact(f"{label}: observations in the waker columns", 0, waker)
    exact(f"{label}: wrong child named outside the case made for it", [], wrong[:5])
    ends = [i for i, r in enumerate(rounds) if any(r["enders"]) and r["phase"] not in ("same", "short", "talk")]
    got = sum(i in seen or i - 1 in seen for i in ends)
    line(f"{label}: children's ends observed", f">= 60 % of {len(ends)}", f"{got}", "-", "60 %", got >= len(ends) * 0.6)
    line(f"{label}: named wrongly in the case made for it", "-", str(talk), "-", "-", None)

    c = json.loads(show(res.home, "chain", "--json"))
    length = c["to_ns"] - c["from_ns"]
    exact(f"{label}: the three shares add up to the length, ns", length, c["proved_ns"] + c["not_proved_ns"] + c["unknown_ns"])
    line(f"{label}: chain reaches into children", "> 0 ns", f"{c['not_proved_ns']} ns", "-", "-", c["not_proved_ns"] > 0)
    # the children are processes that nothing is proved to have waited for
    exact(f"{label}: proved pieces on another thread than the first", 0,
          sum(not p["not_proved"] and p["kind"] != "not known" and p["thread"] != "t1" for p in c["pieces"]))


def case_pipes():
    simple("pipes", [exe("pipes"), "1"], lambda res: check_pipes("pipes", res), stdout="pipes done\n")


CASES = {
    "repeat": case_repeat, "repeat_equal": case_repeat_equal,
    "allocs": case_allocs, "split": case_split, "tiny": case_tiny, "waits": case_waits, "crowd": case_crowd, "pingpong": case_pingpong,
    "memory": case_memory, "recurse": case_recurse, "shorts": case_shorts, "deaths": case_deaths, "io": case_io,
    "nofp": case_nofp, "tree": case_tree, "calls_more": case_calls_more, "full_disk": case_full_disk,
    "missing": case_missing, "leaf": case_leaf, "wakers": case_wakers, "contend": case_contend, "phases": case_phases,
    "chain": case_chain, "held": case_held, "mem": case_mem, "pipes": case_pipes, "late": case_late,
}


# ---- --truth: the programs' own numbers against perf, strace and time ----

def tool(package, name):
    return shutil.which(name) or subprocess.run(
        ["nix", "shell", f"nixpkgs#{package}", "-c", "which", name], check=True, capture_output=True,
        text=True).stdout.strip()


def run_quiet(argv, d):
    truth = Path(d) / "truth"
    truth.unlink(missing_ok=True)
    env = {**os.environ, "KNOWN_TRUTH": str(truth)}
    p = subprocess.run(argv, env=env, capture_output=True, text=True, errors="replace", timeout=900)
    if p.returncode:
        raise RuntimeError(f"{argv[0]}: exit {p.returncode}: {p.stderr[-300:]}")
    return p, read_truth(truth)


def oracle_time(label, argv, d):
    """perf stat's task clock and GNU time against the program's clocks."""
    perf, gnu = tool("perf", "perf"), tool("time", "time")
    stat, out = Path(d) / "stat", Path(d) / "time"
    _, truth = run_quiet([gnu, "-o", str(out), "-f", "%e %U %S %w %c", perf, "stat", "-x", ",", "-o", str(stat),
                          "-e", "task-clock", "--", *argv], d)
    task = next(float(x.split(",")[0]) for x in stat.read_text().splitlines() if "task-clock" in x) * 1e6
    wall, user, system, voluntary, forced = out.read_text().split()
    if label == "tree":
        cpu = sum(t["cpu_ns"] for t in truth)
    else:
        cpu = truth[0]["cpu_ns"] + truth[0].get("children_ns", 0)
    # perf stat also counts loading and exit, which the program's clocks miss: 2 ms a process allowed
    n = truth[0].get("count", 0) if "procs" in label else len(truth)
    # perf's task clock leaves out part of each switch, so it cannot confirm a program that mostly switches
    switches = sum(t.get("nvcsw", 0) for t in truth[0].get("threads", []))
    near(f"{label}: CPU time, own clocks vs perf stat (1 % + 2 ms a process)", cpu, task,
         P1 * task + 2e6 * max(1, n), judged=switches < 10000)
    # GNU time prints hundredths of a second and includes perf's own start and finish
    near(f"{label}: CPU time, own clocks vs time (1 % + 30 ms)", cpu, (float(user) + float(system)) * 1e9,
         P1 * cpu + 30e6 + 2e6 * n)
    if len(truth) == 1:
        life = truth[0]["lifetime_ns"]
        line(f"{label}: lifetime, own clock vs time's wall", f"{life / 1e9:.2f} s", f"{wall} s",
             f"{float(wall) - life / 1e9:+.2f}", "time adds perf's start", None)
        own = sum(t.get("nvcsw", 0) for t in truth[0].get("threads", []))
        if own:
            line(f"{label}: voluntary switches, own count vs time (includes perf)", own, voluntary,
                 f"{int(voluntary) - own:+d}", "-", None)
    return truth


def oracle_shares(label, argv, truth_ns, d):
    perf = tool("perf", "perf")
    data = Path(d) / "perf.data"
    _, truth = run_quiet([perf, "record", "-q", "-o", str(data), "-e", "cycles:u", "-F", "4000", "--", *argv], d)
    truth_ns = truth_ns or truth[0]["funcs"]  # this run's own numbers: shares vary from run to run
    p = subprocess.run([perf, "report", "-i", str(data), "--stdio", "--no-children", "-F", "overhead,sym",
                        "--sort", "sym", "-g", "none"], check=True, capture_output=True, text=True, timeout=300)
    got = collections.Counter()
    for x in p.stdout.splitlines():
        if m := re.match(r"\s*([\d.]+)%\s+\[.\]\s+(\S+)", x):
            for f in truth_ns:
                if is_function(m[2], f) or re.search(rf"\d{f}$|\.{f}\$", m[2]):
                    got[f] += float(m[1])
    total, seen = sum(truth_ns.values()), sum(got.values())
    for f, ns in truth_ns.items():
        near(f"{label}: {f} share, own clocks vs perf record", 100 * ns / total,
             100 * got[f] / seen if seen else 0.0, P2, "points")
    data.unlink(missing_ok=True)


PROGRAMS = {
    "split": [["split-c"], ["split-c", "8"], ["split-rs"], ["split-rs", "8"], ["known-blood", "split"],
              ["known-blood", "split", "8"]],
    "tiny": [["tiny"]], "waits": [["waits"]], "crowd": [["crowd"]], "pingpong": [["pingpong", "20000"]],
    "memory": [["memory"]], "recurse": [["recurse"], ["known-blood", "recurse"]],
    "shorts": [["shorts", "threads", "2000"], ["shorts", "procs", "1000"]], "io": [["io", "100000"]],
    "nofp": [["nofp"]], "tree": [["tree"]], "calls_more": [["calls-base"], ["calls-often"], ["calls-slow"]],
    "phases": [["phases"], ["phases", "steady"]],
}
WAKE_PROGRAMS = {"wakers": ["wakers", "wakers-rs", "wakers-blood"], "contend": ["contend"]}


# ---- --truth for the programs that say who ended each wait: against themselves and against strace ----

Call = collections.namedtuple("Call", "tid name args start end ret")


def strace_calls(argv, d):
    """The futex and wait4 calls of a run under strace, and its truth. Times are of CLOCK_MONOTONIC."""
    out = Path(d) / "strace"
    real = lambda: time.clock_gettime_ns(time.CLOCK_REALTIME) - time.clock_gettime_ns(time.CLOCK_MONOTONIC)
    off = real()
    _, truth = run_quiet(["strace", "-f", "-qq", "--seccomp-bpf", "--absolute-timestamps=format:unix,precision:us",
                          "--syscall-times=us", "-e", "trace=futex,wait4", "-e", "signal=none", "-o", str(out), *argv], d)
    off = (off + real()) // 2
    calls, open_ = [], {}
    for text in out.read_text().splitlines():
        m = re.match(r"(\d+)\s+([\d.]+) (.*)", text)
        if not m:
            continue
        tid, at, rest = int(m[1]), round(float(m[2]) * 1e9) - off, m[3]
        if rest.endswith("<unfinished ...>"):
            open_[tid] = at, rest[:-len("<unfinished ...>")]
            continue
        end = None
        if back := re.match(r"<\.\.\. \w+ resumed>(.*)", rest):
            if tid not in open_:
                continue
            # the time of the second line is the call's end; the duration strace adds falls short of it
            end = at
            at, head = open_.pop(tid)
            rest = head + back[1]
        if done := re.match(r"(\w+)\((.*)\)\s+= (.*?)(?: <([\d.]+)>)?$", rest):
            calls.append(Call(tid, done[1], [a.strip() for a in done[2].split(",")], at,
                              end or at + round(float(done[4] or 0) * 1e9), done[3]))
    return calls, truth


def bits(call):
    """The bitset of a bitset futex call, or None when it matches every one."""
    last = call.args[-1]
    return int(last, 0) if "BITSET" in call.args[1] and last.startswith("0x") and last != "0xffffffff" else None


def against_strace(label, waits, calls):
    slack = 20_000  # strace's times are taken while the thread is stopped, so inside the program's two clock reads
    waiting, waking_ = collections.defaultdict(list), collections.defaultdict(list)
    for c in calls:
        if c.name == "wait4":
            waiting[c.tid].append(c)
        elif "_WAKE" in c.args[1]:
            if c.ret.isdigit() and int(c.ret) > 0:
                waking_[int(c.args[0], 16)].append(c)
        elif "_WAIT" in c.args[1]:
            waiting[c.tid].append(c)
    for v in waking_.values():
        v.sort(key=lambda c: c.start)
    starts = {a: [c.start for c in v] for a, v in waking_.items()}
    wrong = collections.defaultdict(list)
    for w in waits:
        ends = {"thread": r"0\b", "thread exit": r"0\b", "timeout": r"-1 ETIMEDOUT", "signal": r"(-1 EINTR|\? ERESTART)",
                "child exit": rf"{w['waker']}\b"}[w["how"]]
        mine = [c for c in waiting[w["tid"]]
                if c.start >= w["from"] - slack and c.end <= w["to"] + slack and re.match(ends, c.ret)
                and (c.name == "wait4" if w["how"] == "child exit"
                     else c.name == "futex" and (not w["addr"] or int(c.args[0], 16) == w["addr"]))]
        if len(mine) != 1:
            wrong[w["phase"]].append(f"tid {w['tid']}: {len(mine)} such calls of the waiter")
            continue
        c = mine[0]
        if w["how"] == "child exit":
            continue
        addr, mask = int(c.args[0], 16), bits(c)
        first = bisect.bisect_left(starts.get(addr, []), c.start - 50_000_000)
        last = bisect.bisect_right(starts.get(addr, []), c.end)
        wakers = [k.tid for k in waking_.get(addr, [])[first:last]
                  if k.end >= c.start and (mask is None or bits(k) in (None, mask))]
        want = [w["waker"]] if w["how"] == "thread" else []
        if wakers != want:
            wrong[w["phase"]].append(f"tid {w['tid']}: woken by {wakers}, truth {want}")
    for phase in dict.fromkeys(w["phase"] for w in waits):
        n = sum(w["phase"] == phase for w in waits)
        line(f"{label}: {phase}: waits of {n} where strace differs on the wait or on who woke it", 0,
             len(wrong[phase]), "; ".join(wrong[phase][:2]) or "-", "0", not wrong[phase])


def consistent(label, truth):
    """What the truth must satisfy whatever the machine did."""
    waits, counts = truth["waits"], WAKE_COUNTS[label]
    have = collections.Counter(w["phase"] for w in waits)
    exact(f"{label}: waits by phase", {p: n for p, n in counts.items() if n is not None},
          {p: n for p, n in have.items() if counts.get(p) is not None})
    for p in (p for p, n in counts.items() if n is None):
        # fewer on a busy machine, where a thread off the CPU asks for no place
        line(f"{label}: {p} waits that slept", "> 100", have[p], "-", "> 100", have[p] > 100)
    bad = []
    for w in waits:
        ok = w["from"] < w["to"]
        if w["how"] in WOKEN:
            ok &= w["waker"] not in (0, w["tid"]) and w["wfrom"] <= w["to"] and w["wfrom"] <= w["wto"]
            # one waker in flight acts only after it saw the waiter asleep; contend's may call before it
            ok &= w["wto"] >= w["from"] and (w["phase"] in MANY_WAKERS or w["wfrom"] > w["from"])
        else:
            ok &= w["waker"] == 0 and (w["how"] != "timeout" or w["to"] - w["from"] >= 9_000_000)
        if not ok:
            bad.append(w)
    exact(f"{label}: waits whose times or waker cannot be", [], bad[:2])
    last, overlaps = {}, 0
    for w in sorted(waits, key=lambda w: w["from"]):
        overlaps += w["from"] < last.get(w["tid"], 0)
        last[w["tid"]] = w["to"]
    exact(f"{label}: waits of one thread that overlap", 0, overlaps)


def oracle_wakes(program):
    with tempfile.TemporaryDirectory() as d:
        _, truth = run_quiet([exe(program)], d)
        consistent(program, truth[0])
        calls, truth = strace_calls([exe(program)], d)
        against_strace(program, truth[0]["waits"], calls)


def oracle(name):
    if name in WAKE_CASES:
        for program in WAKE_PROGRAMS[name]:
            guarded(program, oracle_wakes, program)
        return
    for args in PROGRAMS.get(name, []):
        argv, label = [exe(args[0]), *args[1:]], " ".join(args)
        with tempfile.TemporaryDirectory() as d:
            truth = oracle_time("shorts-procs" if "procs" in args else "tree" if name == "tree" else label, argv, d)
            t = truth[0]
            if name == "tiny":
                oracle_shares(label, argv, {"tiny_a": 4, "tiny_b": 12}, d)
            elif name in ("split", "memory", "recurse", "nofp", "calls_more"):
                oracle_shares(label, argv, None, d)
        if name in ("io", "pingpong"):
            counts = strace_counts(argv)
            if name == "io":
                reads("io: /proc/self/io", counts, {"read_calls": t["syscr"]})
                exact("io: writes, /proc/self/io + 1 vs strace", family(counts, *WRITES), t["syscw"] + 1)
            else:
                n = t["messages"]
                line("pingpong: reads by strace, messages", n, family(counts, *READS),
                     f"{family(counts, *READS) - n:+d}", "0..+10 (loader)",
                     0 <= family(counts, *READS) - n <= 10)
                exact("pingpong: writes by strace, messages + 2 lines", n + 2, family(counts, *WRITES))
        if name == "waits":
            counts = strace_counts(argv)
            naps = sum(1 for s in t["stops"] if s[1].startswith("nap"))
            holds = 55
            exact("waits: sleeps, own count vs strace", naps + holds,
                  family(counts, "nanosleep", "clock_nanosleep"))
        if name in ("shorts", "tree"):
            counts = strace_counts(argv)
            made = family(counts, "clone", "clone3", "fork", "vfork")
            exact(f"{label}: threads or processes started, own count vs strace",
                  t["count"] if name == "shorts" else len(truth) - 1, made)


# ---- --self-test: a stand-in for bloodhound, built from nothing but the arguments it is given ----

FAKE = r'''#!/usr/bin/env python3
# A stand-in: runs the program unchanged, forwards signals, and reports two threads and one wait.
import json, os, signal, subprocess, sys
home = os.environ["BLOODHOUND_HOME"]
skew = os.environ.get("FAKE_SKEW") == "1"
if sys.argv[1] == "run":
    try:
        child = subprocess.Popen(sys.argv[2:])
    except OSError as e:
        sys.stderr.write("bloodhound: %s: %s\n" % (sys.argv[2], e.strerror))
        sys.exit(127)
    for s in (signal.SIGTERM, signal.SIGINT):
        signal.signal(s, lambda n, _: child.send_signal(n))
    code = child.wait()
    os.makedirs(home, exist_ok=True)
    json.dump(code, open(home + "/status", "w"))
    sys.stderr.write("\nr1  summary\n")
    if code < 0:
        signal.signal(-code, signal.SIG_DFL)
        os.kill(os.getpid(), -code)
    sys.exit(code)
table = sys.argv[-1].split()[3]
code = json.load(open(home + "/status"))
rows = {
    "runs": [{"complete": 1, "lost_records": 0, "exit_code": None if code < 0 else code + skew,
              "signal": -code if code < 0 else None}],
    "threads": [{"id": "t1", "tid": 1, "start_ns": 0, "end_ns": 1000, "running_ns": 700 + 100 * skew,
                 "pushed_off_ns": 100, "blocked_ns": 200}],
    "events": [{"t_ns": 10, "thread": "t1", "kind": "blocked", "dur_ns": 200}],
    "reductions": [],
}
print(json.dumps(rows[table]))
'''


# ---- --self-test for who ended a wait: tables made up from a made-up truth ----

def made_up_truth():
    """One wait or a few of each kind, in two processes, with the clocks 1 s apart from the profiler's."""
    waits, at = [], 5_000_000_000

    def add(phase, tid, how, waker=0, addr=0, pid=100, length=10_000_000, **more):
        nonlocal at
        w = {"phase": phase, "pid": pid, "tid": tid, "how": how, "waker": waker, "addr": addr,
             "from": at, "to": at + length, "wfrom": 0, "wto": 0, **more}
        if how in WOKEN:
            w["wfrom"], w["wto"] = at + length - 30_000, at + length - 20_000
        waits.append(w)
        at += length + 1_000_000

    for _ in range(2):
        add("static", 101, "thread", 102, 0x1000, fn="release_a", name=["lock_a", 0])
        add("heap", 103, "thread", 104, 0x9000, fn="release_b", name=None)
        add("field", 103, "thread", 104, 0x2040, fn="release_b", name=["box", 64])
        add("join", 101, "thread exit", 105, 0x7000)
        add("child", 101, "child exit", 200)
        add("timeout", 101, "timeout")
        add("eintr", 101, "signal", 0, 0x3000, name=["sem", 0])
        add("child_side", 201, "thread", 101, 0x1000, pid=200, fn="release_a", name=["lock_a", 0])
    for k in range(40):
        add("hot1", 101 + k % 2, "thread", 102 - k % 2, 0x4000, length=20_000, fn="release_a")
    return {"waits": waits}


def made_up_tables(truth, change):
    """The tables a profiler that is always right would give, then what change(tables) does to them."""
    base = 4_000_000_000  # the program's clock at the run's start
    tids = sorted({w[k] for w in truth["waits"] for k in ("tid", "waker") if w[k]})
    thread = {tid: f"t{i + 1}" for i, tid in enumerate(tids)}
    functions = sorted({w["fn"] for w in truth["waits"] if "fn" in w})
    words = list(dict.fromkeys((w["pid"], w["addr"]) for w in truth["waits"] if w["addr"] and w["how"] != "thread exit"))
    lock = {k: f"l{i + 1}" for i, k in enumerate(words)}
    pids = sorted({w["pid"] for w in truth["waits"]})
    events = []
    for w in truth["waits"]:
        woken = w["how"] in WOKEN
        events.append({
            "t_ns": w["from"] - base + 2_000, "thread": thread[w["tid"]], "kind": "blocked",
            "dur_ns": w["to"] - w["from"] - 4_000, "wait": "w1", "how": w["how"],
            "woken_by": thread[w["waker"]] if woken else None,
            "woken_at": w["wfrom"] - base + 1_000 if woken else None,
            "waker_function": f"f{functions.index(w['fn']) + 1}" if "fn" in w else None,
            "lock": lock.get((w["pid"], w["addr"])) if w["how"] != "thread exit" else None})
    named = {(w["pid"], w["addr"]): w.get("name") for w in truth["waits"] if "name" in w}
    t = {
        "threads": [{"id": i, "tid": tid} for tid, i in thread.items()],
        "functions": [{"id": f"f{i + 1}", "name": f"made.{n}"} for i, n in enumerate(functions)],
        "processes": [{"id": f"p{i + 1}", "pid": p} for i, p in enumerate(pids)],
        "events": events, "reductions": [],
        "locks": [{"id": i, "process": f"p{pids.index(k[0]) + 1}", "address": k[1],
                   "name": f"{named[k][0]}+{named[k][1]:#x}" if named.get(k) else None} for k, i in lock.items()],
    }
    change(t)
    # the sums are taken from the events as changed
    sums = {}
    for e in t["events"]:
        n = sums.setdefault((e["wait"], e["how"], e["waker_function"], e["lock"]), [0, 0, 0])
        n[0], n[1], n[2] = n[0] + 1, n[1] + e["dur_ns"], max(n[2], e["dur_ns"])
    t.setdefault("wakes", [{"wait": k[0], "how": k[1], "function": k[2], "lock": k[3], "count": n[0],
                            "total_ns": n[1], "max_ns": n[2]} for k, n in sums.items()])
    t.setdefault("wait_times", [{"wait": "w1", "count": len(t["events"])}])
    for r in t["locks"]:
        mine = [e["dur_ns"] for e in t["events"] if e["lock"] == r["id"]]
        r.setdefault("waits", len(mine))
        r.setdefault("total_ns", sum(mine))
    return Tables(t.__getitem__)


def self_test_wakes(expect, verdicts):
    truth = made_up_truth()
    counts = {p: None if p in MANY_WAKERS else 2 for p in dict.fromkeys(w["phase"] for w in truth["waits"])}

    def run(change):
        return verdicts(check_wakes, "x", Result(0, "", "", [truth], made_up_tables(truth, change), None), counts)

    n, out = run(lambda t: None)
    if n:
        print(out)
    expect("wakes that agree", n == 0 and "hot1 share answered | truth - | measured 100.0 %" in out)

    def event(phase, **fields):
        def change(t):
            i = next(i for i, w in enumerate(truth["waits"]) if w["phase"] == phase)
            t["events"][i].update(fields)
        return change

    def table(name, change_rows):
        def change(t):
            made = made_up_tables(truth, lambda _: None)
            t[name] = [dict(r) for r in made[name]]
            change_rows(t[name])
        return change

    def two_locks(rows):
        rows[0]["name"] = "lock_a+0x8"

    ok = run(event("hot1", how="one of several", woken_by=None, woken_at=None, waker_function=None))
    expect("one of several under many wakers", ok[0] == 0 and "measured 97.5 %" in ok[1])
    other = made_up_tables(truth, lambda _: None)["threads"][-1]["id"]
    for what, change, says in (
        ("a wrong thread", event("static", woken_by=other), "static wrong or missing thread"),
        ("a wrong thread among many wakers", event("hot1", woken_by=other), "hot1 wrong or missing thread"),
        ("a time outside the call", event("static", woken_at=1), "static woken_at outside"),
        ("a wrong function", event("static", waker_function="f2"), "static wrong waker_function"),
        ("an unanswered wait with one waker",
         event("heap", how="not traced", woken_by=None, woken_at=None, waker_function=None), "heap unanswered"),
        ("a timeout with a waker", event("timeout", woken_by="t1"), "timeout wrong"),
        ("a timeout taken for a wake", event("timeout", how="thread"), "timeout wrong how"),
        ("a missing event", lambda t: t["events"].pop(0), "static waits with an event"),
        ("a wait with no how", event("static", how=None), "static waits blocked with no"),
        ("two words under one lock", event("heap", lock="l1"), "no one lock"),
        ("a child's wait with a lock", event("child", lock="l1"), "lock where there is none"),
        ("a wrong name", table("locks", two_locks), "named wrongly"),
        ("a wrong sum", table("wakes", lambda r: r[0].update(count=r[0]["count"] + 1)), "do not sum the events"),
        ("more wakes than waits", table("wait_times", lambda r: r[0].update(count=1)), "more in wakes"),
        ("a lock's wrong total", table("locks", lambda r: r[0].update(total_ns=1)), "waits and total_ns"),
    ):
        n, out = run(change)
        failed = [x for x in out.splitlines() if x.endswith("| FAIL")]
        expect(f"wakes: {what}", any(says in x for x in failed))


def self_test():
    global failures
    wrong = []

    def expect(what, ok):
        print(f"self-test: {what}: {'ok' if ok else 'FAIL'}")
        if not ok:
            wrong.append(what)

    def verdicts(check, *args):
        global failures
        before, out, failures = failures, io.StringIO(), 0
        real, sys.stdout = sys.stdout, out
        try:
            guarded("x", check, *args)
        finally:
            sys.stdout = real
        n, failures = failures, before
        return n, out.getvalue()

    want = [{"a": 1, "b": "x", "c": None}]
    for label, text in (("JSON objects", '[{"a":1,"b":"x","c":null}]'),
                        ("JSON columns and rows", '{"columns":["a","b","c"],"rows":[[1,"x",null]]}'),
                        ("CSV", "a,b,c\n1,x,\n")):
        expect(f"rows from {label}", parse_rows(text) == want)

    def tables(share_b=0.4, events=None, stack="exact"):
        base = 1_000_000_000
        t = {
            "functions": [{"id": "f1", "name": "split.part_a"}, {"id": "f2", "name": "x::part_b"}],
            "cpu": [{"function": "f1", "self_share": 1 - share_b, "total_share": 1 - share_b}, {"function": "f2", "self_share": share_b, "total_share": share_b}],
            "threads": [{"id": "t1", "tid": 7, "running_ns": 1_000_000}],
            "waits": [{"id": "w1", "place": "nap_long < main"}, {"id": "w2", "place": "nap_short < main"}],
            "events": events or [{"t_ns": 5 + 0, "thread": "t1", "kind": "blocked", "dur_ns": 100_000_000, "wait": "w1"},
                                 {"t_ns": 5 + base // 5, "thread": "t1", "kind": "blocked", "dur_ns": 2_000_000,
                                  "wait": "w2"}],
            "wait_times": [{"wait": "w1", "count": 1, "total_ns": 100_000_000, "stack_is": stack},
                           # a short sleep is placed by the last sample, never exactly
                           {"wait": "w2", "count": 1, "total_ns": 2_000_000, "stack_is": "last sample before"}],
            "wait_lengths": [{"wait": "w1", "count": 1}, {"wait": "w2", "count": 1}],
        }
        return Tables(t.__getitem__)

    def result(tabs, truth=()):
        return Result(0, "", "", list(truth), tabs, None)

    expect("shares that agree", verdicts(shares, "x", result(tables()), {"part_a": 60, "part_b": 40})[0] == 0)
    expect("shares 5 points off", verdicts(shares, "x", result(tables(0.45)), {"part_a": 60, "part_b": 40})[0] == 2)
    truth = {"lifetime_ns": 1_000_000_000, "threads": [],
             "stops": [[7, "nap_long", 1000, 100_000_100], [7, "nap_short", 200_001_000, 2_000_100]]}
    n, out = verdicts(check_waits, result(tables(), [truth]))
    # the four places include two this thread never used; zero stops of them is right
    expect("waits that agree", n == 0)
    lost = tables().__getitem__("events")[:1]
    n, out = verdicts(check_waits, result(tables(events=lost), [truth]))
    expect("a stop that is missing", n > 0 and "stops found" in out)
    swapped = [dict(e, wait="w1") for e in tables()["events"]]
    n, out = verdicts(check_waits, result(tables(events=swapped), [truth]))
    expect("a stop with the wrong place", any("right place" in x and x.endswith("FAIL") for x in out.splitlines()))

    self_test_wakes(expect, verdicts)

    with tempfile.TemporaryDirectory() as d:
        fake = Path(d) / "bloodhound"
        fake.write_text(FAKE)
        fake.chmod(0o755)
        for skew, label in (("0", "agrees"), ("1", "is skewed")):
            os.environ.update(BLOODHOUND=f"{sys.executable} {fake}", FAKE_SKEW=skew)
            total = 0
            for check, args in ((direct_and_profiled, ("exit7", 7)), (direct_and_profiled, ("segv", -11)),
                                (signalled, ("x", "catch", [(signal.SIGTERM, "got 15\n")], 3,
                                             "ready PID\ngot 15\n")),
                                (case_missing, ())):
                n, out = verdicts(check, *args)
                total += n
                if skew == "0" and n:
                    print(out)
            expect(f"a stand-in that {label}", (total == 0) if skew == "0" else total >= 3)
    sys.exit(1 if wrong else 0)


def waiting(name):
    """Says so and returns True for a case that needs what bloodhound does not record yet."""
    if name not in WAKE_CASES or WAKES:
        return False
    print(f"known: not checked: {name} (waiting for the feature: WAKES in scripts/known/check.py)")
    return True


def gate():
    global judging
    for name in CASES:
        if waiting(name) or name == "repeat_equal":
            continue
        judging = name not in LEFT_OUT
        guarded(name, CASES[name])
    print(f"known: {passed} checks held, {failures} failed, {len(known)} known misses, {len(unjudged)} checks left out "
          f"({' and '.join(LEFT_OUT)}: {unjudged.count(False)} of them outside their limits)")
    for name in known:
        print(f"known: known miss: {name}")
    sys.exit(1 if failures else 0)


def main():
    args = sys.argv[1:]
    if args == ["gate"]:
        gate()
    if args == ["--list"]:
        print(" ".join(CASES))
    elif args == ["--self-test"]:
        self_test()
    elif args and args[0] == "--truth":
        for name in ([*PROGRAMS, *WAKE_PROGRAMS] if args[1:] in ([], ["all"]) else args[1:]):
            guarded(name, oracle, name)
    elif args:
        for name in (CASES if args == ["all"] else args):
            if args == ["all"] and waiting(name):
                continue
            if name not in CASES:
                sys.exit(f"check.py: no program {name}; one of: {' '.join(CASES)}")
            guarded(name, CASES[name])
    else:
        sys.exit(__doc__)
    sys.exit(1 if failures or known else 0)


if __name__ == "__main__":
    main()
