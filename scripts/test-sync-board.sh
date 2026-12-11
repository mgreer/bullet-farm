#!/bin/bash
# Tests for sync-board.sh. A stub `curl` and `security` stand in for
# Linear and the Keychain; no real key or network is touched.
#
#   scripts/test-sync-board.sh
set -uo pipefail
# Hermetic: a run launched by the watcher inherits FACTORY_STATE_DIR / FACTORY_LOG_DIR / FACTORY_REPO from launchd,
# and the gate lets those override the test's own paths. Drop them so the test never touches the live state.
for _v in $(compgen -e | grep '^FACTORY_' || true); do unset "$_v"; done
export FACTORY_CONFIG="$(cd "$(dirname "$0")" && pwd)/fixtures/acme.factory.yaml"

SYNC="$(cd "$(dirname "$0")" && pwd)/sync-board.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/sync-board-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
FAILS=0
check() { if [ "$2" -eq 0 ]; then echo "ok   $1"; else echo "FAIL $1"; FAILS=$((FAILS+1)); fi; }

mkdir "$TMP/bin" "$TMP/state"
# curl stub: counts calls, records the stdin config, prints $TMP/linear.json (or fails).
cat > "$TMP/bin/curl" <<'EOF'
#!/bin/bash
echo call >> "$STUB_DIR/curl-calls"
cat >> "$STUB_DIR/curl-stdin"
[ -f "$STUB_DIR/curl-fail" ] && { echo "curl: (6) Could not resolve host" >&2; exit 6; }
echo "$*" >> "$STUB_DIR/curl-args"
case "$*" in
  *"issue(id"*) cat "$STUB_DIR/history-page.json"; exit 0 ;;
  *"history("*) if [ -f "$STUB_DIR/history-fail" ]; then echo '{"errors":[{"message":"rate limited"}]}'; else cat "$STUB_DIR/history.json"; fi; exit 0 ;;
esac
cat "$STUB_DIR/linear.json"
EOF
cat > "$TMP/bin/security" <<'EOF'
#!/bin/bash
[ -f "$STUB_DIR/no-key" ] && exit 44
# only-key: an older install, the personal key alone (no app token, no client item)
[ -f "$STUB_DIR/only-key" ] && case "$*" in *acme-linear-app*) exit 44 ;; esac
echo SECRETKEY123
EOF
chmod +x "$TMP/bin/curl" "$TMP/bin/security"
export STUB_DIR="$TMP" PATH="$TMP/bin:$PATH"
export ACME_STATE_DIR="$TMP/state"

