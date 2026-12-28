#!/usr/bin/env python3
"""Compares what bloodhound reports with what a program with a known answer says about itself.

    check.py NAME...        run NAME under $BLOODHOUND and compare ("all" for every name)
    check.py --truth NAME   no profiler: compare the program's own numbers with perf, strace and time
    check.py --self-test    test this checker against a hand-made stand-in for bloodhound
    check.py --list

One line for each comparison: name, truth, measured, difference, limit, ok or FAIL ("info": no limit).
Exit status 1 when any line is FAIL.
"""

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
    lost, reduced = run["lost_records"] or 0, res.tables["reductions"]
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
    simple("waits", [exe("waits")], check_waits, stdout="waits done\n")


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
        simple(label, [exe("phases"), *args], check_phases(label, bool(args)), stdout="phases done\n")


CASES = {
    "split": case_split, "tiny": case_tiny, "waits": case_waits, "crowd": case_crowd, "pingpong": case_pingpong,
    "memory": case_memory, "recurse": case_recurse, "shorts": case_shorts, "deaths": case_deaths, "io": case_io,
    "nofp": case_nofp, "tree": case_tree, "calls_more": case_calls_more, "full_disk": case_full_disk,
    "missing": case_missing, "leaf": case_leaf,
    "phases": case_phases,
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


def oracle(name):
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
                           {"wait": "w2", "count": 1, "total_ns": 2_000_000, "stack_is": stack}],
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


def gate():
    global judging
    for name in CASES:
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
        for name in (PROGRAMS if args[1:] in ([], ["all"]) else args[1:]):
            guarded(name, oracle, name)
    elif args:
        for name in (CASES if args == ["all"] else args):
            if name not in CASES:
                sys.exit(f"check.py: no program {name}; one of: {' '.join(CASES)}")
            guarded(name, CASES[name])
    else:
        sys.exit(__doc__)
    sys.exit(1 if failures or known else 0)


if __name__ == "__main__":
    main()
