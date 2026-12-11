#!/bin/bash
# Tests for run-summary.sh. Fixture run logs only; nothing real is touched.
#
#   scripts/test-run-summary.sh
set -uo pipefail

SUM="$(cd "$(dirname "$0")" && pwd)/run-summary.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/run-summary-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
FAILS=0
check() {  # check <description> <command...>
  local desc=$1; shift
  if "$@"; then echo "ok   $desc"; else echo "FAIL $desc"; FAILS=$((FAILS + 1)); fi
}
export RUN_SUMMARY_NOW=1793000600
S=1793000000   # started: 600 seconds before RUN_SUMMARY_NOW

echo '{"id":"20261026-101010","kind":"sweep","issues":["ACM-5"]}' > "$TMP/meta.json"
cat > "$TMP/models.json" <<'EOF'
{"mode":"sweep","default":{"orchestrator":{"model":"claude-sonnet-5-5"},"reviewer":{"model":"claude-opus-5-5"}},
 "issues":{"ACM-5":{"size":"M","roles":{"orchestrator":{"model":"claude-sonnet-5-5"},"reviewer":{"model":"claude-opus-5-5"}}}},"env":{}}
EOF

# Fixture: a normal stream-json log, with a non-JSON "exit" line at the end.
cat > "$TMP/ok.log" <<'EOF'
{"type":"system","subtype":"init"}
{"type":"assistant","message":{"content":[]}}
{"type":"result","subtype":"success","total_cost_usd":1.5,"usage":{"input_tokens":100,"output_tokens":200,"cache_read_input_tokens":3000,"cache_creation_input_tokens":400},"modelUsage":{"claude-sonnet-5-5":{"inputTokens":60,"outputTokens":150,"cacheReadInputTokens":2000,"cacheCreationInputTokens":300,"costUSD":0.9},"claude-opus-5-5":{"inputTokens":40,"outputTokens":50,"cacheReadInputTokens":1000,"cacheCreationInputTokens":100,"costUSD":0.6}}}
exit 0
EOF
printf '{"type":"system","subtype":"init"}\n{"type":"assistant","message":{"content":[]}}\nkilled: no output for 21 min\nexit 143\n' > "$TMP/killed.log"
printf '{"type":"system","subtype":"init"}\n{"type":"result","total_cost_usd":1.5,"usa' > "$TMP/trunc.log"
: > "$TMP/empty.log"

run() {  # run <state dir> <log> <exit>
  "$SUM" "$2" "$TMP/meta.json" "$TMP/models.json" "$1" "$S" "$3"
}
field() { jq -r "$2" "$1/runs.jsonl"; }

# Normal result.
run "$TMP/a" "$TMP/ok.log" 0
J="$TMP/a/runs.jsonl"
check "one line written" [ "$(wc -l < "$J" | tr -d ' ')" = 1 ]
check "run_id, kind, issues" [ "$(jq -c '[.run_id,.kind,.issues]' "$J")" = '["20261026-101010","sweep",["ACM-5"]]' ]
check "tokens" [ "$(jq -c '[.input_tokens,.output_tokens,.cache_read_tokens,.cache_creation_tokens]' "$J")" = '[100,200,3000,400]' ]
check "cost" [ "$(field "$TMP/a" .cost_usd)" = 1.5 ]
check "per-model breakdown" [ "$(jq -c '.by_model["claude-opus-5-5"]' "$J")" = '{"input_tokens":40,"output_tokens":50,"cache_read_tokens":1000,"cache_creation_tokens":100,"cost_usd":0.6}' ]
check "wall time and exit" [ "$(jq -c '[.wall_seconds,.exit]' "$J")" = '[600,0]' ]
check "timestamps" [ "$(jq -c '[.started_at,.ended_at]' "$J")" = '["2026-10-26T07:33:20Z","2026-10-26T07:43:20Z"]' ]
check "models by role" [ "$(jq -c .models "$J")" = '{"orchestrator":"claude-sonnet-5-5","reviewer":"claude-opus-5-5"}' ]

# Idempotent.
run "$TMP/a" "$TMP/ok.log" 0
check "same run id twice leaves one line" [ "$(wc -l < "$J" | tr -d ' ')" = 1 ]

# Killed run (no result event), truncated log, empty log, missing log: null usage, exit known.
for c in killed:143 trunc:1 empty:2 missing:0; do
  n=${c%%:*}; rc=${c##*:}
  run "$TMP/$n" "$TMP/$n.log" "$rc"
  check "$n: line written with the exit code" [ "$(field "$TMP/$n" .exit)" = "$rc" ]
  check "$n: usage fields are null" [ "$(jq -c '[.input_tokens,.output_tokens,.cache_read_tokens,.cache_creation_tokens,.cost_usd,.by_model]' "$TMP/$n/runs.jsonl")" = '[null,null,null,null,null,null]' ]
  check "$n: wall time known" [ "$(field "$TMP/$n" .wall_seconds)" = 600 ]
done

# No models file, no meta: models null, id from the log name.
mkdir "$TMP/logs"; : > "$TMP/logs/run-20261101-000000.log"
"$SUM" "$TMP/logs/run-20261101-000000.log" "$TMP/nometa.json" "$TMP/nomodels.json" "$TMP/b" "$S" 0
check "no models file: models null" [ "$(field "$TMP/b" .models)" = null ]
check "no meta: id from the log name" [ "$(field "$TMP/b" .run_id)" = 20261101-000000 ]

# Garbage meta and models files never fail it.
echo 'not json' > "$TMP/badmeta.json"
"$SUM" "$TMP/ok.log" "$TMP/badmeta.json" "$TMP/badmeta.json" "$TMP/c" "$S" 0
check "garbage meta/models: still a line, exit 0" [ "$(wc -l < "$TMP/c/runs.jsonl" | tr -d ' ')" = 1 ]

# Trimmed to the last 500 lines.
for i in $(seq 1 520); do echo "{\"run_id\":\"old$i\"}"; done > "$TMP/d.jsonl"
mkdir "$TMP/d"; mv "$TMP/d.jsonl" "$TMP/d/runs.jsonl"
run "$TMP/d" "$TMP/ok.log" 0
check "trimmed to 500 lines" [ "$(wc -l < "$TMP/d/runs.jsonl" | tr -d ' ')" = 500 ]
check "newest line kept, oldest dropped" [ "$(tail -n 1 "$TMP/d/runs.jsonl" | jq -r .run_id)" = 20261026-101010 ]
check "oldest dropped" [ -z "$(grep -x '{"run_id":"old1"}' "$TMP/d/runs.jsonl")" ]

# An unwritable state dir does not fail it.
"$SUM" "$TMP/ok.log" "$TMP/meta.json" "$TMP/models.json" "/dev/null/nope" "$S" 0
check "unwritable state dir: exits 0" [ $? = 0 ]

echo
if [ $FAILS = 0 ]; then echo "all passed"; else echo "$FAILS failed"; exit 1; fi
