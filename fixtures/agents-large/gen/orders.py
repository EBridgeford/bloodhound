#!/usr/bin/env python3
"""Writes the SQL script for this case from a fixed seed. usage: orders.py OUT.sql"""
import random
import sys

SEED = 977
WORDS = ("amber basin cedar delta ember fjord grove harbor inlet juniper kestrel lagoon meadow nectar orchard "
         "prairie quarry ridge summit tundra upland valley willow yarrow zephyr").split()


def main(out):
    rng = random.Random(SEED)
    words = lambda n: " ".join(rng.choice(WORDS) for _ in range(n))
    lines = ["PRAGMA cache_size=-200000;",
             "CREATE TABLE customer(id INTEGER PRIMARY KEY, name TEXT, region TEXT, note TEXT);",
             "CREATE TABLE orders(id INTEGER PRIMARY KEY, customer INTEGER, placed TEXT, amount REAL, memo TEXT);",
             "BEGIN;"]
    for i in range(1, 4001):
        lines.append(f"INSERT INTO customer VALUES({i},'{words(2)}','{rng.choice(WORDS)}','{words(rng.randrange(8, 40))}');")
    for i in range(1, 90001):
        lines.append(f"INSERT INTO orders VALUES({i},{rng.randrange(1, 4001)},'2026-{rng.randrange(1, 13):02d}-"
                     f"{rng.randrange(1, 29):02d}',{rng.randrange(100, 100000) / 100},'{words(rng.randrange(3, 30))}');")
    lines += ["COMMIT;", "CREATE INDEX orders_customer ON orders(customer, placed);"]
    for round_ in range(16):
        word = rng.choice(WORDS)
        lines += [
            f"SELECT c.region, count(*), round(sum(o.amount),2), max(length(o.memo || c.note)) FROM orders o "
            f"JOIN customer c ON c.id=o.customer WHERE o.memo LIKE '%{word}%' GROUP BY c.region ORDER BY 3 DESC;",
            "SELECT substr(placed,1,7) AS month, count(DISTINCT customer), sum(length(upper(memo))), "
            "min(replace(memo,' ','_')) FROM orders GROUP BY month ORDER BY month;",
            f"SELECT count(*), sum(instr(c.note || ' ' || o.memo, '{word}')) FROM customer c JOIN orders o "
            "ON o.customer=c.id;",
            "SELECT name, total FROM (SELECT c.name AS name, printf('%010.2f', sum(o.amount)) AS total, "
            "group_concat(substr(o.memo,1,12), ';') AS memos FROM orders o JOIN customer c ON c.id=o.customer "
            "GROUP BY c.id) ORDER BY total DESC, name LIMIT 5;",
            f"UPDATE orders SET memo = trim(memo || ' {word}') WHERE id % 37 = {round_};",
        ]
    lines.append("SELECT count(*), sum(length(memo)), round(sum(amount),2) FROM orders;")
    open(out, "w").write("\n".join(lines) + "\n")


if __name__ == "__main__":
    main(sys.argv[1])
