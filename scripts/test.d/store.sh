#!/usr/bin/env bash
# Store checks (run by `just test-scripts` from the repo root, inside the devshell).
# bh_store_tool writes deterministic DBs; sqlite3 must read each one back: integrity and quick checks,
# the exact contents (expected values are computed here, independently of the writer, where possible),
# index use in EXPLAIN QUERY PLAN, and every example query in docs/schema.md against the sample run.
set -euo pipefail
cd "$(dirname "$0")/../.."

out=out/store
rm -rf "$out"
mkdir -p "$out"
tool="$out/store_tool"
blood build bh_store_tool.main -o "$tool" > "$out/build.log" 2>&1 || { cat "$out/build.log"; exit 1; }

fail() { echo "store.sh FAIL: $*" >&2; exit 1; }

# The file must exist and pass both SQLite checks.
check_db() {
    local db=$1
    [ -s "$db" ] || fail "$db was not written"
    [ "$(sqlite3 "$db" 'PRAGMA integrity_check')" = "ok" ] || fail "$db: integrity_check"
    [ "$(sqlite3 "$db" 'PRAGMA quick_check')" = "ok" ] || fail "$db: quick_check"
}

# Compares a query's output (stdin is the expected text) with what sqlite3 prints.
expect_out() {
    local db=$1 sql=$2 want got
    want=$(cat)
    got=$(sqlite3 "$db" "$sql") || fail "query failed: $sql"
    if [ "$got" != "$want" ]; then
        echo "--- want" >&2; echo "$want" >&2
        echo "--- got" >&2; echo "$got" >&2
        fail "$db: $sql"
    fi
}

# The plan for a query must search through the named index.
expect_index() {
    local db=$1 sql=$2 index=$3
    sqlite3 "$db" "EXPLAIN QUERY PLAN $sql" | grep -q "USING INDEX $index" || fail "$db: $sql does not use $index"
}

# --- mixed: every serial type, NULLs, negative and extreme ints, reals, unicode, blobs, a join view.
"$tool" mixed "$out/mixed.db"
check_db "$out/mixed.db"
expect_out "$out/mixed.db" "SELECT id, a, typeof(a), b, typeof(b), c, typeof(c), hex(d), length(d) FROM mixed ORDER BY id" <<'EOF'
1|0|integer|0.5|real|plain|text||0
2|-1|integer|-2.25|real||text|00FF|2
3|127|integer|1024.0|real|héllo ✓ 😀|text|0102|2
4|-32768|integer|3.0|real||null||
5|9223372036854775807|integer||null|x|text|09080706050403|7
6|-9223372036854775808|integer|-0.125|real|sum|text||
7|8388607|integer|2147483648.0|real|big|text||
8|-8388608|integer|1.0e+300|real|neg|text||
9|140737488355327|integer|0.0|real|five|text||
10|1|integer|3.1415926535897931|real|one|text||
EOF
expect_out "$out/mixed.db" "SELECT count(*) FROM v_labeled" <<'EOF'
10
EOF
expect_out "$out/mixed.db" "SELECT label, c FROM v_labeled WHERE id = 5" <<'EOF'
label5|x
EOF

# --- blobs: overflow chains from 0 to 1,000,000 bytes. Byte i of blob k is (7i + k) mod 256.
"$tool" blobs "$out/blobs.db"
check_db "$out/blobs.db"
sizes=(0 1 100 4060 4061 4062 4096 8190 100000 1000000)
want=""
for k in "${!sizes[@]}"; do
    n=${sizes[$k]}
    head=$(awk -v n="$n" -v k="$k" 'BEGIN { for (i = 0; i < 6 && i < n; i++) printf "%02X", (7*i + k) % 256 }')
    tail=$(awk -v n="$n" -v k="$k" 'BEGIN { s = n - 6; if (s < 0) s = 0; for (i = s; i < n; i++) printf "%02X", (7*i + k) % 256 }')
    want+="$((k + 1))|$n|$head|$tail"$'\n'
done
expect_out "$out/blobs.db" "SELECT id, length(d), hex(substr(d, 1, 6)), hex(substr(d, length(d) - 5, 6)) FROM blobs ORDER BY id" <<< "${want%$'\n'}"

# --- many: N rows (0, 1 and 100k), two indexes (one per column), a view.
for n in 0 1 100000; do
    "$tool" many "$out/many$n.db" "$n"
    check_db "$out/many$n.db"
