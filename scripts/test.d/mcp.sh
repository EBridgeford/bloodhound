#!/usr/bin/env bash
# bloodhound evidence and MCP checks (perf tier, unprivileged): the evidence ids of summary.json and top, explain RUN ID
# (stack, finding and refusals), top's run and filter shares, and `bloodhound mcp` driven by a scripted JSON-RPC session
# (initialize, ping, tools/list, tools/call for good, refused and unknown calls, malformed and unknown requests, and
# notifications that get no answer). Exits non-zero on the first failure. Artefacts are under out/mcp-test/.
set -euo pipefail
cd "$(dirname "$0")/../.."

if [ -e "$HOME/.local/state/btrfs-space-warning" ]; then
    echo "mcp: btrfs-space-warning is set; not compiling:"
    cat "$HOME/.local/state/btrfs-space-warning"
    exit 1
fi

fail() { echo "mcp: FAIL: $*" >&2; exit 1; }
ok() { echo "mcp: ok: $*"; }

T=out/mcp-test
rm -rf "$T"
mkdir -p "$T" out/bin
scripts/build-fixtures >/dev/null
blood build bloodhound.main --release --symbols -o out/bin/bloodhound
BH=$PWD/out/bin/bloodhound

"$BH" run --quiet --label rfx --out "$T/runs" -- out/fixtures/rfx hot
RUN="$T/runs/$(cat "$T/runs/last")"
[ -s "$RUN/summary.json" ] || fail "no run directory"

# --- evidence ids in summary.json and top -----------------------------------------------------------------
jq -e '.hot_functions[0].evidence_id | test("^on_cpu:[0-9]+$")' "$RUN/summary.json" >/dev/null \
    || fail "summary hot_functions[0] has no on_cpu evidence id"
jq -e '.hot_functions[0].evidence_id == ("on_cpu:" + (.hot_functions[0].stack_id | tostring))' "$RUN/summary.json" >/dev/null \
    || fail "summary hot row's evidence id is not its stack_id"
jq -e '[.findings[] | select(.evidence_id | test("^finding:"))] | length > 0' "$RUN/summary.json" >/dev/null \
    || fail "summary findings carry no finding: evidence id"
ok "summary.json: hot rows and findings carry evidence ids"

"$BH" top "$RUN" -n 3 > "$T/top.json"
jq -e '.rows | all(.evidence_id | test("^on_cpu:[0-9]+$"))' "$T/top.json" >/dev/null || fail "top on-CPU rows lack evidence ids"
jq -e '.pct_base == "run" and (.rows | all(.run_pct == .filter_pct))' "$T/top.json" >/dev/null || fail "top unfiltered shares"
ok "top: evidence_id, run_pct and filter_pct on every row, pct_base named"

NODE=$(jq -r '.rows[0].stack_id' "$T/top.json")
ID=on_cpu:$NODE
"$BH" explain "$RUN" "$ID" > "$T/explain-id.json"
jq -e --arg id "$ID" '.id == $id and .kind == "on_cpu" and .stack_id == '"$NODE"' and (.reproduce | length) >= 1 and .self_count > 0' "$T/explain-id.json" >/dev/null \
    || fail "explain $ID: no evidence"
jq -e '.hash != 0 and .path_hash != 0 and (.threads | length) >= 1 and (.procs | length) >= 1 and .time.last_ms >= .time.first_ms' "$T/explain-id.json" >/dev/null \
    || fail "explain $ID: no hashes, threads or time range"
jq -e '.reproduce | all(startswith("bloodhound "))' "$T/explain-id.json" >/dev/null || fail "reproduce commands"
ok "explain $ID: hashes, own samples' time range, per-thread split, reproduce commands"

"$BH" explain "$RUN" "$NODE" | jq -e '.stack_id == '"$NODE"' and .frames != null' >/dev/null || fail "bare stack id explain changed"
ok "explain with a bare stack id still prints the stack"

FID=$(jq -r '.findings[0].evidence_id' "$RUN/summary.json")
"$BH" explain "$RUN" "$FID" > "$T/explain-finding.json"
jq -e --arg id "$FID" '.id == $id and (.code | length) > 0 and (.reproduce | length) == 1' "$T/explain-finding.json" >/dev/null \
    || fail "explain $FID: no finding evidence"
ok "explain $FID: the finding with its stack"

if "$BH" explain "$RUN" on_cpu:99999999 >/dev/null 2>&1; then fail "explain of a missing stack succeeded"; fi
if "$BH" explain "$RUN" 'finding:no.such:thing' >/dev/null 2>&1; then fail "explain of a missing finding succeeded"; fi
if "$BH" explain "$RUN" 'bogus:1' >/dev/null 2>&1; then fail "explain of a bogus id succeeded"; fi
ok "explain refuses a missing stack, a missing finding and a bogus id"