cat > "$TMP/linear.json" <<'EOF'
{"data":{"issues":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[
{"identifier":"ACM-2","title":"Stuck thing","url":"https://linear.app/x/ACM-2","completedAt":null,"state":{"name":"Needs action"},"project":{"name":"Ingest"},"labels":{"nodes":[]},"attachments":{"nodes":[]},"comments":{"nodes":[{"body":"🤖 Old","url":"https://linear.app/x/ACM-2#c1","createdAt":"2026-10-01T00:00:00Z"},{"body":"human","url":"https://linear.app/x/ACM-2#c3","createdAt":"2026-10-03T00:00:00Z"},{"body":"🤖 Alex must rotate the key","url":"https://linear.app/x/ACM-2#c2","createdAt":"2026-10-02T00:00:00Z"}]}},
{"identifier":"ACM-3","title":"Ready one","url":"https://linear.app/x/ACM-3","completedAt":null,"state":{"name":"Ready to implement"},"project":{"name":"Ingest"},"labels":{"nodes":[]},"attachments":{"nodes":[]},"comments":{"nodes":[]}},
{"identifier":"ACM-4","title":"Working","url":"https://linear.app/x/ACM-4","completedAt":null,"state":{"name":"In Progress"},"project":{"name":"Web"},"labels":{"nodes":[]},"attachments":{"nodes":[]},"comments":{"nodes":[]}},
{"identifier":"ACM-5","title":"Reviewing","url":"https://linear.app/x/ACM-5","completedAt":null,"state":{"name":"In Review"},"project":{"name":"Web"},"labels":{"nodes":[]},"attachments":{"nodes":[{"url":"https://github.com/example/acme/pull/9"}]},"comments":{"nodes":[]}},
{"identifier":"ACM-6","title":"Asking","url":"https://linear.app/x/ACM-6","completedAt":null,"state":{"name":"Spec"},"project":null,"labels":{"nodes":[{"name":"agent-question"}]},"attachments":{"nodes":[]},"comments":{"nodes":[]}},
{"identifier":"ACM-7","title":"Fresh done","url":"https://linear.app/x/ACM-7","completedAt":"2026-10-25T00:00:00.000Z","state":{"name":"Done"},"project":{"name":"Web"},"labels":{"nodes":[]},"attachments":{"nodes":[]},"comments":{"nodes":[]}},
{"identifier":"ACM-8","title":"Old done","url":"https://linear.app/x/ACM-8","completedAt":"2026-10-01T00:00:00.000Z","state":{"name":"Done"},"project":{"name":"Web"},"labels":{"nodes":[]},"attachments":{"nodes":[]},"comments":{"nodes":[]}}
]}}}
EOF
calls() { [ -f "$TMP/curl-calls" ] && wc -l < "$TMP/curl-calls" | tr -d ' ' || echo 0; }
MARK="$TMP/state/.board-marker"; CACHE="$TMP/state/board-all.json"

echo 2026-10-25T10:00:00.000Z > "$TMP/state/linear-changed"
"$SYNC" > "$TMP/out" 2>&1
check "first run fetches once" "$([ "$(calls)" = 1 ]; echo $?)"
check "the issue cache is written" "$([ "$(jq length "$CACHE")" = 7 ]; echo $?)"
check "no board note is written" "$([ -z "$(find "$TMP" -iname '*board*.md')" ]; echo $?)"
check "no park-stuck file: nothing is written to the error output" "$(! grep -qi 'no such file' "$TMP/out"; echo $?)"
check "key not in output or log" "$(! grep -rq SECRETKEY123 "$TMP/out"; echo $?)"
check "app token (the app credentials are stored) passed on stdin to curl as a bearer token" "$(grep -q 'Authorization: Bearer SECRETKEY123' "$TMP/curl-stdin"; echo $?)"
# Same marker: no Linear call.
"$SYNC" > /dev/null 2>&1
check "unchanged marker makes no Linear call" "$([ "$(calls)" = 1 ]; echo $?)"
# A run with no change still records that it ran, and adds no log line.
RAN="$TMP/state/board-sync-last-run"; rm -f "$RAN"
"$SYNC" > "$TMP/quiet-out" 2>&1
check "a run with no change records that it ran" "$([ -f "$RAN" ]; echo $?)"
check "a run with no change prints nothing" "$([ ! -s "$TMP/quiet-out" ]; echo $?)"

# New marker: fetches again.
echo 2026-10-25T11:00:00.000Z > "$TMP/state/linear-changed"
"$SYNC" > /dev/null 2>&1
check "changed marker fetches again" "$([ "$(calls)" -gt 1 ]; echo $?)"
check "marker stored" "$([ "$(cat "$MARK")" = 2026-10-25T11:00:00.000Z ]; echo $?)"

