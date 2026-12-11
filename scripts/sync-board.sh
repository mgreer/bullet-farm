#!/bin/bash
# Cache the tracker's issues for the dashboard: <state_dir>/board-all.json and <state_dir>/board-history.json.
#
# Run by launchd every minute. It makes NO network call unless the change marker
# written by the watcher gate (linear-changed) differs from the marker stored from the last sync
# (<state_dir>/.board-marker). Then it fetches all tracker issues once, and fetches the state
# history (board-history.json) of the issues whose updatedAt moved since the last sync.
# No Claude, no tokens. The app token (or an older install's personal key) comes from the Keychain through
# lib-linear-token.sh and goes to curl on stdin.
#
#   sync-board.sh
#
# Every run touches <state_dir>/board-sync-last-run, so the doctor can tell the job is running.
#
# Env: <PREFIX>_STATE_DIR (or FACTORY_STATE_DIR), BOARD_SYNC_LOG. Everything else comes from factory.yaml through factory-config.sh next to this script.
{ set +x; } 2>/dev/null   # never trace: the key passes through printf below
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
if [ ! -f "$HERE/factory-config.sh" ]; then echo "board-sync: factory-config.sh not found next to this script; reinstall it" >&2; exit 0; fi
# shellcheck source=factory-config.sh
. "$HERE/factory-config.sh"
if [ ! -f "$HERE/lib-linear-token.sh" ]; then echo "board-sync: lib-linear-token.sh not found next to this script; reinstall it" >&2; exit 0; fi
# shellcheck source=lib-linear-token.sh
. "$HERE/lib-linear-token.sh"
STAMP=$(date '+%Y-%m-%d %H:%M')
log() { printf '%s board-sync: %s\n' "$STAMP" "$*"; }

ENVP=$(factory_env_prefix)
REPO="${FACTORY_REPO:-$(ov REPO)}"
[ -n "$REPO" ] || { [ -s "$HERE/factory-repo" ] && REPO=$(head -n 1 "$HERE/factory-repo"); }
[ -n "$REPO" ] || REPO="$(cd "$HERE/.." && pwd)"
factory_bootstrap
[ -n "$BOOT_JSON" ] || { log "no usable factory.yaml; board not updated"; exit 0; }
factory_set_env_prefix "$BOOT_SLUG"
CFG=$BOOT_JSON
STATE_DIR="${FACTORY_STATE_DIR:-$(ov STATE_DIR)}"; STATE_DIR="${STATE_DIR:-$BOOT_STATE_DIR}"
eval "$(jq -r '"TEAM=\(.tracker.team_key | @sh)", "API_URL=\(.tracker.api_url | @sh)", "KEY_SERVICE=\(.tracker.key_keychain_service | @sh)", "APP_SERVICE=\(.tracker.app_keychain_service | @sh)",
  "PAGE_SIZE=\(.limits.tracker_page_size | @sh)", "WRITE_TIMEOUT=\(.limits.tracker_write_timeout_seconds | @sh)"' <<< "$CFG")"
API_URL="${FACTORY_API_URL:-$(ov API_URL)}"; API_URL="${API_URL:-$(jq -r .tracker.api_url <<< "$CFG")}"
LOG="${BOARD_SYNC_LOG:-}"
STORED_MARKER="$STATE_DIR/.board-marker"

# Keep the log small: last 200 lines.
if [ -n "$LOG" ] && [ -f "$LOG" ] && [ "$(wc -l < "$LOG")" -gt 400 ]; then
  tail -n 200 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
fi

mkdir -p "$STATE_DIR"
# Record that the job ran, on every run (no change, or a failed one too): `factory doctor` judges the job by this file's age.
# A quiet run writes no log line, so the log's age says nothing.
touch "$STATE_DIR/board-sync-last-run" 2>/dev/null || true

CACHE="$STATE_DIR/board-all.json"
HISTORY="$STATE_DIR/board-history.json"   # { "KEY-1": { created_at, updated_at, changes: [ {from, to, at} ] } }
HIST_BATCH=10        # issues per history query: 10 x 100 entries stays far under Linear's query complexity limit
HIST_PAGE=100
HIST_MAX_BATCHES=60  # most history queries in one sync; a bigger backfill carries on at the next sync
HIST_MAX_PAGES=10    # most extra pages for one issue with a very long history
HIST_OK=1
CURRENT=$(cat "$STATE_DIR/linear-changed" 2>/dev/null || true)
CURRENT=${CURRENT:-unset}
# Linear is only called when the marker moved.
FETCH=1
if [ -f "$STORED_MARKER" ] && [ -f "$CACHE" ]; then
  if [ "$(cat "$STORED_MARKER")" = "$CURRENT" ]; then FETCH=0; fi
  # The gate hasn't written a marker yet but we have a board: wait for it.
  if [ "$CURRENT" = unset ]; then FETCH=0
  # A board cached before the history existed: fetch once so past changes are cached too.
  elif [ ! -f "$HISTORY" ]; then FETCH=1; fi
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/sync-board.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

