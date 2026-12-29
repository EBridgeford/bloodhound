#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.10"
# dependencies = ["zstandard"]
# ///
"""Decode run directories from the format's description (pkg/runlog/README.md), with nothing of ours, and
compare with what bh_runlog reads.

usage: check_runlog.py TOOL [DIR...]
       check_runlog.py TOOL --kill N [SEED]
TOOL is a built bh_runlog_tool. Without DIR it makes random runs (whole, killed, cut and damaged) itself.
With --kill it kills a writer (kill -9) at N random moments and checks what each leaves.
"""
import json
import os
import random
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time

import zstandard

NO_SITE = 0xFFFFFFFF
M64 = (1 << 64) - 1
SAMPLE, PUSHED, WAIT_TRACED, WAIT_LAST, CALL, FAULT = 0, 1, 2, 4, 5, 9
PENDING_FILE = 0xFFFFFFFF
THREAD_MAX = 1 << 22
DICT_MAX = 131072

CRC = []
for i in range(256):
    c = i
    for _ in range(8):
        c = (c >> 1) ^ (0x82F63B78 if c & 1 else 0)
    CRC.append(c)


def crc32c(data):
    c = 0xFFFFFFFF
    for x in data:
        c = CRC[(c ^ x) & 255] ^ (c >> 8)
    return c ^ 0xFFFFFFFF


def frames(data):
    """the zstd frames stored one after another, each decompressed"""
    out = []
    while data:
        d = zstandard.ZstdDecompressor().decompressobj()
        out.append(d.decompress(data))
        assert d.eof, "incomplete zstd frame"
        data = d.unused_data
    return out


def header(data, at):
    """(kind, stored, raw, crc) of the section header at `at`, or None"""
    if len(data) - at < 16 or data[at:at + 2] != b"BH" or data[at + 3] != 0:
        return None
    stored, raw, crc = (int.from_bytes(data[at + i:at + i + 4], "little") for i in (4, 8, 12))
    if not 1 <= data[at + 2] <= 12:
        return None
    return data[at + 2], stored, raw, crc


def sections(data):
    """(kind, content) of `stacks` until the end or the first section that is not whole"""
    at = 0
    while head := header(data, at):
        kind, stored, raw, crc = head
        body = data[at + 16:at + 16 + stored]
        if len(body) != stored or crc32c(body) != crc:
            return
        parts = frames(body)
        assert len(parts) == 1 and len(parts[0]) == raw, "raw size"
        yield kind, parts[0]
        at += 16 + stored


def blocks_of(data):
    """(head, events or None when damaged, offset, size) of an events file, up to the first bad head"""
    at = 0
    while head := header(data, at):
        kind, stored, raw, crc = head
        body = data[at + 16:at + 16 + stored]
        if kind != 3 or len(body) != stored or stored < 8:
            return
        n = int.from_bytes(body[:4], "little")
        if n > stored - 8 or crc32c(body[4:4 + n]) != int.from_bytes(body[4 + n:8 + n], "little"):
            return
        b = block_head(body[4:4 + n])
        events = None
        if crc32c(body) == crc:
            (content,) = frames(body[8 + n:])
            assert len(content) == raw, "raw size"
            events = block_events(b, content)
        yield b, events, at, 16 + stored
        at += 16 + stored


class Cur:
    def __init__(self, data):
        self.b, self.i = data, 0

    def byte(self):
        self.i += 1
        return self.b[self.i - 1]

    def int(self):
        v = shift = 0
        while True:
            x = self.byte()
            v |= (x & 127) << shift
            shift += 7
            if x < 128:
                return v

    def diff(self, base):
        z = self.int()
        return (base + ((z >> 1) ^ -(z & 1))) & M64

    def text(self):
        n = self.int()
        self.i += n
        return self.b[self.i - n:self.i].decode()

    def list(self, item):
        return [item() for _ in range(self.int())]

    def site(self):
        return (self.int() - 1) & 0xFFFFFFFF

    def done(self):
        assert self.i == len(self.b), "bytes left over"


def block_head(data):
    h = Cur(data)
    seq, epoch, start = h.int(), h.int(), h.int()
    h.diff(start)
    lo, hi = h.diff(start), h.diff(start)
    n = h.int()
    threads = h.list(lambda: (h.int(), h.int(), h.int()))
    h.done()
    return dict(seq=seq, epoch=epoch, start=start, lo=lo, hi=hi, n=n, threads=threads)