# Linear failure: keep the cache, retry next run.
cp "$CACHE" "$TMP/good.json"
touch "$TMP/curl-fail"
echo 2026-10-25T13:00:00.000Z > "$TMP/state/linear-changed"
"$SYNC" > "$TMP/out" 2>&1
check "failure is logged" "$(grep -q 'update failed: Linear request failed' "$TMP/out"; echo $?)"
check "old cache kept" "$(cmp -s "$CACHE" "$TMP/good.json"; echo $?)"
check "failure does not store the marker" "$([ "$(cat "$MARK")" = 2026-10-25T11:00:00.000Z ]; echo $?)"
n=$(calls)
"$SYNC" > /dev/null 2>&1
check "retries while the marker differs" "$([ "$(calls)" = $((n+1)) ]; echo $?)"
check "key not exposed on failure" "$(! grep -rq SECRETKEY123 "$TMP/out"; echo $?)"
rm "$TMP/curl-fail"
"$SYNC" > /dev/null 2>&1
check "recovery stores the marker" "$([ "$(cat "$MARK")" = 2026-10-25T13:00:00.000Z ]; echo $?)"

# Keychain failure.
touch "$TMP/no-key"
echo 2026-10-25T14:00:00.000Z > "$TMP/state/linear-changed"
n=$(calls)
"$SYNC" > "$TMP/out" 2>&1
check "keychain failure is logged" "$(grep -q 'update failed: no Linear credentials in the Keychain' "$TMP/out"; echo $?)"
check "keychain failure says where to store the app credentials" "$(grep -q 'acme-linear-app-client' "$TMP/out"; echo $?)"
check "keychain failure makes no Linear call" "$([ "$(calls)" = "$n" ]; echo $?)"
rm "$TMP/no-key"

# An older install: the personal key alone is sent as before (no bearer).
touch "$TMP/only-key"; : > "$TMP/curl-stdin"
echo 2026-10-25T14:30:00.000Z > "$TMP/state/linear-changed"
"$SYNC" > "$TMP/out" 2>&1
check "personal key alone: sent raw as before" "$(grep -q '^header = "Authorization: SECRETKEY123"' "$TMP/curl-stdin"; echo $?)"
check "personal key alone: not as a bearer token" "$(! grep -q 'Bearer' "$TMP/curl-stdin"; echo $?)"
rm "$TMP/only-key"

# Bad response.
echo '{"errors":[{"message":"nope"}]}' > "$TMP/linear.json"
echo 2026-10-25T15:00:00.000Z > "$TMP/state/linear-changed"
"$SYNC" > "$TMP/out" 2>&1
check "bad response is logged" "$(grep -q 'unexpected Linear response: nope' "$TMP/out"; echo $?)"
check "bad response keeps the cache" "$(cmp -s "$CACHE" "$TMP/good.json"; echo $?)"

# Log trimming.
for i in $(seq 1 450); do echo line >> "$TMP/board.log"; done
BOARD_SYNC_LOG="$TMP/board.log" "$SYNC" > /dev/null 2>&1
check "log trimmed to 200 lines" "$([ "$(wc -l < "$TMP/board.log" | tr -d ' ')" = 200 ]; echo $?)"