# --- top's shares under a filter: the run's base and the filter's, both on every row -------------------
PID=$("$BH" top "$RUN" --kind processes | jq -r '.rows[0].pid')
"$BH" top "$RUN" --pid "$PID" -n 2 > "$T/top-pid.json"
jq -e '.pct_base == "filter" and (.rows | all(has("run_pct") and has("filter_pct") and (.evidence_id | startswith("on_cpu:"))))' "$T/top-pid.json" >/dev/null \
    || fail "top --pid rows lack run_pct, filter_pct or evidence ids"
"$BH" top "$RUN" --pid "$PID" --kind off_cpu -n 2 | jq -e '.pct_base == "filter" and (.rows | all(has("run_pct") and has("filter_pct")))' >/dev/null \
    || fail "top --pid --kind off_cpu rows lack both shares"
ok "top --pid: both shares on every on-CPU and off-CPU row, pct_base filter"

# --- the MCP adapter -----------------------------------------------------------------------------------
REQ=$T/session.jsonl
cat > "$REQ" <<EOF
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"mcp-check","version":"0"}}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/list"}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"bloodhound_top","arguments":{"run":"$RUN","n":3}}}
{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"bloodhound_explain","arguments":{"run":"$RUN","id":"$ID"}}}
{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"bloodhound_explain","arguments":{"run":"$RUN"}}}
{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"bloodhound_run","arguments":{"run":"x"}}}
{"jsonrpc":"2.0","id":7,"method":"bogus/method"}
this is not json
{"jsonrpc":"2.0","id":8,"method":"ping"}
{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"bloodhound_explain","arguments":{"run":"$RUN","id":"$FID"}}}
{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"bloodhound_top","arguments":{"run":"$RUN","by":"total","n":2}}}
EOF
"$BH" mcp < "$REQ" > "$T/session.out" 2> "$T/session.err" || fail "mcp exited non-zero (stderr: $(head -c 300 "$T/session.err"))"
# One answer per request that has an id, and none for the notification or for nothing (11 requests answered).
[ "$(wc -l < "$T/session.out")" -eq 11 ] || fail "expected 11 answers, got $(wc -l < "$T/session.out")"
ANS=$T/session.out
line() { sed -n "$1p" "$ANS"; }
line 1 | jq -e '.id == 1 and .result.protocolVersion == "2024-11-05" and .result.serverInfo.name == "bloodhound"' >/dev/null || fail "initialize"
line 2 | jq -e '.id == 2 and (.result.tools | length) == 14 and (.result.tools | all(.inputSchema.type == "object" and (.description | startswith("")))) and (.result.tools | map(.name) | index("bloodhound_run") | not)' >/dev/null \
    || fail "tools/list: 14 query tools with schemas, and no run tool"
line 2 | jq -e '.result.tools[] | select(.name == "bloodhound_explain") | .inputSchema.required == ["run","id"]' >/dev/null || fail "explain schema requires run and id"
line 3 | jq -e '.result.isError == false and (.result.content[0].text | fromjson | .rows | length) == 3' >/dev/null || fail "tools/call top"
line 4 | jq -e --arg id "$ID" '.result.isError == false and (.result.content[0].text | fromjson | .id == $id)' >/dev/null || fail "tools/call explain evidence id"
line 4 | jq -r '.result.content[0].text' | jq -S . > "$T/mcp-explain.json"
jq -S . "$T/explain-id.json" > "$T/cli-explain.json"
cmp -s "$T/mcp-explain.json" "$T/cli-explain.json" || fail "the MCP explain differs from the CLI's"
line 5 | jq -e '.result.isError == true and (.result.content[0].text | contains("id is required"))' >/dev/null || fail "a missing argument is an isError result"
line 6 | jq -e '.error.code == -32602' >/dev/null || fail "an unknown tool is -32602"
line 7 | jq -e '.error.code == -32601' >/dev/null || fail "an unknown method is -32601"
line 8 | jq -e '.id == null and .error.code == -32700' >/dev/null || fail "a line that is not JSON is -32700"
line 9 | jq -e '.id == 8 and .result == {}' >/dev/null || fail "ping"
line 10 | jq -e --arg fid "$FID" '.id == 9 and .result.isError == false and (.result.content[0].text | fromjson | .code | length) > 0' >/dev/null || fail "tools/call explain finding"
line 11 | jq -e '.id == 10 and (.result.content[0].text | fromjson | .rows | length) == 2 and (.result.content[0].text | fromjson | .by) == "total"' >/dev/null || fail "tools/call top by total"
ok "mcp: initialize, tools/list (14 query tools, no run), tools/call top, explain by evidence id (= the CLI's), finding, refusals, -32601, -32700, ping"

# The output is one line per answer, and nothing else reaches stdout.
if grep -qv '^{"jsonrpc"' "$ANS"; then fail "stdout carries a line that is not a JSON-RPC answer"; fi
ok "mcp: stdout is JSON-RPC only"

echo "mcp: all checks passed"