def block_events(b, data):
    """[thread, kind, t, dur, site, blocked] for each event"""
    c = Cur(data)
    threads = []
    for _ in range(c.int()):
        t, k = c.int(), c.int()
        threads += [t] * k
    n, start = b["n"], b["start"]
    assert len(threads) == n
    kinds = [c.byte() for _ in range(n)]
    durs = [c.int() for _ in range(n)]
    events = []
    last = start
    for i in range(n):
        if i == 0 or threads[i] != threads[i - 1]:
            last = start
        t = c.diff(last)
        last = end_of(kinds[i], t, durs[i])
        events.append([threads[i], kinds[i], t, durs[i], 0, 0])
    for e in events:
        e[4] = c.site()
    for e in events:
        if e[1] == CALL:
            e[5] = c.int()
    c.done()
    return events


def end_of(kind, t, dur):
    return t if kind in (SAMPLE, FAULT) else min(M64, t + dur)


def pending(path):
    """what `pending` holds up to the first record that is not whole, or None"""
    try:
        with open(os.path.join(path, "pending"), "rb") as f:
            data = f.read()
    except FileNotFoundError:
        return None
    if len(data) < 64 or data[:8] != b"BHPEND01":
        return None

    def word(at):
        return struct.unpack_from("<Q", data, at)[0]

    used = min(word(32), len(data) - 64)
    p = dict(seq=word(8) & 0xFFFFFFFF, epoch=word(8) >> 32, used=used, file=word(16) & 0xFFFFFFFF,
             node=word(16) >> 32, site=word(24) & 0xFFFFFFFF, files=[], nodes=[], sites=[], threads=[], events=[])
    at, end = 64, 64 + used
    while end - at >= 16:
        a = word(at)
        kind, high = a & 255, a >> 32
        if kind == 1 and end - at >= 40:
            p["events"].append([high, (a >> 8) & 255, word(at + 8), word(at + 16), word(at + 32) & 0xFFFFFFFF, word(at + 24)])
            at += 40
        elif kind == 2:
            p["nodes"].append((high, word(at + 8)))
            at += 16
        elif kind == 3:
            p["sites"].append((high, word(at + 8), (a >> 8) & 255, (a >> 16) & 0xFFFF))
            at += 16
        elif kind == 4:
            p["threads"].append((high, word(at + 8) & 0xFFFFFFFF, word(at + 8) >> 32))
            at += 16
        elif kind == 5 and end - at >= 32:
            n, m = high, word(at + 8)
            size = 32 + (n + m + 7) // 8 * 8
            if size > end - at:
                break
            text = data[at + 32:at + 32 + n + m]
            p["files"].append([text[:n].decode(), text[n:].decode(), word(at + 16), word(at + 24)])
            at += size
        else:
            break
    return p