# State history (BUL-18): cached per issue, fetched only for issues whose updatedAt moved, no call when nothing changed.
mkdir -p "$TMP/hstate"
export ACME_STATE_DIR="$TMP/hstate"
write_board() { # $1 = updatedAt of ACM-2
  cat > "$TMP/linear.json" <<EOF3
{"data":{"issues":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[
{"id":"u1","identifier":"ACM-1","title":"One","url":"https://linear.app/x/ACM-1","createdAt":"2026-10-01T00:00:00Z","updatedAt":"2026-10-05T00:00:00Z","completedAt":"2026-10-05T00:00:00Z","state":{"name":"Done"},"project":null,"labels":{"nodes":[]},"attachments":{"nodes":[]},"comments":{"nodes":[]}},
{"id":"u2","identifier":"ACM-2","title":"Two","url":"https://linear.app/x/ACM-2","createdAt":"2026-10-02T00:00:00Z","updatedAt":"$1","completedAt":null,"state":{"name":"In Progress"},"project":null,"labels":{"nodes":[]},"attachments":{"nodes":[]},"comments":{"nodes":[]}},
{"id":"u3","identifier":"ACM-3","title":"Three","url":"https://linear.app/x/ACM-3","createdAt":"2026-10-03T00:00:00Z","updatedAt":"2026-10-06T00:00:00Z","completedAt":null,"state":{"name":"Ready"},"project":null,"labels":{"nodes":[]},"attachments":{"nodes":[]},"comments":{"nodes":[]}}
]}}}
EOF3
}
write_board 2026-10-04T00:00:00Z
cat > "$TMP/history.json" <<'EOF3'
{"data":{"issues":{"nodes":[
{"id":"u1","identifier":"ACM-1","createdAt":"2026-10-01T00:00:00Z","updatedAt":"2026-10-05T00:00:00Z","history":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[
 {"createdAt":"2026-10-05T00:00:00Z","fromState":{"name":"In Progress"},"toState":{"name":"Done"}},
 {"createdAt":"2026-10-04T00:00:00Z","fromState":null,"toState":null},
 {"createdAt":"2026-10-02T00:00:00Z","fromState":{"name":"Ready to implement"},"toState":{"name":"In Progress"}}]}},
{"id":"u2","identifier":"ACM-2","createdAt":"2026-10-02T00:00:00Z","updatedAt":"2026-10-04T00:00:00Z","history":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}},
{"id":"u3","identifier":"ACM-3","createdAt":"2026-10-03T00:00:00Z","updatedAt":"2026-10-06T00:00:00Z","history":{"pageInfo":{"hasNextPage":true,"endCursor":"c1"},"nodes":[
 {"createdAt":"2026-10-06T00:00:00Z","fromState":{"name":"In Review"},"toState":{"name":"Ready"}}]}}
]}}}
EOF3
cat > "$TMP/history-page.json" <<'EOF3'
{"data":{"issue":{"history":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[
 {"createdAt":"2026-10-05T00:00:00Z","fromState":{"name":"In Progress"},"toState":{"name":"In Review"}},
 {"createdAt":"2026-10-04T00:00:00Z","fromState":{"name":"Ready to implement"},"toState":{"name":"In Progress"}}]}}}}
EOF3
rm -f "$TMP/curl-calls" "$TMP/curl-args"
echo 2026-10-25T10:00:00.000Z > "$TMP/hstate/linear-changed"
"$SYNC" > "$TMP/out" 2>&1
H="$TMP/hstate/board-history.json"
check "history: board, one batch and one extra page = 3 calls" "$([ "$(calls)" = 3 ]; echo $?)"
check "history: past changes cached" "$([ "$(jq -c '[.["ACM-1"].changes[] | .from + ">" + .to]' "$H")" = '["Ready to implement>In Progress","In Progress>Done"]' ]; echo $?)"
check "history: changes sorted by time, with their time" "$([ "$(jq -r '.["ACM-1"].changes[0].at' "$H")" = 2026-10-02T00:00:00Z ]; echo $?)"
check "history: later pages are followed" "$([ "$(jq '.["ACM-3"].changes | length' "$H")" = 3 ]; echo $?)"
check "history: creation time and updatedAt kept" "$([ "$(jq -r '.["ACM-2"] | .created_at + " " + .updated_at' "$H")" = '2026-10-02T00:00:00Z 2026-10-04T00:00:00Z' ]; echo $?)"
check "history: all three issues in one batch query" "$([ "$(grep -c '"ids":\["u1","u2","u3"\]' "$TMP/curl-args")" = 1 ]; echo $?)"
check "history: key is not on the command line" "$(grep -q SECRETKEY123 "$TMP/curl-args"; [ $? -ne 0 ]; echo $?)"
"$SYNC" > /dev/null 2>&1
check "history: no tracker change, no call" "$([ "$(calls)" = 3 ]; echo $?)"
# Only ACM-2 changed.
write_board 2026-10-08T00:00:00Z
echo 2026-10-26T10:00:00.000Z > "$TMP/hstate/linear-changed"
cat > "$TMP/history.json" <<'EOF3'
{"data":{"issues":{"nodes":[{"id":"u2","identifier":"ACM-2","createdAt":"2026-10-02T00:00:00Z","updatedAt":"2026-10-08T00:00:00Z","history":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[
 {"createdAt":"2026-10-08T00:00:00Z","fromState":{"name":"Ready to implement"},"toState":{"name":"In Progress"}}]}}]}}}
