# Shared setup for the watcher gate tests (scripts/test-watcher-gate-*.sh). Source it; do not run it.
# It builds a throwaway TMP dir, a fake claude, a fake Linear API (a local server on a port the OS picks), fake gh,
# rescue and osascript, and the helpers the test files use: setup, run_gate, check, orphan_case, stuck_lock and so on.
# Uses throwaway git repos only; never touches the real checkout, Keychain or Linear.
#
# Each test file starts with:   . "$(dirname "$0")/lib-watcher-gate-test.sh"
# and ends with:                finish_tests
set -uo pipefail
# Hermetic: a run launched by the watcher inherits FACTORY_STATE_DIR / FACTORY_LOG_DIR / FACTORY_REPO from launchd,
# and the gate lets those override the test's own paths. Drop them so the test never touches the live state.
for _v in $(compgen -e | grep '^FACTORY_' || true); do unset "$_v"; done
# A real ~/.factory/gate-owner must not stop the gate under test. Set after the unset above, which would drop it.
export FACTORY_OWNER_FILE=/nonexistent/gate-owner

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GATE="$LIB_DIR/watcher-gate.sh"
ROOT="$(cd "$LIB_DIR/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/watcher-gate-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
FAILS=0
. "$LIB_DIR/lib-test-safety.sh"; test_safety_init "$TMP"   # throwaway HOME, recording osascript on PATH

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