# Leave the marker alone so the next run retries.
fail() {
  log "update failed: $1"
  exit 0
}

QUERY="query(\$after: String) { issues(first: $PAGE_SIZE, after: \$after, filter: { team: { key: { eq: \"$TEAM\" } } }) { pageInfo { hasNextPage endCursor } nodes { id identifier title url priority createdAt updatedAt completedAt state { name } project { name } labels(first: 10) { nodes { name } } attachments(first: 5) { nodes { url } } comments(last: 5) { nodes { body url createdAt } } } } }"

if [ $FETCH = 0 ]; then
  exit 0
fi
{
lt_read_mode "$KEY_SERVICE" "$APP_SERVICE" >/dev/null || fail "no Linear credentials in the Keychain (store the app's <client id>:<client secret> in '$APP_SERVICE-client'; docs/factory/setup.md)"
# linear_read <json body>: the reply on stdout, with the app token (fetched and renewed by lib-linear-token.sh) or the
# personal key; the token or key never leaves lib-linear-token.sh (BUL-74).
linear_read() { lt_read "$KEY_SERVICE" "$APP_SERVICE" "$API_URL" "$WRITE_TIMEOUT" "$1"; }

echo '[]' > "$TMP/all.json"
AFTER=null
for _ in $(seq 1 40); do
  BODY=$(jq -nc --arg q "$QUERY" --argjson after "$AFTER" '{query: $q, variables: {after: $after}}')
  RESPONSE=$(linear_read "$BODY" 2>/dev/null) || {
    fail "Linear request failed: $(printf '%s' "${RESPONSE:0:80}" | tr '\n' ' ')"; }
  if ! printf '%s' "$RESPONSE" | jq -e '.data.issues.nodes' >/dev/null 2>&1; then
    fail "unexpected Linear response: $(printf '%s' "$RESPONSE" | jq -r '.errors[0].message // "no data"' 2>/dev/null | cut -c1-80)"
  fi
  printf '%s' "$RESPONSE" | jq -c '.data.issues.nodes' > "$TMP/page.json"
  jq -c -s '.[0] + .[1]' "$TMP/all.json" "$TMP/page.json" > "$TMP/all2.json" && mv "$TMP/all2.json" "$TMP/all.json"
  if [ "$(printf '%s' "$RESPONSE" | jq -r '.data.issues.pageInfo.hasNextPage')" = true ]; then
    AFTER=$(printf '%s' "$RESPONSE" | jq -c '.data.issues.pageInfo.endCursor')
  else
    break
  fi
done
mkdir -p "$STATE_DIR"
cp "$TMP/all.json" "$CACHE.tmp" && mv "$CACHE.tmp" "$CACHE"

# State history: only issues whose updatedAt differs from the cached copy are fetched. A failure here keeps the
# board and the history gathered so far, and leaves the marker alone so the next run retries.
hist_call() { # $1 = query, $2 = variables (JSON); the reply goes to $TMP/hist-reply.json
  local body
  body=$(jq -nc --arg q "$1" --argjson v "$2" '{query: $q, variables: $v}')
  linear_read "$body" > "$TMP/hist-reply.json" 2>/dev/null \
    && jq -e '.data' "$TMP/hist-reply.json" >/dev/null 2>&1
}
HQ_FIELDS='history(first: '"$HIST_PAGE"', after: $after) { pageInfo { hasNextPage endCursor } nodes { createdAt fromState { name } toState { name } } }'
HQ_BATCH='query($ids: [ID!], $after: String) { issues(first: '"$HIST_BATCH"', filter: { id: { in: $ids } }) { nodes { id identifier createdAt updatedAt '"$HQ_FIELDS"' } } }'
HQ_ONE='query($id: String!, $after: String) { issue(id: $id) { '"$HQ_FIELDS"' } }'
# history nodes -> state changes (a change of anything but the state has no toState)
HIST_JQ='[.[] | select(.toState != null) | {from: (.fromState.name // null), to: .toState.name, at: .createdAt}]'
if jq -e . "$HISTORY" >/dev/null 2>&1; then cp "$HISTORY" "$TMP/hist.json"; else echo '{}' > "$TMP/hist.json"; fi
jq -c --slurpfile old "$TMP/hist.json" --argjson n "$HIST_BATCH" '
  [.[] | select(.id != null and .updatedAt != null and (($old[0][.identifier].updated_at // "") != .updatedAt)) | .id]
  | . as $a | [range(0; length; $n) | $a[.:(. + $n)]][]' "$TMP/all.json" > "$TMP/hist-batches" 2>/dev/null
NB=0
while IFS= read -r IDS; do
  [ -n "$IDS" ] || continue
  NB=$((NB + 1))
  if [ "$NB" -gt "$HIST_MAX_BATCHES" ]; then HIST_OK=0; log "history: more than $HIST_MAX_BATCHES batches; the rest follows at the next sync"; break; fi
  if ! hist_call "$HQ_BATCH" "$(jq -nc --argjson ids "$IDS" '{ids: $ids, after: null}')"; then
    HIST_OK=0; log "history: Linear request failed: $(jq -r '.errors[0].message // empty' "$TMP/hist-reply.json" 2>/dev/null | cut -c1-80)"; break
  fi
  jq -c '.data.issues.nodes // [] | .[]' "$TMP/hist-reply.json" > "$TMP/hist-nodes.jsonl"
  # An id the reply leaves out (deleted or archived) gets an empty entry with the board's updatedAt, so it is not asked for again.
  jq -c --slurpfile all "$TMP/all.json" --argjson ids "$IDS" --slurpfile got "$TMP/hist-reply.json" '
    ($got[0].data.issues.nodes // [] | map(.id)) as $have
    | $all[0][] | select(.id as $i | ($ids | index($i)) != null and ($have | index($i)) == null)
    | {k: .identifier, v: {created_at: .createdAt, updated_at: .updatedAt, changes: []}}' "$TMP/hist-reply.json" 2>/dev/null > "$TMP/hist-missing.jsonl" || : > "$TMP/hist-missing.jsonl"
  while IFS= read -r M; do
    [ -n "$M" ] || continue
    jq -c --argjson m "$M" '.[$m.k] = $m.v' "$TMP/hist.json" > "$TMP/hist2.json" && mv "$TMP/hist2.json" "$TMP/hist.json"
  done < "$TMP/hist-missing.jsonl"
  while IFS= read -r NODE; do
    [ -n "$NODE" ] || continue
    ID=$(jq -r .id <<< "$NODE"); KEYID=$(jq -r .identifier <<< "$NODE")
    CH=$(jq -c ".history.nodes | $HIST_JQ" <<< "$NODE")
    MORE=$(jq -r '.history.pageInfo.hasNextPage' <<< "$NODE"); CUR=$(jq -c '.history.pageInfo.endCursor' <<< "$NODE")
    PG=0
    while [ "$MORE" = true ] && [ "$PG" -lt "$HIST_MAX_PAGES" ]; do
      PG=$((PG + 1))
      if ! hist_call "$HQ_ONE" "$(jq -nc --arg id "$ID" --argjson after "$CUR" '{id: $id, after: $after}')"; then break; fi
      CH=$(jq -c --argjson a "$CH" ".data.issue.history.nodes | $HIST_JQ | \$a + ." "$TMP/hist-reply.json")
      MORE=$(jq -r '.data.issue.history.pageInfo.hasNextPage' "$TMP/hist-reply.json"); CUR=$(jq -c '.data.issue.history.pageInfo.endCursor' "$TMP/hist-reply.json")
    done
    if [ "$MORE" = true ]; then HIST_OK=0; log "history: $KEYID is incomplete; retrying at the next sync"; continue; fi
    jq -c --arg k "$KEYID" --argjson n "$NODE" --argjson ch "$CH" \
      '.[$k] = {created_at: $n.createdAt, updated_at: $n.updatedAt, changes: ($ch | sort_by(.at))}' "$TMP/hist.json" > "$TMP/hist2.json" \
      && mv "$TMP/hist2.json" "$TMP/hist.json"
  done < "$TMP/hist-nodes.jsonl"
done < "$TMP/hist-batches"
cp "$TMP/hist.json" "$HISTORY.tmp" && mv "$HISTORY.tmp" "$HISTORY"
}
if [ "$HIST_OK" = 1 ]; then
  printf '%s\n' "$CURRENT" > "$STORED_MARKER.tmp" && mv "$STORED_MARKER.tmp" "$STORED_MARKER"
fi