EOF3
"$SYNC" > /dev/null 2>&1
check "history: a change fetches the board and one batch" "$([ "$(calls)" = 5 ]; echo $?)"
check "history: only the changed issue is asked for" "$([ "$(tail -n 1 "$TMP/curl-args" | grep -c '"ids":\["u2"\]')" = 1 ]; echo $?)"
check "history: changed issue updated" "$([ "$(jq '.["ACM-2"].changes | length' "$H")" = 1 ]; echo $?)"
check "history: unchanged issue kept" "$([ "$(jq '.["ACM-1"].changes | length' "$H")" = 2 ]; echo $?)"
# A failed history query keeps the board and the marker retries.
write_board 2026-10-09T00:00:00Z
echo 2026-10-27T10:00:00.000Z > "$TMP/hstate/linear-changed"
touch "$TMP/history-fail"
"$SYNC" > /dev/null 2>&1
check "history failure: issues still cached" "$([ "$(jq -r '.[1].updatedAt' "$TMP/hstate/board-all.json")" = 2026-10-09T00:00:00Z ]; echo $?)"
check "history failure: marker not stored" "$([ "$(cat "$TMP/hstate/.board-marker")" = 2026-10-26T10:00:00.000Z ]; echo $?)"
check "history failure: old history kept" "$([ "$(jq '.["ACM-2"].changes | length' "$H")" = 1 ]; echo $?)"
rm "$TMP/history-fail"
before=$(calls)
cat > "$TMP/history.json" <<'EOF3'
{"data":{"issues":{"nodes":[{"id":"u2","identifier":"ACM-2","createdAt":"2026-10-02T00:00:00Z","updatedAt":"2026-10-09T00:00:00Z","history":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}]}}}
EOF3
"$SYNC" > /dev/null 2>&1
check "history failure: the next sync retries" "$([ "$(calls)" -gt "$before" ]; echo $?)"
check "history failure: then the marker is stored" "$([ "$(cat "$TMP/hstate/.board-marker")" = 2026-10-27T10:00:00.000Z ]; echo $?)"
check "history failure: retried history cached" "$([ "$(jq -r '.["ACM-2"].updated_at' "$H")" = 2026-10-09T00:00:00Z ]; echo $?)"
# A board cached before this feature: one fetch backfills the history.
rm "$H"; before=$(calls)
"$SYNC" > /dev/null 2>&1
check "history backfill: missing history file triggers a fetch" "$([ "$(calls)" -gt "$before" ] && [ -f "$H" ]; echo $?)"

# An issue the history reply leaves out (deleted or archived) gets an empty entry, so it is not refetched every sync.
write_board 2026-10-10T00:00:00Z
echo 2026-10-28T10:00:00.000Z > "$TMP/hstate/linear-changed"
cat > "$TMP/history.json" <<'EOF3'
{"data":{"issues":{"nodes":[{"id":"u2","identifier":"ACM-2","createdAt":"2026-10-02T00:00:00Z","updatedAt":"2026-10-10T00:00:00Z","history":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}]}}}
EOF3
jq 'del(.["ACM-3"])' "$H" > "$TMP/h.tmp" && mv "$TMP/h.tmp" "$H"
"$SYNC" > /dev/null 2>&1
check "history: an id missing from the reply gets an empty entry" "$([ "$(jq -c '.["ACM-3"] | [.updated_at, (.changes | length)]' "$H")" = '["2026-10-06T00:00:00Z",0]' ]; echo $?)"
before=$(calls); "$SYNC" > /dev/null 2>&1
check "history: the missing id is not asked for again" "$([ "$(calls)" = "$before" ]; echo $?)"

exit $((FAILS > 0))
