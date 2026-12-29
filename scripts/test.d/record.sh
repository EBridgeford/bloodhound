#!/usr/bin/env bash
# bh_record on the running kernel: records the programs with known answers through bh_record_tool and compares the
# run directory with what each program says about itself. Skips where an ordinary user may not open kernel events.
set -euo pipefail
cd "$(dirname "$0")/../.."

fail() { echo "record: FAIL: $*" >&2; exit 1; }

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "record: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi
# A long recording made up, without the kernel: 300,000 short threads and processes. What the recorder holds must
# not grow with the threads and table epochs gone by.
loaded() {
    blood build bh_record_tool.main --release -o "$1/rt" >"$1/build.log" 2>&1 || { cat "$1/build.log"; fail "build"; }
    "$1/rt" load "$1/load" 300000 >"$1/load.out" || fail "load"
    awk 'NR > 1 && $1 == 20000 { t = $1; m = $2; e = $3 }
         NR > 1 { last_t = $1; last_m = $2; last_e = $3; bytes = $4 }
         END {
             grew = last_m - m
             printf "record: ok: load: %d threads, %d epochs: %.1f MB held, grew %.1f kB per 1,000 threads and %.1f kB per epoch after 20,000; stacks %.0f bytes a thread\n",
                 last_t, last_e, last_m / 1e6, grew / 1e3 / ((last_t - t) / 1000), grew / 1e3 / (last_e - e), bytes / last_t
             exit !(grew < 2000000 && last_e - e >= 8)
         }' "$1/load.out" || { cat "$1/load.out" | tail -20; fail "memory grows with a long recording"; }
}
command -v python3 >/dev/null || { echo "record: skipped: no python3 for the checker"; exit 0; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
loaded "$work"
scripts/known/build >"$work/known.log" 2>&1 || { cat "$work/known.log"; fail "known programs"; }
python3 -I - "$work" "$PWD/out/known" <<'EOF'
import json, os, signal, subprocess, sys, time

work, known = sys.argv[1], sys.argv[2]
home = os.path.join(work, "home")
failures = []
SAMPLE, PUSHED, TRACED, OUTSIDE, LAST = 0, 1, 2, 3, 4

def check(ok, what):
    if not ok:
        failures.append(what)
        print("record: FAIL:", what)
    return ok

def note(what):
    print("record: ok:" if not what.startswith("!") else "record:", what.lstrip("!"))

def record(name, program, flags=(), truth=False, send=None):
    out = os.path.join(work, name + ".json")
    env = dict(os.environ)
    path = os.path.join(work, name + ".truth")
    if truth:
        env["KNOWN_TRUTH"] = path
    argv = [os.path.join(work, "rt"), home, out, *flags, "--", *program]
    p = subprocess.Popen(argv, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    said = []
    if send:
        for wanted, sig in send:
            line = p.stdout.readline()
            while line and wanted not in line:
                said.append(line)
                line = p.stdout.readline()
            said.append(line)
            time.sleep(0.1)
            p.send_signal(sig)
    stdout, stderr = p.communicate(timeout=300)
    stdout = "".join(said) + stdout
    with open(out) as f:
        r = json.load(f)
    r["exit"], r["stdout"], r["stderr"] = p.returncode, stdout, stderr
    if truth:
        with open(path) as f:
            r["truth"] = [json.loads(l) for l in f]
    return r

def sound(r, name):
    """what every recorded run must satisfy"""
    check(r["finished"] and r["cut"] == "" and r["problem"] == "", f"{name}: run not whole: {r['cut']} {r['problem']}")
    check(r["lost"] == 0, f"{name}: {r['lost']} records lost")
    worst, at = 0.0, None
    for t in r["threads"]:
        life = t["end_ns"] - t["start_ns"]
        parts = t["run_ns"] + t["blocked_ns"] + t["pushed_ns"]
        off = abs(life - parts)
        # a microsecond is below what two records can say
        if off > max(life // 100, 1000) and off > worst:
            worst, at = off, (t["tid"], life, parts)
    check(at is None, f"{name}: running + blocked + pushed off is not the life of a thread (tid, life, sum): {at}")
    check(r["unmatched"] == 0, f"{name}: {r['unmatched']} switch records without a partner")

# symbols of one file, by offset in it
segments = {}
def names(path, offsets):
    if path not in segments:
        loads = []
        for l in subprocess.run(["readelf", "-lW", path], capture_output=True, text=True).stdout.split("\n"):
            w = l.split()
            if w and w[0] == "LOAD":
                loads.append((int(w[1], 16), int(w[2], 16), int(w[4], 16)))
        segments[path] = loads
    out = []
    for off in offsets:
        for o, v, n in segments[path]:
            if o <= off < o + n:
                got = subprocess.run(["llvm-symbolizer", "--obj=" + path, "--functions=linkage", "--inlines", hex(v + off - o)],
                                     capture_output=True, text=True).stdout.split("\n")
                out.extend(got[0::2])
    return out

def places(r, site, program):
    s = r["sites"][site]
    offs = [f["offset"] for f in s["stack"] if f["file"] and r["files"][f["file"] - 1] == program]
    return names(program, offs)

# --- waits of known length
prog = os.path.join(known, "waits")
# a short program: its locks are traced only when asked for
r = record("waits", [prog], truth=True, flags=["--full"])
check(r["exit"] == 0 and r["stdout"] == "waits done\n", f"waits: exit {r['exit']}, output {r['stdout']!r}")
sound(r, "waits")
truth = r["truth"][0]
tids = {i: t["tid"] for i, t in enumerate(r["threads"])}
found, kinds, placed, wrong, errors = 0, {}, 0, [], []
used = set()
for tid, place, start, dur in truth["stops"]:
    start -= r["start_mono_ns"]
    best = None
    for k, w in enumerate(r["waits"]):
        if k not in used and tids[w["thread"]] == tid and start - 1000000 <= w["t_ns"] <= start + dur:
            if best is None or w["dur_ns"] > r["waits"][best]["dur_ns"]:
                best = k
    if best is None:
        continue
    used.add(best)
    w = r["waits"][best]
    found += 1
    errors.append(dur - w["dur_ns"])
    kinds[(place, w["kind"])] = kinds.get((place, w["kind"]), 0) + 1
    if w["kind"] in (TRACED, OUTSIDE):
        if place in places(r, w["site"], prog):
            placed += 1
        else:
            wrong.append((place, w["kind"], places(r, w["site"], prog)))
errors.sort()
check(found == len(truth["stops"]), f"waits: {found} of {len(truth['stops'])} stops found")
check(all(-200000 <= e <= max(2000000, 0) for e in errors[:int(len(errors) * 0.95)]) and errors[0] > -200000,
      f"waits: recorded lengths against the program's (ns, least, median, most): {errors[:1]} {errors[len(errors)//2:][:1]} {errors[-1:]}")
check(not wrong, f"waits: exact stacks without the place: {wrong[:4]}")
exact_locks = sum(n for (p, k), n in kinds.items() if p.startswith("lock") and k == TRACED)
check(exact_locks >= 54, f"waits: only {exact_locks} of 55 lock waits have the traced stack: {kinds}")
outside_naps = kinds.get(("nap_long", OUTSIDE), 0)
check(outside_naps == 5, f"waits: {outside_naps} of 5 long sleeps read from outside: {kinds}")
note(f"waits: {found} stops found, length short of the program's by median {errors[len(errors)//2] // 1000} us, "
     f"most {errors[-1] // 1000} us; {placed} exact stacks name the place")
note(f"!waits: by place and kind (2 traced, 3 outside, 4 last sample): {sorted(kinds.items())}")

# --- exits, signals, output
for mode, status in [("exit7", 7), ("term", 143), ("abort", 134), ("segv", 139)]:
    r = record(mode, [os.path.join(known, "deaths"), mode])
    check(r["exit"] == status, f"deaths {mode}: exit {r['exit']}, not {status}")
    check(r["stdout"].startswith("ready ") and f"deaths: {mode} on stderr" in r["stderr"], f"deaths {mode}: output")
    sound(r, "deaths " + mode)
r = record("catch", [os.path.join(known, "deaths"), "catch"], send=[("ready", signal.SIGTERM)])
check(r["exit"] == 3 and "got 15" in r["stdout"], f"SIGTERM not forwarded: exit {r['exit']} {r['stdout']!r}")
sound(r, "catch")
r = record("twice", [os.path.join(known, "deaths"), "ignore-once"], send=[("ready", signal.SIGINT), ("ignored", signal.SIGHUP)])
check("ignored" in r["stdout"], f"SIGINT not forwarded: {r['stdout']!r}")
r = record("quit", [os.path.join(known, "deaths"), "forever"], send=[("ready", signal.SIGQUIT)])
check(r["exit"] == 131 and r["finished"], f"SIGQUIT: exit {r['exit']}, finished {r['finished']}")
note("exit codes 7, 143, 134, 139 and forwarded SIGTERM, SIGINT, SIGQUIT")

# --- many threads, many processes
r = record("threads", [os.path.join(known, "shorts"), "threads", "5000"], truth=True)
check(r["exit"] == 0, f"5,000 threads: exit {r['exit']}")
sound(r, "5,000 threads")
check(len(r["threads"]) == 5001, f"5,000 threads: {len(r['threads'])} recorded")
t = r["truth"][0]
ran = sum(x["run_ns"] for x in r["threads"])
own = t["own_ns"] + t["main_ns"]
check(abs(ran - own) <= own * 0.05, f"5,000 threads: running {ran} against the program's CPU {own}")
note(f"5,000 threads: running {ran / own:.4f} of the program's own CPU clocks, {r['samples']} samples, "
     f"stored {r['stored_bytes'] / 1e6:.1f} MB, recorder CPU {r['own_cpu_ns'] / 1e6:.0f} ms of {(r['user_ns'] + r['kernel_ns']) / 1e6:.0f}")

r = record("procs", [os.path.join(known, "shorts"), "procs", "1000"], truth=True)
check(r["exit"] == 0, f"1,000 processes: exit {r['exit']}")
sound(r, "1,000 processes")
check(len(r["processes"]) == 1001, f"1,000 processes: {len(r['processes'])} recorded")
root = r["processes"][0]["pid"]
check(all(p["ppid"] == root and p["end_ns"] >= p["start_ns"] for p in r["processes"][1:]), "1,000 processes: parents or ends")
note("1,000 processes with parents")

# programs that are exec'd and end at once, as in a build
r = record("execs", ["sh", "-c", "i=0; while [ $i -lt 300 ]; do env true $i; i=$((i+1)); done"])
sound(r, "300 short programs")
trues = [p for p in r["processes"] if p["name"] == "true"]
named = [p for p in trues if p["args"][:1] == ["true"] and p["exe"]]
check(len(trues) == 300, f"300 short programs: {len(trues)} recorded")
check(len(named) >= 270, f"300 short programs: arguments of only {len(named)}")
note(f"300 short programs: arguments read for {len(named)}")

r = record("left", ["sh", "-c", "sleep 3 & exit 0"])
check(r["left_running"] == 1, f"background child: left_running {r['left_running']}")
sound(r, "background child")

r = record("crowd", [os.path.join(known, "crowd")], truth=True)
sound(r, "crowd")
pushed = sum(x["pushed_ns"] for x in r["threads"])
blocked = sum(x["blocked_ns"] for x in r["threads"][1:])
check(pushed > 4 * blocked, f"crowd: waiting for a CPU {pushed} counted as blocked {blocked}")
note(f"crowd: {pushed / 1e9:.1f} s pushed off against {blocked / 1e9:.2f} s blocked")

# --- both ways of getting a stack must agree
same = differ = 0
for name, program in [("check-waits", [prog]), ("check-ping", [os.path.join(known, "pingpong")])]:
    r = record(name, program, flags=["--full", "--check"])
    sound(r, name)
    same, differ = same + r["same"], differ + r["differ"]
check(same > 0 and differ == 0, f"outside reads against traced stacks: {same} same, {differ} differ")
note(f"outside reads against traced stacks: {same} same, {differ} differ")

r = record("calls", [prog], flags=["--calls"])
sound(r, "--calls")
check(r["exit"] == 0, "--calls: exit")
calls = [s for s in r["sites"] if s["what"] == 5]
slept = sum(s["n"] for s in calls if s["call"] in (35, 230))
check(slept == 160, f"--calls: {slept} sleeps counted, the program makes 160 (105 naps and 55 while holding)")
note(f"--calls: {sum(s['n'] for s in calls)} calls at {len(calls)} places")

# --- programs built without frame pointers: callers come from copies of the stack
def under(r, program, name):
    """the share of the samples' weight whose stack holds the function `name`"""
    total = got = 0
    for i, s in enumerate(r["sites"]):
        if s["what"] != SAMPLE:
            continue
        total += s["ns"]
        if any(name in n for n in places(r, i, program)):
            got += s["ns"]
    return got / total if total else 0.0

def counter(r, name):
    return next((c["value"] for c in r["counters"] if c["name"] == name), None)

def frameless(label, program, args, want, cut=0):
    path = os.path.join(known, program)
    r = record(label, [path, *args], truth=True)
    check(r["exit"] == 0, f"{label}: exit {r['exit']}")
    sound(r, label)
    # one in a thousand may be: a sample in start-up code that no table describes. It is counted, not guessed.
    few = max(1, r["samples"] // 1000)
    check(cut <= counter(r, "cut_stacks") <= cut + few, f"{label}: cut_stacks {counter(r, 'cut_stacks')}, not {cut}")
    check(counter(r, "joined_stacks") == 0, f"{label}: joined_stacks {counter(r, 'joined_stacks')}, though every stack fits the copy")
    t = r["truth"][0]
    got = {f: under(r, path, f) for f in want}
    for f, ns in want.items():
        truth = t["under" if f in t.get("under", {}) else "funcs"][f] / t["cpu_ns"]
        check(abs(got[f] - truth) <= 0.02, f"{label}: {f} is on {got[f]:.3f} of the sampled stacks, truth {truth:.3f}")
    note(f"{label}: " + ", ".join(f"{f} {v:.3f}" for f, v in got.items()) + f", {r['samples']} samples, recorder CPU {r['own_cpu_ns'] / 1e6:.0f} ms")
    return r

frameless("nofp", "nofp", [], {"outer_1": 0, "outer_2": 0})
frameless("deep", "frameless", ["deep"], {"foot": 0})
frameless("alloca", "frameless", ["alloca"], {"over_sized": 0})
frameless("signal", "frameless", ["signal"], {"raising": 0})
frameless("thread", "frameless", ["thread"], {"thread_body": 0})
frameless("cpp", "frameless-cpp", [], {"over_all": 0})
r = record("rust-release", [os.path.join(known, "split-rs-nofp")], truth=True)
sound(r, "rust release without frame pointers")
check(counter(r, "cut_stacks") <= max(1, r["samples"] // 1000), f"rust release: cut_stacks {counter(r, 'cut_stacks')}")
path = os.path.join(known, "split-rs-nofp")
check(under(r, path, "main") >= 0.97, f"rust release: main is on {under(r, path, 'main'):.3f} of the sampled stacks")
note(f"rust release: main on {under(r, path, 'main'):.3f} of the sampled stacks")

# a small leaf without a frame: its caller is on the stack, not in the frame pointer chain
def frames_of(r, site, program):
    """the function of each frame, innermost first, inlined ones folded into it"""
    out = []
    for f in r["sites"][site]["stack"]:
        inside = names(program, [f["offset"]]) if f["file"] and r["files"][f["file"] - 1] == program else []
        inside = [n for n in inside if n]
        out.append(inside[-1] if inside else "")
    return out

def base(name):
    return name.split("::")[-1]

for program in ("leaf-c", "leaf-rs"):
    path = os.path.join(known, program)
    r = record(program, [path], truth=True)
    check(r["exit"] == 0 and r["stdout"] == "leaf done\n", f"{program}: exit {r['exit']}, output {r['stdout']!r}")
    sound(r, program)
    callers = {}
    for i, s in enumerate(r["sites"]):
        if s["what"] != SAMPLE:
            continue
        f = [base(x) for x in frames_of(r, i, path)]
        if len(f) > 1 and f[0] == "leaf":
            callers[f[1]] = callers.get(f[1], 0) + s["ns"]
    total = sum(callers.values()) or 1
    under_truth = r["truth"][0]["under"]
    # a sample whose caller could not be proved has none, and is counted
    unproved = callers.pop("", 0) / (r["cpu_ns"] if "cpu_ns" in r else total)
    check(unproved == 0 or counter(r, "callers_unproved") > 0, f"{program}: a missing caller that was not counted")
    check(unproved <= 0.002, f"{program}: {unproved:.4f} of the leaf's time without a caller")
    total = sum(callers.values()) or 1
    check(set(callers) == set(under_truth), f"{program}: direct callers of leaf {sorted(callers)}")
    for f, ns in under_truth.items():
        truth = ns / sum(under_truth.values())
        check(abs(callers.get(f, 0) / total - truth) <= 0.02, f"{program}: {f} calls {callers.get(f, 0) / total:.3f} of leaf, truth {truth:.3f}")
    note(f"{program}: " + ", ".join(f"{f} {v / total:.3f}" for f, v in sorted(callers.items()))
         + f", {r['samples']} samples, callers_unproved {counter(r, 'callers_unproved')}")

# the same for a system call made by a leaf itself
path = os.path.join(known, "leaf-c")
r = record("leaf-waits", [path, "waits"], flags=["--full"])
sound(r, "leaf waits")
waits = {}
for w in r["waits"]:
    f = frames_of(r, w["site"], path)
    if w["kind"] == TRACED and f[:1] == ["raw_wait"]:
        waits[f[1]] = waits.get(f[1], 0) + 1
# on a busy machine a few waits are read from outside instead and have another kind
check(set(waits) == {"wait_a", "wait_b"} and sum(waits.values()) >= 95, f"leaf waits: direct callers of the traced call {waits}")
note(f"traced calls made in a function without a frame: {waits}")

# a frame larger than the copy: cut, counted, never guessed
r = record("big", [os.path.join(known, "frameless"), "big"], truth=True)
sound(r, "big frame")
check(counter(r, "cut_stacks") >= 0.95 * r["samples"] > 0, f"big frame: {counter(r, 'cut_stacks')} of {r['samples']} stacks cut")
check(under(r, os.path.join(known, "frameless"), "main") <= 0.05, "big frame: callers shown that were not in the copy")

# programs with frame pointers are recorded as before
for name, program in [("split-c", "split-c"), ("waits-fp", "waits")]:
    r = record(name, [os.path.join(known, program)])
    check(counter(r, "cut_stacks") is None, f"{name}: judged to have no frame pointers")

# lock waits several calls deep: exact, named, and never different from a read from outside
path = os.path.join(known, "frameless")
r = record("locks", [path, "locks"], flags=["--full", "--check"], truth=True)
sound(r, "lock waits")
check(r["differ"] == 0 and r["same"] > 0, f"lock waits: {r['same']} same, {r['differ']} differ against reads from outside")
waits = {}
for w in r["waits"]:
    if w["kind"] == TRACED:
        stack = places(r, w["site"], path)
        for chain in ("short", "long"):
            if f"take_{chain}" in stack:
                waits[chain] = waits.get(chain, 0) + 1
                check(all(f"{chain}_{i}" in stack for i in range(1, 5)) and "main" in stack, f"lock waits: traced stack {stack}")
check(waits.get("short", 0) >= 95 and waits.get("long", 0) == 5, f"lock waits with an exact stack: {waits}")
note(f"lock waits without frame pointers: {waits} exact, {r['same']} same and {r['differ']} differ from outside reads, {r['partial_stacks']} cut")

sys.exit(1 if failures else 0)
EOF

# Recordings at the same time share the limit on locked memory. Buffers shrink; no CPU may be left out in silence, which
# would lose mappings (no names) and count running time as time off a CPU.
blood build bloodhound.main --release -o "$work/bh" >"$work/build.log" 2>&1 || { cat "$work/build.log"; fail "build"; }
for _ in 1 2 3 4 5 6; do BLOODHOUND_HOME="$work/many" "$work/bh" run sleep 4 2>/dev/null & done
sleep 0.7
together=$(BLOODHOUND_HOME="$work/together" KNOWN_TRUTH=/dev/null "$work/bh" run out/known/nofp 2>&1 >/dev/null)
wait
# from the saved run: the summary gives one row of a call chain, which need not be this one
named=$(BLOODHOUND_HOME="$work/together" "$work/bh" query --json "SELECT f.name FROM cpu c JOIN functions f ON f.id = c.function WHERE f.name = 'outer_1' AND c.total_share BETWEEN 0.05 AND 0.95" 2>&1) || true
grep -q "outer_1" <<< "$named" || { echo "record: FAIL: no names with other recordings running: $together $named"; exit 1; }
echo "record: passed"