def decode(path):
    """what a reader of the run at `path` should report, in the shape of `bh_runlog_tool dump`"""
    r = dict(args=[], cwd="", started=0, sampler="", missing=[], files=[], nodes=[[0, 0]], sites=[], threads=[],
             processes=[], reductions=[], losses=[], blocks=[], events=[])
    node_ids, site_ids, buckets, epochs = {}, {}, {}, {}
    slow = []
    seen = {}

    def see(t, tid, pid, lo, hi):
        if t >= THREAD_MAX:
            return
        s = seen.setdefault(t, dict(lo=lo, hi=hi, blocked=0, pushed=0, samples=0, stops=0))
        s.update(tid=tid, pid=pid, lo=min(s["lo"], lo), hi=max(s["hi"], hi))

    def add_node(e, local, a):
        parent = e["nodes"][local]
        if (parent, a) not in node_ids:
            node_ids[(parent, a)] = len(r["nodes"])
            r["nodes"].append([parent, a])
        e["nodes"].append(node_ids[(parent, a)])

    def add_site(e, node, leaf, what, call):
        key = (e["nodes"][node], leaf, what, call)
        if key not in site_ids:
            site_ids[key] = len(r["sites"])
            r["sites"].append([*key, 0, 0, 0, 0])
        e["sites"].append(site_ids[key])

    left = pending(path)

    def epoch(n):
        return epochs.setdefault(n, dict(nodes=[0], sites=[], upto=0, totals=None))

    with open(os.path.join(path, "stacks"), "rb") as f:
        stacks = f.read()
    words, expected, numbers, current = [0], [0], [0], None
    threads, processes = {}, {}
    for kind, content in sections(stacks):
        c = Cur(content)
        if kind == 1:
            version = c.int()
            assert version in (3, 4, 5, 6), "version"
            r["args"] = c.list(c.text)
            r["cwd"], r["started"], r["sampler"] = c.text(), c.int(), c.text()
            c.int(), c.int()
            c.list(c.int)
            r["missing"] = c.list(c.text)
        elif kind == 2:
            number = c.int()
            if number != current:
                current = number
                del numbers[1:]
            e = epoch(number)
            if c.byte():
                del words[1:]
                expected[:] = [0]
                numbers[:] = [0] * len(numbers)
            r["files"] += c.list(lambda: [c.text(), c.text(), c.int(), c.int()])
            first, n = c.int(), c.int()
            assert first == len(e["nodes"]) == len(numbers)
            # each parent is stored as (parent - own number), zig-zag
            parents = [c.diff(first + i) for i in range(n)]
            fresh, a = [], 0
            for _ in range(c.int()):
                a = c.diff(a)
                fresh.append(a)
            fresh.reverse()
            addrs = []
            for local_parent in parents:
                code = c.int()
                p = numbers[local_parent]
                if code == 0:
                    a, k = fresh.pop(), 0
                    if len(words) <= DICT_MAX:
                        k = len(words)
                        words.append(a)
                        expected.append(0)
                else:
                    z = code - 2
                    k = expected[p] if code == 1 else p + ((z >> 1) ^ -(z & 1))
                    assert 0 < k < len(words)
                    a = words[k]
                if k:
                    expected[p] = k
                numbers.append(k)
                addrs.append(a)
                add_node(e, local_parent, a)
            assert not fresh
            first_site, m = c.int(), c.int()
            assert first_site == len(e["sites"])
            nodes, x = [], 0
            for _ in range(m):
                x = c.diff(x)
                nodes.append(x)
            leaves, leaf = [], 0
            for node in nodes:
                leaf = c.diff(addrs[node - first] if node >= first else leaf)
                leaves.append(leaf)
            whats = [c.byte() for _ in range(m)]
            calls = [(c.int() - 1) & 0xFFFF for _ in range(m)]
            for site in zip(nodes, leaves, whats, calls):
                add_site(e, *site)
        elif kind == 4:
            number = c.int()
            if number != current:
                current = number
                del numbers[1:]
            e = epoch(number)
            e["upto"] = c.int()
            e["totals"] = c.b[c.i:]
            continue
        elif kind == 5:
            for x in c.list(lambda: [c.int(), c.int(), c.int(), c.text()] + [c.int() for _ in range(7)]
                            + [c.site() if version >= 5 else 0xFFFFFFFF]):
                threads[x[0]] = x[1:]
        elif kind == 6:
            for x in c.list(lambda: [c.int(), c.int(), c.int(), c.text(), c.text(), c.list(c.text), c.int(), c.int()]):
                processes[x[0]] = x[1:]
        elif kind == 7:
            r["reductions"] = c.list(lambda: [c.int(), c.int(), c.text(), c.text()])
        elif kind == 8:
            r["losses"] += c.list(lambda: [c.int(), c.int()])
        elif kind == 9:
            slow = c.list(lambda: (c.int(), [c.int(), c.byte(), c.int(), c.int(), c.site()]))
        elif kind == 10:
            r["end"] = [c.int(), c.int(), c.int(), c.int(), c.list(lambda: [c.text(), c.int()])] + [c.int() for _ in range(5)]
        elif kind in (11, 12):
            continue    # sums of wakes and locks: bh_runlog's own tests read them
        elif kind == 14:    # resident memory: parsed to its end, the values left to bh_runlog's tests
            c.byte()
            c.list(lambda: [c.site(), c.int(), c.int()])
        elif kind == 15:
            c.list(lambda: [c.int(), c.int()])
        elif kind == 16:    # allocations: bh_runlog's own tests read them
            continue
        else:
            raise AssertionError(f"kind {kind} in stacks")
        c.done()

    r["processes"] = [processes[k] for k in sorted(processes)]

    def site_of(number, site):
        sites = epochs.get(number, {}).get("sites", [])
        return sites[site] if site < len(sites) else NO_SITE

    def count(site, n, ns, most, blocked):
        s = r["sites"][site]
        s[4] += n
        s[5] += ns
        s[6] = max(s[6], most)
        s[7] += blocked

    def bucket(site, b, n, ns):
        row = buckets.setdefault((site, b), [site, b, 0, 0])
        row[2] += n
        row[3] += ns

    blocks = []
    numbers = sorted(int(n[7:]) for n in os.listdir(path) if n.startswith("events.") and n[7:].isdigit())
    for number in numbers:
        with open(os.path.join(path, "events.%04d" % number), "rb") as f:
            data = f.read()
        for b, events, at, size in blocks_of(data):
            b.update(file=number, at=at, size=size, events=events)
            blocks.append(b)
            for t, tid, pid in b["threads"]:
                see(t, tid, pid, b["lo"], b["hi"])
    blocks.sort(key=lambda b: b["seq"])

    if left and (left["files"] or left["nodes"] or left["sites"] or left["events"]):
        e = epoch(left["epoch"])
        for i, f in enumerate(left["files"]):
            if left["file"] + i == len(r["files"]) + 1:
                r["files"].append(f)
        for i, (parent, a) in enumerate(left["nodes"]):
            if left["node"] + i == len(e["nodes"]):
                add_node(e, parent, a)
        for i, site in enumerate(left["sites"]):
            if left["site"] + i == len(e["sites"]):
                add_site(e, *site)
        if left["events"] and not (blocks and blocks[-1]["seq"] > left["seq"]):
            lo = min(x[2] for x in left["events"])
            hi = max(end_of(x[1], x[2], x[3]) for x in left["events"])
            for t, tid, pid in left["threads"]:
                see(t, tid, pid, lo, hi)
            blocks.append(dict(file=PENDING_FILE, at=left["seq"], size=left["used"], seq=left["seq"] + 1,
                               epoch=left["epoch"], lo=lo, hi=hi, n=len(left["events"]), events=left["events"]))

    for number, e in epochs.items():
        if e["totals"] is None:
            continue
        c = Cur(e["totals"])
        used, next_site = [], 0
        for _ in range(c.int()):
            local = next_site + c.int()
            next_site = local + 1
            used.append(local)
        n = [c.int() for _ in used]
        ns = [c.int() for _ in used]
        most = [c.diff(x) for x in ns]
        blocked = [c.int() for _ in used]
        for row in zip(used, n, ns, most, blocked):
            count(site_of(number, row[0]), *row[1:])
        at, site = [], 0
        for _ in range(c.int()):
            site = c.diff(site)
            at.append(site)
        lengths = [c.byte() for _ in at]
        n = [c.int() for _ in at]
        ns = [c.int() for _ in at]
        for site, b, k, total in zip(at, lengths, n, ns):
            bucket(site_of(number, site), b, k, total)
        c.done()

    rebuilt = []
    for b in blocks:
        r["blocks"].append([b["file"], b["at"], b["size"], b["epoch"], b["lo"], b["hi"], b["n"]])
        late = b["seq"] > epochs.get(b["epoch"], {}).get("upto", 0)
        for t, kind, start, dur, local, blocked in b["events"] or []:
            site = site_of(b["epoch"], local)
            r["events"].append([t, kind, start, dur, site])
            if not late:
                continue
            if s := seen.get(t):
                s["samples"] += kind == SAMPLE
                if kind == PUSHED:
                    s["pushed"] += dur
                if WAIT_TRACED <= kind <= WAIT_LAST:
                    s["blocked"] += dur
                if kind == PUSHED or WAIT_TRACED <= kind <= WAIT_LAST:
                    s["stops"] += 1
            if (kind <= CALL or kind == FAULT) and site != NO_SITE:
                count(site, 1, dur, dur, blocked)
                if WAIT_TRACED <= kind <= WAIT_LAST:
                    bucket(site, max(dur.bit_length() - 1, 0), 1, dur)
                    rebuilt.append((b["epoch"], [t, kind, start, dur, local]))
    r["events"].sort(key=lambda e: (e[2], e[0]))
    r["buckets"] = [buckets[k] for k in sorted(buckets)]
    # the recorded list and the waits counted again from blocks, each wait once
    once = {}
    for n, e in slow + rebuilt:
        once.setdefault((-e[3], e[2], e[0], e[1]), e[:4] + [site_of(n, e[4])])
    r["slowest"] = [once[k] for k in sorted(once)][:100]

    # threads and processes the lists are too old to have
    for t in range(max(max(seen, default=-1), max(threads, default=-1)) + 1):
        if t in threads:
            r["threads"].append(threads[t])
            continue
        s = seen.get(t, dict(tid=0, pid=0, lo=0, hi=0, blocked=0, pushed=0, samples=0, stops=0))
        r["threads"].append([s["tid"], s["pid"], "", s["lo"], s["hi"], 0, s["blocked"], s["pushed"], s["samples"], s["stops"], 0xFFFFFFFF])
    listed = {p[0] for p in r["processes"]}
    extra = {}
    for t in r["threads"]:
        pid, start, end = t[1], t[3], t[4]
        if pid and pid not in listed:
            p = extra.setdefault(pid, [pid, 0, "", "", [], start, end])
            p[5], p[6] = min(p[5], start), max(p[6], end)
    r["processes"] += extra.values()
    return r