done
expect_out "$out/many0.db" "SELECT count(*) FROM t" <<'EOF'
0
EOF
expect_out "$out/many1.db" "SELECT i, s, r FROM t" <<'EOF'
1|row1|0.5
EOF
expect_out "$out/many100000.db" "SELECT count(*), sum(i), min(s), max(s), sum(r) FROM t" <<'EOF'
100000|5000050000|row1|row99999|2500025000.0
EOF
expect_out "$out/many100000.db" "SELECT count(*) FROM v_big" <<'EOF'
99990
EOF
expect_out "$out/many100000.db" "SELECT s FROM t WHERE i = 54321" <<'EOF'
row54321
EOF
expect_index "$out/many100000.db" "SELECT * FROM t WHERE i = 5000" "t_i"
expect_index "$out/many100000.db" "SELECT i FROM t WHERE s = 'row77'" "t_s"

# --- empty: a table with no rows still has its index and view.
"$tool" empty "$out/empty.db"
check_db "$out/empty.db"
expect_out "$out/empty.db" "SELECT type, name FROM sqlite_schema ORDER BY rowid" <<'EOF'
table|e
index|e_k
view|v_e
EOF
expect_out "$out/empty.db" "SELECT count(*) FROM v_e" <<'EOF'
0
EOF

# --- bigkeys: indexed text keys up to 20000 bytes (overflow in index pages and interior separators).
"$tool" bigkeys "$out/bigkeys.db" 400
check_db "$out/bigkeys.db"
want_sum=$(awk 'BEGIN { s = 0; for (i = 1; i <= 400; i++) s += length("k" i ":") + (i * 37) % 3000; s += length("k401:") + 20000; print s }')
expect_out "$out/bigkeys.db" "SELECT count(*), sum(length(t)), max(length(t)) FROM k" <<EOF
401|$want_sum|20005
EOF
expect_index "$out/bigkeys.db" "SELECT id FROM k WHERE t = 'k5:xxx'" "k_t"

# --- schema: 300 tables with long CREATE statements, so sqlite_schema spans pages (interior root on page 1).
"$tool" schema "$out/schema300.db" 300
check_db "$out/schema300.db"
expect_out "$out/schema300.db" "SELECT count(*) FROM sqlite_schema WHERE type = 'table'" <<'EOF'
300
EOF
expect_out "$out/schema300.db" "SELECT id FROM table_with_a_long_name_299" <<'EOF'
300
EOF

# --- sample: the synthetic run (bh_store.write_report), then every example in docs/schema.md.
"$tool" sample "$out/sample.db"
check_db "$out/sample.db"
expect_out "$out/sample.db" "SELECT value FROM meta WHERE key = 'schema'" <<'EOF'
bloodhound.db.v1
EOF
expect_out "$out/sample.db" "SELECT function FROM hot_functions LIMIT 1" <<'EOF'
app.parse_row
EOF
expect_out "$out/sample.db" "SELECT folded FROM folded_stacks WHERE kind = 'on_cpu' AND stack = 1" <<'EOF'
app::main;app.parse_row;memcpy
EOF
expect_index "$out/sample.db" "SELECT * FROM samples WHERE stack = 1" "samples_stack"

# Every fenced sql block in docs/schema.md runs against the sample. A block may start with
# "-- expect: TEXT" to require TEXT as its first output line.
rm -rf "$out/doc_queries"
mkdir -p "$out/doc_queries"
awk -v dir="$out/doc_queries" '
    $0 == "```sql" { n++; f = sprintf("%s/query%02d.sql", dir, n); inblock = 1; next }
    $0 == "```" { inblock = 0; next }
    inblock { print > f }
' docs/schema.md
count=0
for q in "$out"/doc_queries/*.sql; do
    [ -e "$q" ] || fail "docs/schema.md has no sql examples"
    count=$((count + 1))
    got=$(sqlite3 -bail "$out/sample.db" < "$q") || fail "docs example failed: $q"
    [ -n "$got" ] || fail "docs example printed nothing: $q"
    expect=$(sed -n 's/^-- expect: //p' "$q" | head -1)
    if [ -n "$expect" ] && [ "$(printf '%s\n' "$got" | head -1)" != "$expect" ]; then
        fail "docs example $q: first line is '$(printf '%s\n' "$got" | head -1)', want '$expect'"
    fi
done
[ "$count" -ge 12 ] || fail "docs/schema.md needs at least 12 examples, has $count"
echo "store.sh: ok ($count doc examples)"