echo '[]' > "$TMP/prs-none.json"
cat > "$TMP/response.json" <<'EOF'
{"data":{"issues":{"nodes":[{"identifier":"ACM-1","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"Ready to implement"},"labels":{"nodes":[]},"inverseRelations":{"nodes":[]}}]}}}
EOF
# The fake claude records the checkout's HEAD as it starts (the gate runs it with
# the checkout as its working directory), to prove the fast-forward came first.
cat > "$TMP/fake-claude" <<'FAKE'
#!/bin/bash
git rev-parse HEAD > "$FAKE_CLAUDE_HEAD_FILE"
printf '%s' "$2" > "$FAKE_CLAUDE_HEAD_FILE.prompt"
printf '%s\n' "${@:3}" > "$FAKE_CLAUDE_HEAD_FILE.args"
printf '%s %s %s\n' "${ANTHROPIC_DEFAULT_HAIKU_MODEL:-}" "${ANTHROPIC_DEFAULT_SONNET_MODEL:-}" "${ANTHROPIC_DEFAULT_OPUS_MODEL:-}" > "$FAKE_CLAUDE_HEAD_FILE.env"
exit 0
FAKE
chmod +x "$TMP/fake-claude"

# _build_template: origin (bare) with one commit, a checkout cloned on main, then a
# second commit pushed to origin so the checkout is one behind. Built once per test file.
# setup <name>: a copy of that template (origin, seed, checkout) with its own state and log directories.
_build_template() {
  local d="$TMP/_template"
  mkdir -p "$d"
  git init -q --bare -b main "$d/origin.git"
  git clone -q "$d/origin.git" "$d/seed" 2>/dev/null
  mkdir -p "$d/seed/.claude" "$d/seed/factory/prompts"
  echo "prompt {{project.name}}" > "$d/seed/factory/prompts/sweep-task.md"
  echo upkeep-prompt > "$d/seed/factory/prompts/upkeep-task.md"
  echo finish-prompt > "$d/seed/factory/prompts/finish-task.md"
  cp "$ROOT/factory-models.yaml" "$d/seed/factory-models.yaml"
  cp "$ROOT/scripts/fixtures/acme.factory.yaml" "$d/seed/factory.yaml"
  echo one > "$d/seed/file.txt"
  git -C "$d/seed" add -A && git -C "$d/seed" commit -qm one && git -C "$d/seed" push -q origin HEAD:main
  git clone -q "$d/origin.git" "$d/checkout"
  echo two > "$d/seed/file.txt"
  git -C "$d/seed" commit -qam two && git -C "$d/seed" push -q origin HEAD:main
  TEMPLATE_MAIN=$(git -C "$d/seed" rev-parse HEAD)
}
setup() {
  local d="$TMP/$1" t="$TMP/${SETUP_TEMPLATE:-_template}"
  [ -d "$TMP/_template" ] || _build_template   # the git fixtures are built once per file; each case copies them
  mkdir -p "$d"
  cp -R "$t/origin.git" "$t/seed" "$t/checkout" "$d/"
  git -C "$d/seed" remote set-url origin "$d/origin.git"
  git -C "$d/checkout" remote set-url origin "$d/origin.git"
  ORIGIN_MAIN=$TEMPLATE_MAIN
  CHECKOUT="$d/checkout"
}
# setup_merge <name>: setup, plus branch dev/acm-5-x one commit ahead of main on origin (built once per file, copied
# like the template); sets HEAD_SHA and SEED (the seed clone, with that branch checked out).
setup_merge() {
  if [ ! -d "$TMP/_template_merge" ]; then
    local m="$TMP/_template_merge"
    [ -d "$TMP/_template" ] || _build_template
    mkdir -p "$m"; cp -R "$TMP/_template/origin.git" "$TMP/_template/seed" "$TMP/_template/checkout" "$m/"
    git -C "$m/seed" remote set-url origin "$m/origin.git"; git -C "$m/checkout" remote set-url origin "$m/origin.git"
    git -C "$m/seed" checkout -q -b dev/acm-5-x
    echo change > "$m/seed/feature.txt"; git -C "$m/seed" add -A; git -C "$m/seed" commit -qm feature; git -C "$m/seed" push -q origin dev/acm-5-x
    TEMPLATE_MERGE_HEAD=$(git -C "$m/seed" rev-parse HEAD)
  fi
  SETUP_TEMPLATE=_template_merge setup "$1"
  HEAD_SHA=$TEMPLATE_MERGE_HEAD; SEED="$TMP/$1/seed"
}

run_gate() {
  local d="$TMP/$1"
  FAKE_CLAUDE_HEAD_FILE="$d/claude-head" ACME_REPO="$CHECKOUT" CLAUDE_BIN="${TEST_CLAUDE:-$TMP/fake-claude}" \
    ACME_STATE_DIR="$d/state" ACME_LOG_DIR="$d/logs" \
    ACME_FAKE_RESPONSE="$TMP/response.json" ACME_FAKE_PRS="${PRS_FILE:-$TMP/prs-none.json}" \
    ACME_FAKE_BASE_SHA="${BASE_SHA_FAKE:-base1}" "$GATE" "${@:2}"
  # The run starts in the background; wait for it to release the lock.
  # A lock held by a stuck_lock process that is still alive never releases, so don't wait for it.
  for _ in $(seq 1 50); do
    [ -d "$d/state/watcher.lock" ] || break
    holder=$(cut -f1 "$d/state/watcher.lock/info" 2>/dev/null)
    case " $$ ${STUCK_PIDS:-} " in *" $holder "*) kill -0 "$holder" 2>/dev/null && break ;; esac
    sleep 0.1
  done
  GATE_LOG="$d/logs/gate.log"
}

check() {  # check <description> <command...>
  local desc=$1; shift
  if "$@"; then echo "ok   $desc"; else echo "FAIL $desc"; FAILS=$((FAILS + 1)); fi
}
# file_mtime must print one integer on both BSD and GNU stat.
head_is() { [ "$(git -C "$CHECKOUT" rev-parse "$1")" = "$2" ]; }
logged() { grep -q "$1" "$GATE_LOG"; }
claude_started_at() { [ "$(cat "$TMP/$1/claude-head" 2>/dev/null)" = "$2" ]; }
started() { logged "starting watcher run for: ACM-1"; }

cat > "$TMP/fake-api.py" <<'PY'
# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
import json, os, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
EVENTS, REREAD = sys.argv[1], sys.argv[2]
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        q = body["query"]
        if q.lstrip().startswith("mutation"):
            if os.path.exists(EVENTS + ".fail"):
                data = json.dumps({"errors": [{"message": "Forbidden: " + "x" * 300}]}).encode()
                self.send_response(400); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
                return
            if os.path.exists(EVENTS + ".failcomment") and ("commentCreate" in q or "commentUpdate" in q):
                data = json.dumps({"errors": [{"message": "comment refused"}]}).encode()
                self.send_response(400); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
                return
            kind = "comment" if "commentCreate" in q else "edit" if "commentUpdate" in q else "update"
            with open(EVENTS, "a") as f: f.write("mutation:%s:%s\n" % (kind, json.dumps(body.get("variables"))))
            out = {"data": {"issueUpdate": {"success": True}, "commentCreate": {"success": True}, "commentUpdate": {"success": True}}}
        elif "comments(last" in q:
            with open(EVENTS, "a") as f: f.write("comments\n")
            out = {"data": {"issue": json.load(open(REREAD.replace("reread", "comments")))}}
        elif "AutoSpec" in q or "AutoReady" in q:
            with open(EVENTS + ".queries", "a") as f: f.write("query:%s\n" % ("AutoSpec" if "AutoSpec" in q else "AutoReady"))
            name = "autospec" if "AutoSpec" in q else "autoready"
            path = REREAD.replace("reread", name)
            out = json.load(open(path)) if os.path.exists(path) else {"data": {"issues": {"nodes": []}}}
        elif "issueLabels" in q:
            out = {"data": {"issueLabels": {"nodes": [{"id": "queued-id"}]}}}
        elif "users(filter" in q:
            out = {"data": {"viewer": {"id": "app-id"}, "users": {"nodes": [{"id": "owner-id"}]}, "workflowStates": {"nodes": [{"id": "needs-action-id"}]}}}
        elif "workflowStates" in q:
            out = {"data": {"workflowStates": {"nodes": [{"id": "rti-id" if "Ready to implement" in q else "in-review-id"}]}}}
        else:
            with open(EVENTS, "a") as f: f.write("reread\n")
            out = json.load(open(REREAD))
            if any("mutation:update" in l for l in open(EVENTS)):
                out["data"]["issue"]["state"]["name"] = "Needs action"
        data = json.dumps(out).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
# Bind port 0 so the OS picks a free port (test files run in parallel; a fixed range can collide), then publish it.
srv = HTTPServer(("127.0.0.1", 0), H)
with open(sys.argv[3] + ".tmp", "w") as f: f.write(str(srv.server_address[1]))
os.rename(sys.argv[3] + ".tmp", sys.argv[3])
srv.serve_forever()
PY
EVENTS="$TMP/events"; : > "$EVENTS"
STUCK_PIDS=""
uv run --offline --script "$TMP/fake-api.py" "$EVENTS" "$TMP/reread.json" "$TMP/api-port" &
API_PID=$!; disown
trap 'kill $API_PID $STUCK_PIDS 2>/dev/null; rm -rf "$TMP"' EXIT
for _ in $(seq 1 300); do [ -s "$TMP/api-port" ] && break; sleep 0.1; done
API_PORT=$(cat "$TMP/api-port" 2>/dev/null)
[ -n "$API_PORT" ] || { echo "FAIL the fake API server did not start"; exit 1; }
export ACME_API_URL="http://127.0.0.1:$API_PORT/graphql" ACME_LINEAR_KEY=test-key
cat > "$TMP/fake-gh" <<'FAKE'
#!/bin/bash
echo "gh $*" >> "$EVENTS"
[ "$(pwd -P)" = "$(cd "$ACME_REPO" && pwd -P)" ] || { echo "gh: not in a git repository" >&2; exit 1; }
cat "$FAKE_GH_PRS"
FAKE
cat > "$TMP/fake-rescue" <<'FAKE'
#!/bin/bash
echo "rescue $*" >> "$EVENTS"
[ -n "${FAKE_RESCUE_FAIL:-}" ] && { echo "push rejected"; exit 1; }
echo "WIP pushed to $1 (2 files)"
FAKE
cat > "$TMP/fake-osascript" <<'FAKE'
#!/bin/bash
echo "notify $*" >> "$EVENTS"
FAKE
chmod +x "$TMP/fake-gh" "$TMP/fake-rescue" "$TMP/fake-osascript"
export GH_BIN="$TMP/fake-gh" ACME_RESCUE_SCRIPT="$TMP/fake-rescue" OSASCRIPT_BIN="$TMP/fake-osascript"
export EVENTS FAKE_GH_PRS="$TMP/gh-prs.json"   # what fake gh prints; prs.json (below) is the gate's own PR list for upkeep

# mk_response <claim age minutes> <state>: one watcher issue with a claim comment of that age
mk_response() {
  local ts; ts=$(date -u -r $(( $(date -u +%s) - $1 * 60 )) '+%Y-%m-%dT%H:%M:%S.000Z' 2>/dev/null || date -u -d "@$(( $(date -u +%s) - $1 * 60 ))" '+%Y-%m-%dT%H:%M:%S.000Z')
  cat > "$TMP/response.json" <<JSON
{"data":{"issues":{"nodes":[{"identifier":"ACM-9","branchName":"dev/acm-9-x","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"$2"},"labels":{"nodes":[{"name":"watcher"}]},"inverseRelations":{"nodes":[]}}]}}}
JSON
  local extra=""
  if [ -n "${EXTRA_COMMENT_MIN:-}" ]; then  # a second 🤖 comment, EXTRA_COMMENT_MIN minutes old
    local ets; ets=$(date -u -r $(( $(date -u +%s) - EXTRA_COMMENT_MIN * 60 )) '+%Y-%m-%dT%H:%M:%S.000Z' 2>/dev/null || date -u -d "@$(( $(date -u +%s) - EXTRA_COMMENT_MIN * 60 ))" '+%Y-%m-%dT%H:%M:%S.000Z')
    extra=",{\"body\":\"$EXTRA_COMMENT_BODY\",\"createdAt\":\"$ets\"}"
  fi
  cat > "$TMP/comments.json" <<JSON
{"comments":{"nodes":[{"body":"${CLAIM_BODY:-🤖 Claimed — w-20261106-1226-573f, branch dev/acm-9-x}","createdAt":"$ts"}$extra]}}
JSON
}
reread_json() {  # reread_json <state> <labels...>: what Linear says when the gate re-reads the issue
  local st=$1; shift
  local ls="" l; for l in "$@"; do ls="$ls{\"id\":\"id-$l\",\"name\":\"$l\"},"; done
  echo "{\"data\":{\"issue\":{\"id\":\"uuid-9\",\"state\":{\"name\":\"$st\"},\"labels\":{\"nodes\":[${ls%,}]}}}}" > "$TMP/reread.json"
}
orphan_case() {  # orphan_case <name> <claim age min> <state> <prs json> [lock]
  setup "$1"; : > "$EVENTS"
  mk_response "$2" "$3"; echo "$4" > "$FAKE_GH_PRS"; reread_json "$3" watcher ${EXTRA_LABEL:-}
  mkdir -p "$TMP/$1/logs"
  printf '%b' "${RUN_LOG_BODY:-tail of the old run\nexit 1\n}" > "$TMP/$1/logs/run-20261106-120000.log"
  [ -n "${OTHER_LOG_BODY:-}" ] && printf '%b' "$OTHER_LOG_BODY" > "$TMP/$1/logs/run-20261107-000000.log"
  if [ -n "${5:-}" ]; then
    mkdir -p "$TMP/$1/state/watcher.lock"
    printf '%s\t%s\t%s\n' "$$" "$(date -u +%s)" "$(ps -o lstart= -p $$ | sed 's/^ *//')" > "$TMP/$1/state/watcher.lock/info"
  fi
  run_gate "$1"
}
mutations() { grep -c '^mutation' "$EVENTS"; }
untouched() { [ "$(mutations)" = 0 ]; }
no_claude() { [ ! -e "$TMP/$1/claude-head" ]; }
no_run_started() { ! grep -q 'starting watcher run' "$GATE_LOG"; }

# Short run-log lines that follow the real stream-json format (Claude Code, one object per line), with no private data.
# result_line <text> [api_error_status]: the final result of a failed run
result_line() {
  jq -nc --arg t "$1" --arg s "${2:-}" '{type:"result",subtype:"success",is_error:true,terminal_reason:"api_error",result:$t} + (if $s == "" then {} else {api_error_status:($s|tonumber)} end)'
}
# assistant_line <error|-> [parent id|-]: an assistant message; a subagent message has a parent_tool_use_id
assistant_line() {
  jq -nc --arg e "$1" --arg p "${2:--}" '{type:"assistant",parent_tool_use_id:(if $p == "-" then null else $p end),message:{role:"assistant",content:[{type:"text",text:"hello"}]}} + (if $e == "-" then {} else {error:$e} end)'
}
# rate_limit_line <status> <resetsAt>
rate_limit_line() {
  jq -nc --arg s "$1" --argjson r "$2" '{type:"rate_limit_event",rate_limit_info:{status:$s,resetsAt:$r,rateLimitType:"five_hour"}}'
}

# Usage-limit back-off. Leaves one Ready issue so a run would start without it.
backoff_case() {  # backoff_case <name> <log text>
  setup "$1"; : > "$EVENTS"
  echo '{"data":{"issues":{"nodes":[{"identifier":"ACM-1","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"Ready to implement"},"labels":{"nodes":[]},"inverseRelations":{"nodes":[]}}]}}}' > "$TMP/response.json"
  mkdir -p "$TMP/$1/logs"
  printf '%s\n%s\n' "$2" "${3:-exit 1}" > "$TMP/$1/logs/run-20261106-120000.log"
  run_gate "$1"
}

cat > "$TMP/no-sweep.json" <<'EOF'
{"data":{"issues":{"nodes":[]},"latest":{"nodes":[]}}}
EOF
cat > "$TMP/sweep.json" <<'EOF'
{"data":{"issues":{"nodes":[{"identifier":"ACM-1","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"Ready to implement"},"labels":{"nodes":[]},"inverseRelations":{"nodes":[]}}]}}}
EOF
pr() {  # pr <number> <branch> <draft> <mergeState> <check conclusion>
  printf '{"number":%s,"headRefName":"%s","headRefOid":"head%s","isDraft":%s,"mergeStateStatus":"%s","statusCheckRollup":[{"__typename":"CheckRun","name":"web","status":"COMPLETED","conclusion":"%s"},{"__typename":"StatusContext","state":"SUCCESS"}]}' \
    "$1" "$2" "$1" "$3" "$4" "$5"
}
{ echo "["
  pr 1 dev/acm-1-behind false BEHIND SUCCESS; echo ,
  pr 2 dev/acm-2-dirty false DIRTY SUCCESS; echo ,
  pr 3 dev/acm-3-red false BLOCKED FAILURE; echo ,
  pr 4 dev/acm-4-ok false CLEAN SUCCESS; echo ,
  pr 5 dev/acm-5-draft true BEHIND FAILURE; echo ,
  pr 6 other/branch false BEHIND FAILURE; echo ,
  pr 7 dev/acm-7-unknown false UNKNOWN SUCCESS; echo ,
  pr 8 dev/acm-8-blocked false BLOCKED SUCCESS
  echo "]"; } > "$TMP/prs.json"
upkeep_prs() { echo "$1" | grep 'PR upkeep run for' | grep -o '#[0-9]*' | tr '\n' ' '; }

HOUR_AGO=$(date -v-1H +%Y%m%d%H%M 2>/dev/null || date -d "1 hour ago" +%Y%m%d%H%M)
# stuck_lock <name> <sleep|busy> <log age: old|new> <minutes since start> [cap line]
stuck_lock() {
  local d="$TMP/$1" pid
  setup "$1"; mkdir -p "$d/logs" "$d/state/watcher.lock"
  if [ "$2" = busy ]; then perl -e 'setpgrp(0,0); 1 while 1' & else perl -e 'setpgrp(0,0); exec @ARGV' sleep 300 & fi
  pid=$!; STUCK_PIDS="$STUCK_PIDS $pid"; STUCK_PID=$pid; sleep 0.3
  printf 'w-20261106-1226-573f\n{"type":"assistant"}\n' > "$d/logs/run-20261106-120000.log"
  [ "$3" = old ] && touch -t "$HOUR_AGO" "$d/logs/run-20261106-120000.log"
  printf '%s\t%s\t%s\n' "$pid" "$(( $(date -u +%s) - $4 * 60 ))" "$(ps -o lstart= -p $pid | sed 's/^ *//')" > "$d/state/watcher.lock/info"
  printf '%s\n' "$d/logs/run-20261106-120000.log" > "$d/state/watcher.lock/log"
  [ -n "${5:-}" ] && printf '%b\n' "$5" > "$d/state/watcher.lock/cap"
  return 0
}
alive() { kill -0 "$1" 2>/dev/null; }
dead() { ! kill -0 "$1" 2>/dev/null; }
reap() { kill -KILL "$1" 2>/dev/null; wait "$1" 2>/dev/null; }
last_line_is() { tail -n 1 "$1" | grep -q -- "$2"; }

status_is() { [ "$(jq -r .state "$TMP/$1/state/watcher-status.json" 2>/dev/null)" = "$2" ]; }
# q_response <ready labels json> [queued-list json] [rfr-list json]: one Ready issue ACM-1 (uuid u1)
q_response() {
  cat > "$TMP/response.json" <<JSON
{"data":{"issues":{"nodes":[{"id":"u1","identifier":"ACM-1","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"Ready to implement"},"labels":{"nodes":$1},"inverseRelations":{"nodes":[]}}]},
 "queued":{"nodes":${2:-[]}},"rfr":{"nodes":${3:-[]}}}}
JSON
}
held_run() {  # held_run <name>: a live run holding the lock, with its meta
  stuck_lock "$1" sleep new 5
  printf '{"id":"20261107-081800","kind":"sweep","issues":["ACM-102"]}\n' > "$TMP/$1/state/watcher.lock/meta"
  printf '45\tS\n' > "$TMP/$1/state/watcher.lock/cap"
}

fin_response() {  # fin_response <state> <labels json>: ACM-1 (uuid u1)
  cat > "$TMP/response.json" <<JSON
{"data":{"issues":{"nodes":[{"id":"u1","identifier":"ACM-1","branchName":"dev/acm-1-x","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"$1"},"labels":{"nodes":$2},"inverseRelations":{"nodes":[]}}]}}}
JSON
}
fin_setup() {  # fin_setup <name> [pending line]
  setup "$1"; : > "$EVENTS"; mkdir -p "$TMP/$1/state"
  printf '%s\n' "${2:-ACM-1 head1}" > "$TMP/$1/state/finish-pending"
}
fin_started() { logged "starting finish run for: ACM-1"; }
no_prompt() { [ ! -f "$TMP/$1/claude-head.prompt" ]; }

two_issues() {  # ACM-1 sized S and ACM-2 sized M, both Ready to implement
  cat > "$TMP/response.json" <<'JSON'
{"data":{"issues":{"nodes":[{"id":"u1","identifier":"ACM-1","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"Ready to implement"},"labels":{"nodes":[{"id":"s","name":"S"}]},"inverseRelations":{"nodes":[]}},{"id":"u2","identifier":"ACM-2","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"Ready to implement"},"labels":{"nodes":[{"id":"m","name":"M"}]},"inverseRelations":{"nodes":[]}}]}}}
JSON
}
mod_models() { ls "$TMP/$1"/logs/run-*.models.json 2>/dev/null | head -n 1; }
impl_model() { jq -r --arg i "$2" '.issues[$i].roles.implementer.model' "$(mod_models "$1")"; }
set_override() { mkdir -p "$TMP/$1/state"; printf '%s\n' "$2" > "$TMP/$1/state/models.local.yaml"; }

finish_tests() {
  test_safety_check
  echo
  if [ "$FAILS" = 0 ]; then echo "all passed"; else echo "$FAILS failed"; exit 1; fi
}