def compare(tool, path, label, quiet=False):
    ours = json.loads(subprocess.run([tool, "dump", path], check=True, capture_output=True).stdout)
    theirs = decode(path)
    cut = "; ".join(x for x in (ours.pop("cut"), ours.pop("events_cut")) if x)
    # order among events that start together on a thread is not defined
    for d in (ours, theirs):
        d["events"].sort(key=lambda e: (e[2], e[0], e[1], e[3], e[4]))
    for key in sorted(set(ours) | set(theirs)):
        if ours.get(key) != theirs.get(key):
            raise SystemExit(f"{label}: {key} differs:\n  ours   {str(ours.get(key))[:300]}\n  theirs {str(theirs.get(key))[:300]}")
    samples = sum(s[4] for s in ours["sites"] if s[2] == SAMPLE)
    total = sum(s[5] for s in ours["sites"])
    if not quiet:
        print(f"{label}: same: {len(ours['nodes'])} nodes, {len(ours['sites'])} sites, {len(ours['events'])} events, "
          f"{len(ours['blocks'])} blocks, {samples} samples, ns summed over sites {total}" + (f", cut: {cut}" if cut else ""))
    return cut


def damage(run, out, name, change):
    shutil.copytree(run, out)
    path = os.path.join(out, name)
    with open(path, "rb") as f:
        data = bytearray(f.read())
    with open(path, "wb") as f:
        f.write(change(data))
    return out


