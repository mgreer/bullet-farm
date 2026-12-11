#!/bin/bash
# Summarise one finished factory run into runs.jsonl. Local only; no network.
#
#   run-summary.sh <run log> <meta.json> <models.json> <state dir> <started epoch> <exit code>
#
# Reads the run's stream-json log (its `result` event carries cost and token usage), the run's meta
# (id, kind, issues) and its per-run models file, and appends one JSON line to
# <state dir>/runs.jsonl (atomic; trimmed to the last 500 lines; a run id already there is not added
# again). Anything missing, truncated or not stream-json gives null fields, never an error:
# the gate must not fail because of this.
# Env (tests): RUN_SUMMARY_NOW (epoch for ended_at).
set -uo pipefail
LOG=${1:-}; META=${2:-}; MODELS=${3:-}; STATE=${4:-}; STARTED=${5:-0}; EXIT=${6:-}
[ -n "$STATE" ] || exit 0
mkdir -p "$STATE" 2>/dev/null || exit 0
OUT="$STATE/runs.jsonl"
NOW=${RUN_SUMMARY_NOW:-$(date -u +%s)}
[[ "$STARTED" =~ ^[0-9]+$ ]] || STARTED=0
[[ "$EXIT" =~ ^[0-9]+$ ]] || EXIT=""
iso() { date -u -r "$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ'; }

meta='{}'
[ -f "$META" ] && jq -e 'type == "object"' "$META" >/dev/null 2>&1 && meta=$(jq -c . "$META")
models='{}'
[ -f "$MODELS" ] && jq -e 'type == "object"' "$MODELS" >/dev/null 2>&1 && models=$(jq -c . "$MODELS")
result='null'
if [ -f "$LOG" ]; then
  # Lines that aren't JSON ("exit N", "killed: ...", a truncated last line) are skipped.
  result=$(jq -R -c 'fromjson? | select(type == "object" and .type == "result")' "$LOG" 2>/dev/null | tail -n 1)
  [ -n "$result" ] || result='null'
fi
RID=$(jq -r '.id // empty' <<< "$meta")
[ -n "$RID" ] || RID=$(basename "${LOG:-unknown}" .log | sed 's/^run-//')

# Idempotent: the same finished run may be seen on two ticks.
if [ -f "$OUT" ] && [ -n "$(jq -c --arg id "$RID" 'select(.run_id == $id)' "$OUT" 2>/dev/null)" ]; then
  exit 0
fi

started_iso=""
[ "$STARTED" -gt 0 ] && started_iso=$(iso "$STARTED")
line=$(jq -nc --arg id "$RID" --argjson meta "$meta" --argjson models "$models" --argjson r "$result" \
  --argjson started "$STARTED" --argjson now "$NOW" --arg started_iso "$started_iso" \
  --arg ended_iso "$(iso "$NOW")" --arg exit "$EXIT" '
  def role_models:
    ($models.default // {}) as $d
    | ([($models.issues // {}) | to_entries[] | .value.roles // {}]) as $per
    | ($d | keys) | map(. as $role
        | {key: $role, value: (([ (if ($per | length) > 0 then $per[] else $d end) | .[$role].model // empty ] | unique) as $m
            | if ($m | length) == 0 then null elif ($m | length) == 1 then $m[0] else ($m | join(",")) end)})
    | from_entries;
  ($r | if . then (.usage // {}) else null end) as $u
  | {run_id: $id, kind: ($meta.kind // null), issues: ($meta.issues // null),
     models: (if ($models | length) == 0 then null else role_models end),
     started_at: (if $started > 0 then $started_iso else null end), ended_at: $ended_iso,
     wall_seconds: (if $started > 0 then ($now - $started) else null end),
     input_tokens: ($u.input_tokens // null),
     output_tokens: ($u.output_tokens // null),
     cache_read_tokens: ($u.cache_read_input_tokens // null),
     cache_creation_tokens: ($u.cache_creation_input_tokens // null),
     cost_usd: ($r.total_cost_usd // null),
     exit: (if $exit == "" then null else ($exit | tonumber) end),
     by_model: (if ($r.modelUsage | type) == "object"
       then ($r.modelUsage | map_values({input_tokens: .inputTokens, output_tokens: .outputTokens,
              cache_read_tokens: .cacheReadInputTokens, cache_creation_tokens: .cacheCreationInputTokens, cost_usd: .costUSD}))
       else null end)}' 2>/dev/null) || exit 0
[ -n "$line" ] || exit 0

{ [ -f "$OUT" ] && cat "$OUT"; printf '%s\n' "$line"; } | tail -n 500 > "$OUT.tmp.$$" \
  && mv "$OUT.tmp.$$" "$OUT" || rm -f "$OUT.tmp.$$"
exit 0
