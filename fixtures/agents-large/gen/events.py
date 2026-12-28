#!/usr/bin/env python3
"""Writes the SQL script for this case from a fixed seed. usage: events.py OUT.sql"""
import random
import sys

SEED = 4242
KINDS = "open close read write sync scan merge split".split()


def main(out):
    rng = random.Random(SEED)
    lines = ["PRAGMA cache_size=-200000;",
             "CREATE TABLE event(id INTEGER PRIMARY KEY, device INTEGER, at INTEGER, kind TEXT, body TEXT);",
             "BEGIN;"]
    at = 1700000000
    for i in range(1, 80001):
        at += rng.randrange(1, 30)
        body = '{"bytes":%d,"ms":%d,"ok":%d,"tags":["%s","%s"]}' % (
            rng.randrange(10 ** 6), rng.randrange(5000), rng.randrange(2), rng.choice(KINDS), rng.choice(KINDS))
        lines.append(f"INSERT INTO event VALUES({i},{rng.randrange(1, 500)},{at},'{rng.choice(KINDS)}','{body}');")
    lines += ["COMMIT;", "CREATE INDEX event_device ON event(device, at);"]
    for round_ in range(18):
        kind = rng.choice(KINDS)
        lines += [
            "SELECT kind, count(*), sum(json_extract(body,'$.bytes')), avg(json_extract(body,'$.ms')) "
            "FROM event GROUP BY kind ORDER BY kind;",
            "SELECT count(*), max(gap) FROM (SELECT at - lag(at) OVER (PARTITION BY device ORDER BY at) AS gap "
            "FROM event);",
            f"SELECT date(at,'unixepoch') AS day, count(*), total(json_extract(body,'$.ok')) FROM event "
            f"WHERE kind='{kind}' GROUP BY day ORDER BY 2 DESC, day LIMIT 5;",
            f"WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<{200000 + round_}) "
            "SELECT sum(x*x % 1009), count(DISTINCT x % 977) FROM n;",
            "SELECT tag.value, count(*) FROM event, json_each(event.body,'$.tags') AS tag "
            f"WHERE event.id % 3 = {round_ % 3} GROUP BY tag.value ORDER BY 2 DESC, 1;",
        ]
    open(out, "w").write("\n".join(lines) + "\n")


if __name__ == "__main__":
    main(sys.argv[1])