def flip(data):
    data[len(data) * 2 // 3] ^= 0x40
    return data


def kill(tool, times, seed):
    """kill -9 a writer at random moments; `verify` checks each run, and every tenth is decoded here as well"""
    rng = random.Random(seed)
    with tempfile.TemporaryDirectory() as tmp:
        started = time.monotonic()
        subprocess.run([tool, "victim", os.path.join(tmp, "whole"), "1"], check=True)
        length = time.monotonic() - started
        killed = empty = in_pending = decoded = 0
        least, most = None, 0
        i = 0
        while killed < times:
            i += 1
            assert i < 20 * times, "the writer ends before it can be killed"
            run = os.path.join(tmp, f"k{i}")
            child = subprocess.Popen([tool, "victim", run, str(i)])
            time.sleep(rng.uniform(0, length))
            child.send_signal(signal.SIGKILL)
            if child.wait() != -signal.SIGKILL:
                assert child.returncode == 0, f"writer {i} failed: {child.returncode}"
                continue
            stacks = os.path.join(run, "stacks")
            if not os.path.exists(run + ".added") or not os.path.exists(stacks) or not os.path.getsize(stacks):
                empty += 1  # killed before there was a run
                continue
            with open(run + ".added", "rb") as f:
                if len(f.read()) < 8:
                    empty += 1
                    continue
            killed += 1
            done = subprocess.run([tool, "verify", run], capture_output=True, text=True)
            if done.returncode or not done.stdout.startswith("ok "):
                raise SystemExit(f"kill {i} (seed {seed}): {done.stdout[:600]}{done.stderr[:600]}")
            added = int(done.stdout.split()[1])
            least, most = added if least is None else min(least, added), max(most, added)
            left = pending(run)
            in_pending += bool(left and left["events"])
            if killed % 10 == 0 and added < 100000:
                compare(tool, run, f"kill {i}", quiet=True)
                decoded += 1
            shutil.rmtree(run)
        print(f"killed {killed} writers: every run read, {least} to {most} events added, none lost or twice, "
              f"totals equal; {in_pending} left events in pending; {decoded} also decoded here; "
              f"{empty} more were killed before there was a run")


def main():
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    tool = os.path.abspath(sys.argv[1])
    if len(sys.argv) > 2 and sys.argv[2] == "--kill":
        kill(tool, int(sys.argv[3]), int(sys.argv[4]) if len(sys.argv) > 4 else 1)
        return
    if len(sys.argv) > 2:
        for d in sys.argv[2:]:
            compare(tool, d, d)
        return
    assert crc32c(b"123456789") == 0xE3069283
    with tempfile.TemporaryDirectory() as tmp:
        for seed in range(1, 13):
            run = os.path.join(tmp, f"r{seed}")
            subprocess.run([tool, "gen", run, str(seed)], check=True)
            compare(tool, run, f"seed {seed}")
        run = os.path.join(tmp, "r1")
        for name in ("stacks", "events.0001"):
            for what, change in (("cut", lambda d: d[:len(d) * 2 // 3]), ("flipped", flip)):
                out = damage(run, os.path.join(tmp, f"{name}-{what}"), name, change)
                assert compare(tool, out, f"{name} {what}"), "damage not reported"


if __name__ == "__main__":
    main()
