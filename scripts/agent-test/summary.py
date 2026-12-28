#!/usr/bin/env python3
"""Tables from the saved trials and grades. usage: summary.py [DIR]"""
import json
import statistics
import sys
from pathlib import Path

import common

# Tokens are estimated from characters, as in stage A.
CHARS_PER_TOKEN = 3


def load(top):
    rows = []
    for path in sorted((top / "trials").glob("*.json")):
        trial = json.loads(path.read_text())
        graded = top / "grades" / path.name
        grade = json.loads(graded.read_text()) if graded.exists() else None
        rows.append({
            "case": trial["case"], "arm": trial["arm"], "commands": len(trial["commands"]),
            "chars": trial["chars"], "tokens": trial["chars"] // CHARS_PER_TOKEN,
            "right": grade and grade["right"], "false_alarm": grade and grade["false_alarm"],
        })
    return rows


def middle(values):
    return f"{statistics.median(values):.0f} ({max(values)})"


def table(head, body):
    widths = [max(len(str(row[i])) for row in [head, *body]) for i in range(len(head))]
    for row in [head, *body]:
        print("  ".join(str(cell).ljust(w) if i < 2 else str(cell).rjust(w)
                        for i, (cell, w) in enumerate(zip(row, widths))).rstrip())


def counts(rows):
    graded = [r for r in rows if r["right"] is not None]
    quiet = [r for r in graded if not common.truth(r["case"])["key_functions"]]
    return (f"{sum(r['right'] for r in graded)}/{len(graded)}",
            f"{sum(r['false_alarm'] for r in quiet)}/{len(quiet)}")


def by_arm(rows):
    head = ["arm", "trials", "right", "false alarms", "commands med (max)", "chars med (max)",
            "tokens med (max)", "<=3 commands", "<=2000 tokens", "right within both"]
    body = []
    for arm in sorted({r["arm"] for r in rows}):
        own = [r for r in rows if r["arm"] == arm]
        right, alarms = counts(own)
        few = [r for r in own if r["commands"] <= 3]
        small = [r for r in own if r["tokens"] <= 2000]
        both = [r for r in few if r["tokens"] <= 2000 and r["right"]]
        body.append([arm, len(own), right, alarms, middle([r["commands"] for r in own]),
                     middle([r["chars"] for r in own]), middle([r["tokens"] for r in own]),
                     len(few), len(small), len(both)])
    table(head, body)


def by_case(rows):
    head = ["case", "arm", "trials", "right", "false alarms", "commands med (max)", "tokens med (max)"]
    body = []
    for name, arm in sorted({(r["case"], r["arm"]) for r in rows}):
        own = [r for r in rows if (r["case"], r["arm"]) == (name, arm)]
        right, alarms = counts(own)
        body.append([name, arm, len(own), right, alarms, middle([r["commands"] for r in own]),
                     middle([r["tokens"] for r in own])])
    table(head, body)


def main():
    top = Path(sys.argv[1]) if len(sys.argv) > 1 else common.workdir()
    rows = load(top)
    if not rows:
        raise SystemExit(f"no trials in {top}/trials")
    by_arm(rows)
    print()
    by_case(rows)
    ungraded = sum(r["right"] is None for r in rows)
    if ungraded:
        print(f"\n{ungraded} trials are not graded")


if __name__ == "__main__":
    main()
