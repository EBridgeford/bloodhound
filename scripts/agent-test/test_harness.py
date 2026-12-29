#!/usr/bin/env python3
"""Tests the harness with a stub in place of bloodhound: sandbox limits, recording, summary.

usage: test_harness.py   (needs built cases in AGENT_TEST_DIR for the recording tests)
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import common
import sandbox

STUB = str(common.HARNESS / "stub-bloodhound")


class Sandbox(unittest.TestCase):
    def setUp(self):
        self.case = common.names()[0]
        self.saved = dict(os.environ)
        self.tmp = tempfile.mkdtemp()
        os.environ.update(AGENT_TEST_DIR=self.tmp, BLOODHOUND_BIN=STUB)
        for arm in ("bloodhound", "perf"):
            (common.case_dir(self.case) / arm).mkdir(parents=True)
        (common.case_dir(self.case) / "perf" / "stat.a.txt").write_text("one\ntwo\n")
        (common.case_dir(self.case) / "perf" / "stat.b.txt").write_text("three\n")

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self.saved)
        shutil.rmtree(self.tmp)

    def see(self, line, arm="bloodhound"):
        return sandbox.run(self.case, arm, line)

    def test_allowed(self):
        self.assertIn("alpha", self.see("bloodhound show r1"))
        self.assertEqual(self.see("bloodhound show | grep beta").strip(), "f2  40.0% beta")
        self.assertIn("home=bloodhound", self.see('bloodhound query "SELECT 1; SELECT 2" 2>&1 | head -n 1'))
        self.assertEqual(self.see("bloodhound show | grep -c -e alpha -e beta").strip(), "2")
        both = self.see("bloodhound show | wc -l && bloodhound diff r1 r2 ; bloodhound show | tail -1")
        self.assertIn("stub diff r1 r2", both)
        self.assertEqual(self.see("cat stat.a.txt stat.b.txt | sort | head -2", "perf"), "one\nthree\n")

    def test_refused(self):
        for line in ["ls", "cat /etc/hostname", "bloodhound run true", "bloodhound --json run true",
                     "bloodhound show | cat", "bloodhound show | grep x /etc/passwd",
                     "bloodhound show | grep -r x ..", "bloodhound show | grep -e x ../f",
                     "bloodhound show | head -n 1 /etc/passwd", "bloodhound show | sort -o out",
                     "bloodhound show | sort --output=out", "bloodhound show > out", "bloodhound show & ls",
                     "bloodhound show | wc --files0-from=x", "bloodhound show | grep -f x",
                     "bloodhound show < /etc/passwd", "$(ls)"]:
            with self.subTest(line=line):
                self.assertIn("refused:", self.see(line))
        for line in ["cat ../../truth.json", "perf stat true", "perf record true",
                     "perf annotate --objdump=sh x", "perf annotate --objd sh", "perf script -s x.py",
                     "perf script -i /etc/passwd", "perf report -i../x", "perf report --symfs=/", "perf config"]:
            with self.subTest(line=line):
                self.assertIn("refused:", self.see(line, "perf"))

    def test_nothing_runs(self):
        for line in ["bloodhound diff --runs 2 'true' 'true'", "bloodhound diff --runs=2 'true' 'true'",
                     "bloodhound diff --calls --allocs --runs 2 'true' 'true'", "bloodhound diff r1 r2 --runs 2",
                     "bloodhound --json diff '--runs' 2 a b", 'bloodhound diff --ru""ns 2 a b']:
            with self.subTest(line=line):
                self.assertIn("refused:", self.see(line))
        for line in ["perf script record sleep 1", "perf script -F ip record true", "perf script report x",
                     "perf script flamegraph true", "perf script -- true"]:
            with self.subTest(line=line):
                self.assertIn("refused:", self.see(line, "perf"))

    def test_cut(self):
        (common.case_dir(self.case) / "perf" / "stat.a.txt").write_text("x" * 40000)
        out = self.see("cat stat.a.txt", "perf")
        self.assertIn("[output cut at 30000 characters]", out)
        self.assertLess(len(out), 30100)


class Record(unittest.TestCase):
    def test_turns_with_the_stub(self):
        built = [n for n in common.names() if (common.case_dir(n) / "build").is_dir()]
        if not built:
            self.skipTest("no built cases")
        name = built[0]
        subprocess.run([sys.executable, str(common.HARNESS / "record.py"), "--arm", "bloodhound", "--runs", "2",
                        "--bloodhound", STUB, name], check=True, capture_output=True)
        top = common.case_dir(name)
        self.assertEqual(json.loads((top / "bloodhound.json").read_text()),
                         {"r1": "A", "r2": "B", "r3": "A", "r4": "B"})
        self.assertEqual((top / "bloodhound" / "stub-runs").read_text().split(),
                         [common.binary(name, b) for b in "abab"])


class Summary(unittest.TestCase):
    def test_counts(self):
        with tempfile.TemporaryDirectory() as tmp:
            top = Path(tmp)
            (top / "trials").mkdir()
            (top / "grades").mkdir()
            for n, right in enumerate([True, False], 1):
                trial = {"case": "logpack", "arm": "perf", "commands": [{}] * n, "chars": 3000 * n}
                (top / "trials" / f"t{n}.json").write_text(json.dumps(trial))
                grade = {"right": right, "false_alarm": not right}
                (top / "grades" / f"t{n}.json").write_text(json.dumps(grade))
            out = subprocess.run([sys.executable, str(common.HARNESS / "summary.py"), tmp], check=True,
                                 capture_output=True, text=True).stdout
            self.assertRegex(out, r"perf +2 +1/2 +1/2 +2 \(2\)")


if __name__ == "__main__":
    unittest.main()
