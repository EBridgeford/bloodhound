#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.10"
# dependencies = ["zstandard"]
# ///
"""Decode run directories from the format's description (pkg/runlog/README.md), with nothing of ours, and
compare with what bh_runlog reads.

usage: check_runlog.py TOOL [DIR...]
TOOL is a built bh_runlog_tool. Without DIR it makes random runs (whole, killed, cut and damaged) itself.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile

import zstandard

NO_SITE = 0xFFFFFFFF
M64 = (1 << 64) - 1
SAMPLE, WAIT_TRACED, WAIT_LAST, CALL = 0, 2, 4, 5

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


def sections(data):
    """(kind, frames, offset, size) until the end or the first section that is not whole"""
    at = 0
    while len(data) - at >= 16 and data[at:at + 2] == b"BH" and data[at + 3] == 0:
        kind = data[at + 2]
        stored, raw, crc = (int.from_bytes(data[at + i:at + i + 4], "little") for i in (4, 8, 12))
        body = data[at + 16:at + 16 + stored]
        if not 1 <= kind <= 10 or len(body) != stored or crc32c(body) != crc:
            return
        parts = frames(body)
        assert sum(map(len, parts)) == raw, "raw size"
        yield kind, parts, at, 16 + stored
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


def block(parts):
    h = Cur(parts[0])
    seq, epoch, start = h.int(), h.int(), h.int()
    h.diff(start)
    lo, hi = h.diff(start), h.diff(start)
    n, body = h.int(), h.int()
    h.done()
    assert body == len(parts[1])
    c = Cur(parts[1])
    threads = []
    for _ in range(c.int()):
        t, k = c.int(), c.int()
        threads += [t] * k
    assert len(threads) == n
    kinds = [c.byte() for _ in range(n)]
    durs = [c.int() for _ in range(n)]
    events = []
    last = start
    for i in range(n):
        if i == 0 or threads[i] != threads[i - 1]:
            last = start
        t = c.diff(last)
        last = t if kinds[i] == SAMPLE else min(M64, t + durs[i])
        events.append([threads[i], kinds[i], t, durs[i], 0])
    for e in events:
        e[4] = c.site()
    c.done()
    return dict(seq=seq, epoch=epoch, lo=lo, hi=hi, events=events)


def decode(path):
    """what a reader of the run at `path` should report, in the shape of `bh_runlog_tool dump`"""
    r = dict(args=[], cwd="", started=0, sampler="", missing=[], files=[], nodes=[[0, 0]], sites=[], threads=[],
             processes=[], reductions=[], losses=[], blocks=[], events=[])
    node_ids, site_ids, buckets, epochs = {}, {}, {}, {}
    slow = []

    def epoch(n):
        return epochs.setdefault(n, dict(nodes=[0], sites=[], upto=0, totals=None))

    with open(os.path.join(path, "stacks"), "rb") as f:
        stacks = f.read()
    for kind, parts, _, _ in sections(stacks):
        assert len(parts) == 1
        c = Cur(parts[0])
        if kind == 1:
            assert c.int() == 1, "version"
            r["args"] = c.list(c.text)
            r["cwd"], r["started"], r["sampler"] = c.text(), c.int(), c.text()
            c.int(), c.int()
            c.list(c.int)
            r["missing"] = c.list(c.text)
        elif kind == 2:
            e = epoch(c.int())
            r["files"] += c.list(lambda: [c.text(), c.text(), c.int(), c.int()])
            first, n = c.int(), c.int()
            assert first == len(e["nodes"])
            # each parent is stored as (parent - own number), zig-zag
            parents = [c.diff(first + i) for i in range(n)]
            a = 0
            for local in parents:
                a = c.diff(a)
                key = (e["nodes"][local], a)
                parent = key[0]
                if key not in node_ids:
                    node_ids[key] = len(r["nodes"])
                    r["nodes"].append([parent, a])
                e["nodes"].append(node_ids[key])
            first, m = c.int(), c.int()
            assert first == len(e["sites"])
            nodes = [c.int() for _ in range(m)]
            leaves, leaf = [], 0
            for _ in range(m):
                leaf = c.diff(leaf)
                leaves.append(leaf)
            whats = [c.byte() for _ in range(m)]
            calls = [c.int() for _ in range(m)]
            for node, leaf, what, call in zip(nodes, leaves, whats, calls):
                key = (e["nodes"][node], leaf, what, call)
                if key not in site_ids:
                    site_ids[key] = len(r["sites"])
                    r["sites"].append([*key, 0, 0, 0, 0])
                e["sites"].append(site_ids[key])
        elif kind == 4:
            e = epoch(c.int())
            e["upto"] = c.int()
            e["totals"] = c.b[c.i:]
            continue
        elif kind == 5:
            r["threads"] = c.list(lambda: [c.int(), c.int(), c.text()] + [c.int() for _ in range(7)])
        elif kind == 6:
            r["processes"] = c.list(lambda: [c.int(), c.int(), c.text(), c.text(), c.list(c.text), c.int(), c.int()])
        elif kind == 7:
            r["reductions"] = c.list(lambda: [c.int(), c.int(), c.text(), c.text()])
        elif kind == 8:
            r["losses"] = c.list(lambda: [c.int(), c.int()])
        elif kind == 9:
            slow = c.list(lambda: (c.int(), [c.int(), c.byte(), c.int(), c.int(), c.site()]))
        elif kind == 10:
            r["end"] = [c.int(), c.int(), c.int(), c.int(), c.list(lambda: [c.text(), c.int()])] + [c.int() for _ in range(5)]
        else:
            raise AssertionError(f"kind {kind} in stacks")
        c.done()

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
        for kind, parts, at, size in sections(data):
            assert kind == 3
            b = block(parts)
            b.update(file=number, at=at, size=size)
            blocks.append(b)
    blocks.sort(key=lambda b: b["seq"])

    for number, e in epochs.items():
        if e["totals"] is None:
            continue
        c = Cur(e["totals"])
        next_site = 0
        for _ in range(c.int()):
            local = next_site + c.int()
            next_site = local + 1
            count(site_of(number, local), c.int(), c.int(), c.int(), c.int())
        for _ in range(c.int()):
            site, b = c.int(), c.int()
            bucket(site_of(number, site), b, c.int(), c.int())
        c.done()

    rebuilt = []
    for b in blocks:
        r["blocks"].append([b["file"], b["at"], b["size"], b["epoch"], b["lo"], b["hi"], len(b["events"])])
        late = b["seq"] > epochs.get(b["epoch"], {}).get("upto", 0)
        for t, kind, start, dur, local in b["events"]:
            site = site_of(b["epoch"], local)
            r["events"].append([t, kind, start, dur, site])
            if late and kind <= CALL and site != NO_SITE:
                count(site, 1, dur, dur, 0)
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
    return r


def compare(tool, path, label):
    ours = json.loads(subprocess.run([tool, "dump", path], check=True, capture_output=True).stdout)
    theirs = decode(path)
    cut = ours.pop("cut")
    # order among events that start together on a thread is not defined
    for d in (ours, theirs):
        d["events"].sort(key=lambda e: (e[2], e[0], e[1], e[3], e[4]))
    for key in sorted(set(ours) | set(theirs)):
        if ours.get(key) != theirs.get(key):
            raise SystemExit(f"{label}: {key} differs:\n  ours   {str(ours.get(key))[:300]}\n  theirs {str(theirs.get(key))[:300]}")
    samples = sum(s[4] for s in ours["sites"] if s[2] == SAMPLE)
    total = sum(s[5] for s in ours["sites"])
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


def main():
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    tool = os.path.abspath(sys.argv[1])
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
