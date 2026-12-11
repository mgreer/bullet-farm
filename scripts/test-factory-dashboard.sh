#!/bin/bash
# Hermetic test for factory-dashboard.py: throwaway state and log dirs, a free port, no config file, no network.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
for v in $(env | grep -oE '^(FACTORY|BULLET)[A-Z_]*' ); do unset "$v"; done
T=$(mktemp -d); trap 'kill $PID 2>/dev/null; rm -rf "$T"' EXIT
mkdir -p "$T/state" "$T/logs"
# The page is a build output that this test does not make (no npm here): a small fixture build stands in for it.
mkdir -p "$T/dist"; cp -R "$HERE/fixtures/dashboard-dist/." "$T/dist/"; export FACTORY_DASHBOARD_DIST="$T/dist"
PASS=0; FAIL=0
ok() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1: want '$3', got '$2'"; fi; }

cat > "$T/state/runs.jsonl" <<'J'
{"run_id":"r1","kind":"sweep","issues":["ACM-1"],"started_at":"2026-01-02T10:00:00Z","ended_at":"2026-01-02T10:30:00Z","wall_seconds":1800,"cost_usd":1.5,"exit":0,"by_model":{"m-a":{"input_tokens":10,"output_tokens":20,"cache_read_tokens":30,"cache_creation_tokens":5,"cost_usd":1.5}}}
{"run_id":"r2","kind":"sweep","issues":["ACM-2"],"started_at":"2026-01-03T10:00:00Z","ended_at":"2026-01-03T10:10:00Z","wall_seconds":600,"cost_usd":0.5,"exit":1}
J
echo '[{"identifier":"ACM-3","title":"Queued thing","url":"https://t.example/ACM-3","state":{"name":"Ready to implement"},"labels":{"nodes":[]},"attachments":{"nodes":[]},"comments":{"nodes":[]}}]' > "$T/state/board-all.json"
printf '%s\n' '2026-01-03 10:11:00 error: Linear API request failed: curl: (6) Could not resolve host' '2026-01-03 10:12:00 ACM-2: moved to Needs action' '2026-01-03 10:13:00 [other] error: not ours' > "$T/logs/gate.log"
printf '%s\n' '{"type":"assistant","message":{"id":"m1","model":"m-a","content":[{"type":"text","text":"hello"}],"usage":{"output_tokens":3}}}' 'exit 0' > "$T/logs/run-1.log"

PORT=$((20000 + RANDOM % 20000))
"$HERE/factory-dashboard.sh" --config "$T/none.yaml" --state-dir "$T/state" --log-dir "$T/logs" --global-dir "$T/state" --port "$PORT" >"$T/out" 2>&1 &
PID=$!
for _ in $(seq 1 40); do curl -sf --max-time 2 "http://127.0.0.1:$PORT/api/logs" >/dev/null 2>&1 && break; sleep 0.25; done
U="http://127.0.0.1:$PORT"

S=$(curl -s "$U/api/status")
ok "queue has the ready issue" "$(jq -r '.board.queue[0].key' <<< "$S")" "ACM-3"
ok "runs read" "$(jq '.runs | length' <<< "$S")" "2"
ok "cost summed per model" "$(jq '.series.models[0].cost' <<< "$S")" "1.5"
ok "error classified" "$(jq -r '[.gate[] | select(.sev == "error")][0].kind' <<< "$S")" "network"
ok "other projects' gate lines left out" "$(jq '[.gate[] | select(.slug == "other")] | length' <<< "$S")" "0"
ok "idle without a lock" "$(jq -r '.live.run' <<< "$S")" "null"
ok "page served" "$(curl -s -o /dev/null -w '%{http_code}' "$U/")" "200"
ok "the page carries a token the server made" "$(curl -s "$U/" | grep -c 'name="doctor-token" content="[0-9A-Za-z_-]\{16,\}"')" "1"
ok "no script-src 'unsafe-inline'" "$(curl -s -D - -o /dev/null "$U/" | grep -i '^content-security-policy' | grep -c "script-src 'self';")" "1"
ok "no unsafe-inline for scripts, styles may keep it" "$(curl -s -D - -o /dev/null "$U/" | grep -i '^content-security-policy' | grep -o "script-src[^;]*" | grep -c unsafe-inline)" "0"
ok "an asset is served as javascript" "$(curl -s -o /dev/null -w '%{http_code} %{content_type}' "$U/assets/app.js")" "200 text/javascript; charset=utf-8"
echo "{}" > "$T/dist/assets/site.webmanifest"
ok "a web manifest is served with its type" "$(curl -s -o /dev/null -w '%{http_code} %{content_type}' "$U/assets/site.webmanifest")" "200 application/manifest+json"
ok "a stylesheet is served as css" "$(curl -s -o /dev/null -w '%{content_type}' "$U/assets/app.css")" "text/css; charset=utf-8"
echo outside > "$T/outside-asset.js"; ln -s "$T/outside-asset.js" "$T/dist/assets/link.js"; ln -s "$T/state" "$T/dist/assets/linkdir"
ok "an asset symlink pointing outside the build is refused" "$(curl -s -o /dev/null -w '%{http_code}' "$U/assets/link.js")" "404"
ok "a path above the assets is refused" "$(curl -s --path-as-is -o /dev/null -w '%{http_code}' "$U/assets/../../outside-asset.js")" "404"
ok "an encoded path above the assets is refused" "$(curl -s --path-as-is -o /dev/null -w '%{http_code}' "$U/assets/..%2f..%2foutside-asset.js")" "404"
ok "index.html is not served as an asset" "$(curl -s --path-as-is -o /dev/null -w '%{http_code}' "$U/assets/../index.html")" "404"
ok "a directory in assets is refused" "$(curl -s -o /dev/null -w '%{http_code}' "$U/assets/linkdir")" "404"
ok "a file that is not an asset type is refused" "$(curl -s -o /dev/null -w '%{http_code}' "$U/assets/app.txt")" "404"
ok "pretty run log" "$(curl -s "$U/api/log?name=run-1.log&pretty=1" | head -n 1)" "assistant: hello"
ok "grep filter keeps the match only" "$(curl -s "$U/api/log?name=gate.log&grep=moved" | grep -c '')" "1"
ok "grep filter kept the right line" "$(curl -s "$U/api/log?name=gate.log&grep=moved" | grep -c 'moved to Needs action')" "1"
echo secret > "$T/outside.txt"; ln -s "$T/outside.txt" "$T/logs/link.log"; ln -s "$T/state" "$T/logs/linkdir"
ok "symlink escape refused" "$(curl -s -o /dev/null -w '%{http_code}' "$U/api/log?name=link.log")" "404"
ok "symlinks not listed" "$(curl -s "$U/api/logs" | jq '[.[] | select(.name | startswith("link"))] | length')" "0"
mkdir -p "$T/logs/run-1.procedures/agents"; echo brief > "$T/logs/run-1.procedures/agents/a.md"
ok "nested procedure files listed" "$(curl -s "$U/api/logs" | jq '[.[] | select(.name == "run-1.procedures/agents/a.md")] | length')" "1"
ok "nested procedure file served" "$(curl -s "$U/api/log?name=run-1.procedures/agents/a.md")" "brief"
ok "path traversal refused" "$(curl -s -o /dev/null -w '%{http_code}' "$U/api/log?name=../state/runs.jsonl")" "404"
ok "absolute path refused" "$(curl -s -o /dev/null -w '%{http_code}' --path-as-is "$U/api/log?name=/etc/passwd")" "404"
ok "foreign Host refused" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: evil.example' "$U/api/status")" "403"
ok "Host bulletfarm.localhost accepted" "$(curl -s -o /dev/null -w '%{http_code}' -H "Host: bulletfarm.localhost:$PORT" "$U/api/status")" "200"
ok "Host bulletfarm.localhost without a port accepted" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: bulletfarm.localhost' "$U/api/status")" "200"
ok "Host [::1] accepted" "$(curl -s -o /dev/null -w '%{http_code}' -H "Host: [::1]:$PORT" "$U/api/status")" "200"
ok "a subdomain of the name is refused" "$(curl -s -o /dev/null -w '%{http_code}' -H "Host: evil.bulletfarm.localhost:$PORT" "$U/api/status")" "403"
ok "the name as a suffix of another is refused" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: bulletfarm.localhost.evil.example' "$U/api/status")" "403"
ok "no Host header value is refused" "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host:' "$U/api/status")" "403"
ok "answers on ::1 too" "$(curl -s -g -o /dev/null -w '%{http_code}' "http://[::1]:$PORT/api/status")" "200"
# nothing listens on a network interface: only loopback sockets are open
LISTEN=$(lsof -nP -iTCP:"$PORT" -sTCP:LISTEN 2>/dev/null | awk 'NR>1 {print $9}' | LC_ALL=C sort -u | tr '\n' ' ')
ok "listens on loopback only" "$LISTEN" "127.0.0.1:$PORT [::1]:$PORT "
ok "no writes to state" "$(ls "$T/state" | tr '\n' ' ')" "board-all.json runs.jsonl "

# a live run, from a lock like the gate writes; a line that is JSON but not an object must not break anything
echo '123' >> "$T/logs/run-1.log"
mkdir "$T/state/watcher.lock"
printf '%s\t%s\tx\n' "$$" "$(($(date +%s) - 7300))" > "$T/state/watcher.lock/info"
echo '{"id":"r3","kind":"sweep","issues":["ACM-3"]}' > "$T/state/watcher.lock/meta"
echo "$T/logs/run-1.log" > "$T/state/watcher.lock/log"
printf '45\tS\n' > "$T/state/watcher.lock/cap"
echo 7200 > "$T/state/watcher.lock/slept"
L=$(curl -s "$U/api/live")
ok "live run issue" "$(jq -r '.runs[0].issues[0]' <<< "$L")" "ACM-3"
ok "live run cap" "$(jq '.runs[0].cap_minutes' <<< "$L")" "45"
ok "slept is in seconds" "$(jq '.runs[0].slept_seconds' <<< "$L")" "7200"
ok "live input tokens only" "$(jq '.runs[0].progress.models["m-a"] | has("output_tokens")' <<< "$L")" "false"
ok "non-object log line survives" "$(curl -s -o /dev/null -w '%{http_code}' "$U/api/status")" "200"
kill $PID; wait $PID 2>/dev/null

# A registry of several projects (BUL-24): each with its own config, state dir, log dir and tracker; a shared gate with
# one lock and one log dir; two gate jobs in launchd (the plists and launchctl are stand-ins).
G="$T/global"; A="$T/agents"; mkdir -p "$G/projects/acme" "$G/projects/broken" "$T/shared" "$T/own-acme" "$T/own-harbor" \
  "$T/harbor-state" "$A" "$T/other-gate" "$T/repo-acme" "$T/repo-harbor" "$T/repo-broken" "$T/notes-acme"
cat > "$T/acme.yaml" <<Y
project: {name: Acme, slug: acme, github: acme-org/acme, repo_path: $T/repo-acme}
tracker:
  team_key: ACM
  workspace_url: https://acme.example/ws-a
  workspace_name: Acme Workspace
  key_keychain_service: acme-linear-item
  api_key: SECRET-TOKEN-123
paths: {log_dir: $T/own-acme, launchd_prefix: com.acme}
sizes: {caps_minutes: {S: 45, M: 90}}
automation: {merge: {enabled: true}}
Y
cat > "$T/harbor.yaml" <<Y
project: {name: Harbor, slug: harbor, github: harbor-org/harbor, repo_path: $T/repo-harbor}
tracker:
  team_key: HBR
  workspace_url: https://harbor.example/ws-b
  statuses: {ready_to_implement: Approved, in_progress: Doing, in_review: Review, ready: Mergeable, needs_action: Blocked, done: Shipped}
paths: {log_dir: $T/own-harbor, launchd_prefix: com.harbor}
Y
cat > "$T/twin.yaml" <<Y
project: {name: Twin, slug: twin}
tracker: {team_key: TWN, workspace_url: https://twin.example/ws-c}
paths: {log_dir: $T/own-harbor}
Y
printf 'project: [unclosed\n  name: x: y\n' > "$T/broken.yaml"
cat > "$G/projects.yaml" <<Y
global:
  log_dir: $T/shared
projects:
  - {slug: acme, repo: $T/repo-acme, config: $T/acme.yaml}
  - {slug: harbor, repo: $T/repo-harbor, config: $T/harbor.yaml, state_dir: $T/harbor-state}
  - {slug: broken, repo: $T/repo-broken, config: $T/broken.yaml}
Y
echo '{"checked_at":"2026-01-03T10:00:00Z","state":"backoff","backoff_until":"2026-01-03T11:00:00Z"}' > "$G/watcher-status.json"
printf '%s\n' '[{"identifier":"ACM-4","state":{"name":"Done"},"labels":{"nodes":[{"name":"needs-human"}]}},{"identifier":"ACM-5","state":{"name":"In Progress"},"labels":{"nodes":[{"name":"watcher"}]}},{"identifier":"ACM-6","title":"Acme queued","state":{"name":"Ready to implement"},"labels":{"nodes":[]}}]' > "$G/projects/acme/board-all.json"
echo ACM-5 > "$G/projects/acme/park-stuck"
printf '%s\n' '[{"identifier":"HBR-1","title":"Harbor queued","state":{"name":"Approved"},"labels":{"nodes":[]}},{"identifier":"HBR-2","state":{"name":"Shipped"},"completedAt":"2026-01-03T09:00:00Z","labels":{"nodes":[]}}]' > "$T/harbor-state/board-all.json"
echo '{"run_id":"a1","kind":"sweep","issues":["ACM-4"],"started_at":"2026-01-03T10:00:00Z","wall_seconds":60,"cost_usd":1.0,"exit":0,"by_model":{"m-a":{"output_tokens":7,"cost_usd":1.0}}}' > "$G/projects/acme/runs.jsonl"
echo '{"run_id":"h1","kind":"sweep","issues":["HBR-2"],"started_at":"2026-01-03T10:05:00Z","wall_seconds":120,"cost_usd":2.0,"exit":1}' > "$T/harbor-state/runs.jsonl"
printf '%s\n' '2026-01-03 10:00:00 [harbor] sleep gap: no gate tick for 60 min (since 09:00); x' \
  '2026-01-03 10:01:00 [harbor] error: harbor-only trouble' '2026-01-03 10:02:00 [acme] models: acme-only trouble; no run started' \
  '2026-01-03 10:03:00 registry: error: duplicate slug somewhere' '2026-01-03 10:04:00 [acme] ACM-4: moved to Needs action' > "$T/shared/gate.log"
printf '%s\n' '2026-01-03 10:00:30 sleep gap: no gate tick for 60 min (since 09:00); x' > "$T/own-acme/gate.log"
echo acme-run > "$T/shared/run-20260103-100000-acme.log"; echo harbor-run > "$T/shared/run-20260103-100500-harbor.log"
mkdir -p "$T/shared/run-20260103-100000-acme.procedures" "$T/shared/run-20260103-100500-harbor.procedures"
echo acme-brief > "$T/shared/run-20260103-100000-acme.procedures/a.md"; echo harbor-brief > "$T/shared/run-20260103-100500-harbor.procedures/a.md"
echo secret > "$T/outside.txt"; ln -s "$T/outside.txt" "$T/own-acme/link.log"; echo own > "$T/own-harbor/board-sync.log"
# the config the gate last read (acme's file now differs from it: the workspace changed), and the models it validated
yq -o=json . "$T/acme.yaml" | jq -c '.tracker.workspace_url = "https://acme.example/ws-OLD" | .limits = {tick_seconds: 120, max_issues_per_run: 3, api_note: "LIMITSECRET-777"}' > "$G/projects/acme/config.json"
echo '{"roles":{"implementer":{"model":"m-impl","profile":"direct"},"reviewer":{"model":"m-rev","profile":"direct","effort":"high"}},"by_size":{"L":{"implementer":{"model":"m-big","effort":"max"}}}}' > "$G/projects/acme/models-last-good.json"
echo harbor > "$G/next-project"
# gate jobs: the shared gate (serves the registry's projects) and a second, older one for acme's repository
cat > "$A/com.test.gate.plist" <<Y
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>Label</key><string>com.test.gate</string><key>ProgramArguments</key><array><string>/bin/bash</string><string>$G/factory-gate.sh</string></array><key>StartInterval</key><integer>90</integer></dict></plist>
Y
cat > "$A/com.test.gate2.plist" <<Y
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>Label</key><string>com.test.gate2</string><key>ProgramArguments</key><array><string>/bin/bash</string><string>$T/other-gate/watcher-gate.sh</string></array><key>StartInterval</key><integer>120</integer></dict></plist>
Y
echo "$T/repo-acme" > "$T/other-gate/factory-repo"
printf '%s\n' com.test.gate com.acme.board-sync > "$T/loaded"
printf '#!/bin/bash\ngrep -qx "$2" "%s"\n' "$T/loaded" > "$T/launchctl"; chmod +x "$T/launchctl"
export FACTORY_DASHBOARD_LAUNCH_AGENTS="$A" FACTORY_DASHBOARD_LAUNCHCTL="$T/launchctl"
"$HERE/factory-dashboard.sh" --factory-dir "$G" --port "$PORT" >"$T/out" 2>&1 &
PID=$!
for _ in $(seq 1 40); do curl -sf --max-time 2 "$U/api/logs" >/dev/null 2>&1 && break; sleep 0.25; done
S=$(curl -s "$U/api/status")
ok "registry: every project is listed" "$(jq -r '[.projects[].slug] | join(",")' <<< "$S")" "acme,harbor,broken"
ok "registry: all projects' queues in one page" "$(jq -r '[.board.queue[].key] | sort | join(",")' <<< "$S")" "ACM-6,HBR-1"
ok "registry: rows name their project" "$(jq -r '[.board.queue[] | .project] | sort | join(",")' <<< "$S")" "acme,harbor"
ok "registry: each issue links to its own tracker" "$(jq -r '[.board.queue[] | .url] | sort | join(" ")' <<< "$S")" "https://acme.example/ws-a/issue/ACM-6 https://harbor.example/ws-b/issue/HBR-1"
ok "registry: the project in turn runs first" "$(jq -r '.board.queue[0].project + " " + .board.next_project' <<< "$S")" "harbor harbor"
ok "registry: runs of every project" "$(jq -r '[.runs[].project] | join(",")' <<< "$S")" "acme,harbor"
ok "registry: graphs total across projects" "$(jq '[.series.days[].cost] | add | floor' <<< "$S")" "3"
ok "registry: graphs split by project" "$(jq -c '.series.days[0].by_project | map_values(.cost | floor)' <<< "$S")" '{"acme":1,"harbor":2}'
ok "registry: done issues counted per project's own done state" "$(jq '.board.done' <<< "$S")" "2"
ok "registry: a broken config shows its problem" "$(jq -r '[.problems[] | select(.project == "broken")][0].text | startswith("yq could not parse")' <<< "$S")" "true"
ok "registry: the others still work" "$(jq '[.problems[] | select(.project != "broken" and (.text | startswith("no state") | not))] | length' <<< "$S")" "0"
ok "registry: back-off shows under all" "$(jq -r '.live.status.state' <<< "$S")" "backoff"
ok "registry: the stuck claim needs you, the done issue does not" "$(jq -r '[.board.attention[].key] | join(",")' <<< "$S")" "ACM-5"
ok "registry: same sleep gap counted once" "$(jq '[.series.days[].sleep_minutes] | add | . >= 60 and . <= 61' <<< "$S")" "true"
ok "registry: events of every project and the Mac" "$(jq -r '[.gate[] | select(.msg | test("trouble|registry"))] | length' <<< "$S")" "3"

# one project alone
SA=$(curl -s "$U/api/status?project=acme")
ok "filter: only acme's issues" "$(jq -r '[.board.queue[], .board.in_flight[], .board.attention[] | .key] | map(startswith("ACM")) | all' <<< "$SA")" "true"
ok "filter: none of harbor's issues" "$(jq '[.. | .key? // empty | select(startswith("HBR"))] | length' <<< "$SA")" "0"
ok "filter: only acme's runs" "$(jq -r '[.runs[].project] | unique | join(",")' <<< "$SA")" "acme"
ok "filter: harbor's events left out, the Mac's kept" "$(jq -r '[.gate[] | .msg] | map(select(test("harbor-only"))) | length' <<< "$SA")" "0"
ok "filter: the Mac's lines stay" "$(jq -r '[.gate[] | select(.msg | test("registry"))] | length' <<< "$SA")" "1"
ok "filter: acme's own error stays" "$(jq -r '[.gate[] | select(.msg | startswith("models:"))][0].sev' <<< "$SA")" "error"
ok "filter: back-off still shows" "$(jq -r '.live.status.state' <<< "$SA")" "backoff"
ok "filter: costs are acme's" "$(jq '[.series.days[].cost] | add | floor' <<< "$SA")" "1"
ok "filter: the other project is not in the issue costs" "$(jq '[.series.issue_cost[] | select(.key | startswith("HBR"))] | length' <<< "$SA")" "0"
ok "unknown project is a 404" "$(curl -s -o /dev/null -w '%{http_code}' "$U/api/status?project=nope")" "404"
SH=$(curl -s "$U/api/status?project=harbor")
ok "filter: harbor's issue is linked in harbor's workspace" "$(jq -r '.board.queue[0].url' <<< "$SH")" "https://harbor.example/ws-b/issue/HBR-1"
ok "filter: harbor's own state names" "$(jq -r '.board.done' <<< "$SH")" "1"
ok "filter: only harbor's events" "$(jq -r '[.gate[] | select(.msg | test("acme-only|ACM-4"))] | length' <<< "$SH")" "0"
ok "filter: flow needs one project" "$(curl -s "$U/api/flow" | jq -r '.needs_project')" "true"
ok "filter: flow for a project" "$(curl -s "$U/api/flow?project=acme" | jq -r 'has("cycle")')" "true"

# logs: shared run logs by project, each project's own log dir under its name
ok "logs: all projects' run logs" "$(curl -s "$U/api/logs" | jq -r '[.[].name | select(test("^shared/run-.*[a-z]\\.log$"))] | length')" "2"
ok "logs: acme's own log dir is listed under its name" "$(curl -s "$U/api/logs" | jq -r '[.[] | select(.name == "project/acme/gate.log")] | length')" "1"
ok "logs: a symlink in a project's log dir is not listed" "$(curl -s "$U/api/logs" | jq -r '[.[] | select(.name | test("link"))] | length')" "0"
ok "logs: a symlink in a project's log dir is not served" "$(curl -s -o /dev/null -w '%{http_code}' "$U/api/log?name=project/acme/link.log")" "404"
ok "logs: filtered to acme, no run log of harbor listed" "$(curl -s "$U/api/logs?project=acme" | jq -r '[.[].name | select(test("harbor"))] | length')" "0"
ok "logs: filtered to acme, harbor's own dir is not listed" "$(curl -s "$U/api/logs?project=acme" | jq -r '[.[].name | select(startswith("project/harbor"))] | length')" "0"
ok "logs: acme's run log served" "$(curl -s "$U/api/log?project=acme&name=shared/run-20260103-100000-acme.log&pretty=0")" "acme-run"
ok "logs: harbor's run log refused to acme" "$(curl -s -o /dev/null -w '%{http_code}' "$U/api/log?project=acme&name=shared/run-20260103-100500-harbor.log")" "404"
ok "logs: harbor's run log refused through a dot segment" "$(curl -s -o /dev/null -w '%{http_code}' --path-as-is "$U/api/log?project=acme&name=shared/./run-20260103-100500-harbor.log")" "404"
ok "logs: harbor's run log refused in another case" "$(curl -s -o /dev/null -w '%{http_code}' "$U/api/log?project=acme&name=shared/RUN-20260103-100500-harbor.log")" "404"
ok "logs: harbor's procedures refused to acme" "$(curl -s -o /dev/null -w '%{http_code}' "$U/api/log?project=acme&name=shared/run-20260103-100500-harbor.procedures/a.md")" "404"
ok "logs: harbor's run log served with all projects" "$(curl -s "$U/api/log?name=shared/run-20260103-100500-harbor.log&pretty=0")" "harbor-run"
ok "logs: the shared gate.log filtered to a project" "$(curl -s "$U/api/log?project=acme&name=shared/gate.log" | grep -c 'harbor-only')" "0"
ok "logs: the shared gate.log keeps the project's and the Mac's lines" "$(curl -s "$U/api/log?project=acme&name=shared/gate.log" | grep -cE 'acme-only|registry: error')" "2"
ok "logs: another project's own dir refused" "$(curl -s -o /dev/null -w '%{http_code}' "$U/api/log?project=acme&name=project/harbor/board-sync.log")" "404"
ok "logs: a project's own dir served" "$(curl -s "$U/api/log?project=harbor&name=project/harbor/board-sync.log")" "own"
ok "logs: traversal out of a project's log dir refused" "$(curl -s -o /dev/null -w '%{http_code}' --path-as-is "$U/api/log?name=project/acme/../../outside.txt")" "404"
ok "logs: an absolute path refused" "$(curl -s -o /dev/null -w '%{http_code}' --path-as-is "$U/api/log?name=/etc/passwd")" "404"
ok "logs: foreign Host refused on every route" "$(for r in status config logs live flow; do curl -s -o /dev/null -w '%{http_code}' -H 'Host: evil.example' "$U/api/$r"; done)" "403403403403403"

# the Mac's lock: a run of harbor shows with its issues to all and to harbor, as a mention only to acme
mkdir -p "$G/watcher.lock"
printf '%s\t%s\tx\n' "$$" "$(date +%s)" > "$G/watcher.lock/info"
echo '{"id":"o","project":"harbor","issues":["HBR-9"]}' > "$G/watcher.lock/meta"
ok "lock: shown with all projects" "$(curl -s "$U/api/live" | jq -r '.runs[0].issues[0] + " " + .runs[0].project')" "HBR-9 harbor"
ok "lock: shown to its project" "$(curl -s "$U/api/live?project=harbor" | jq -r '.runs[0].issues[0]')" "HBR-9"
ok "lock: mentioned to the other, without its issues" "$(curl -s "$U/api/live?project=acme" | jq -c '[(.runs | length), .other.project, (.other | has("issues"))]')" '[0,"harbor",false]'
rm "$G/watcher.lock/meta"
ok "lock: a lock being prepared is not any project's, but is mentioned" "$(curl -s "$U/api/live?project=acme" | jq -c '[(.runs | length), .other.project, (.other != null)]')" '[0,null,true]'
rm -rf "$G/watcher.lock"

# the config view
C=$(curl -s "$U/api/config")
ok "config: project count" "$(jq '.factory.project_count' <<< "$C")" "3"
ok "config: factory folder and registry file" "$(jq -r '.factory.factory_dir + " " + .factory.registry_file' <<< "$C")" "$G $G/projects.yaml"
ok "config: shared log folder" "$(jq -r '.factory.shared_log_dir' <<< "$C")" "$T/shared"
ok "config: gate jobs and whether each is loaded" "$(jq -c '[.factory.gate_jobs[] | [.label, .loaded]]' <<< "$C")" '[["com.test.gate",true],["com.test.gate2",false]]'
ok "config: tick interval is the gate job's" "$(jq '.factory.tick_seconds' <<< "$C")" "90"
ok "config: next project in turn" "$(jq -r '.factory.next_project' <<< "$C")" "harbor"
ok "config: dashboard address" "$(jq -r '.factory.dashboard_address' <<< "$C")" "$U/"
ok "config: back-off" "$(jq -r '.factory.backoff.active' <<< "$C")" "true"
ok "config: run lock is free" "$(jq -r '.factory.run_lock.held' <<< "$C")" "false"
CA=$(jq '.projects[] | select(.slug == "acme")' <<< "$C")
ok "config: project name, slug and GitHub repository" "$(jq -r '[.name, .slug, .github] | join(" ")' <<< "$CA")" "Acme acme acme-org/acme"
ok "config: repository folder" "$(jq -r '.repo.path' <<< "$CA")" "$T/repo-acme"
ok "config: tracker workspace and team" "$(jq -r '.tracker.workspace_url + " " + .tracker.workspace_name + " " + .tracker.team_key' <<< "$CA")" "https://acme.example/ws-a Acme Workspace ACM"
ok "config: config file and where it was read from" "$(jq -r '.config.file + " | " + .config.read_from' <<< "$CA")" "$T/acme.yaml | the registry's config: entry"
ok "config: state and log folders" "$(jq -r '[.folders.state.path, .folders.log.path] | join(" ")' <<< "$CA")" "$G/projects/acme $T/own-acme"
ok "config: shows the config the gate last read, when it was" "$(jq -r '(.config.shown | startswith("the config the gate last read")) and (.config.gate_read_at != null)' <<< "$CA")" "true"
ok "config: says the file on disk differs" "$(jq -c '[.config.differs, .config.differing_keys]' <<< "$CA")" '[true,["tracker.workspace_url"]]'
ok "config: launchd jobs" "$(jq -c '[.launchd.jobs[] | [.label, .loaded]]' <<< "$CA")" '[["com.acme.board-sync",true]]'
ok "config: gate jobs that serve the project" "$(jq -c '.launchd.gates' <<< "$CA")" '["com.test.gate","com.test.gate2"]'
ok "config: a size cap and a limit, each on its own row" "$(jq -c '[(.options[] | select(.key == "sizes.caps_minutes") | .value.M), ([.options[] | select(.key == "limits.max_issues_per_run")][0].value)]' <<< "$CA")" '[90,3]'
ok "config: the model for each role, with effort" "$(jq -c '[(.options[] | select(.key == "models.roles.implementer") | .value), (.options[] | select(.key == "models.roles.reviewer") | .value)]' <<< "$CA")" '["m-impl","m-rev (high)"]'
ok "config: a size override has a row in Models" "$(jq -c '[.options[] | select(.key == "models.by_size.L.implementer") | .tab, .value]' <<< "$CA")" '["models","m-big (max)"]'
ok "config: the first tab is Key settings, of eight" "$(jq -c '[.tabs[0].id, .tabs[0].name, (.tabs | length)]' <<< "$CA")" '["key","Key settings",8]'
ok "config: auto-merge is bold on the first tab, and on" "$(jq -c '.options[] | select(.tab == "key" and .key == "automation.merge.enabled") | [.name, .bold, .value, .source]' <<< "$CA")" '["Auto-merge",true,true,"file"]'
ok "config: auto-pickup is bold on the first tab, and not on" "$(jq -c '.options[] | select(.tab == "key" and .key == "automation.pickup.enabled") | [.name, .bold, .value, .source]' <<< "$CA")" '["Auto-pickup",true,false,"default"]'
ok "config: the key settings are the ones the spec names" "$(jq -c '[.options[] | select(.tab == "key") | .key]' <<< "$CA")" '["automation.merge.enabled","automation.pickup.enabled","automation.merge.max_changed_lines","automation.pickup.max_per_day","limits.max_issues_per_run","models.orchestrator","models.implementer","notify.enabled"]'
ok "config: a value in the file says so, a default says so" "$(jq -c '[(.options[] | select(.key == "tracker.workspace_name") | .source), (.options[] | select(.key == "tracker.bot_prefix") | .source)]' <<< "$CA")" '["file","default"]'
ok "config: a default row shows the default's value" "$(jq -c '[.options[] | select(.tab == "key" and .source == "default" and .value == null)] | length' <<< "$CA")" "0"
ok "config: defaults are filled in for a project" "$(jq -c '[([.options[] | select(.key == "automation.merge.max_changed_lines")][0].value), ([.options[] | select(.key == "tracker.app_keychain_service")][0].value), ([.options[] | select(.key == "limits.keep_awake_during_run")][0].value)]' <<< "$CA")" '[400,"acme-linear-app",true]'
LDEF=$( (echo '['; sed -n '/^\[$/,/\] as \$rows/p' "$HERE/factory-config.sh" | sed '1d;$d'; echo ']') | jq -c '[.[] | select(.[3] != null and .[1] != "map") | {(.[0]): .[3]}] | add')
PDEF=$( (echo '{'; sed -n '/^CONFIG_DEFAULTS = {/,/^}/p' "$HERE/factory-dashboard.py" | sed '1d;$d' | sed -e 's/: True,$/: true,/' -e 's/: False,$/: false,/' | sed '$ s/,$//'; echo '}') | jq -cS . 2>/dev/null || true)
ok "config: the page's defaults are the loader's" "$([ "$(jq -cS . <<< "$LDEF")" = "$PDEF" ] && echo same)" "same"
ok "config: every row is in one of the tabs" "$(jq -r '[.tabs[].id] as $t | [.options[] | select(.tab as $x | $t | index($x) | not)] | length' <<< "$CA")" "0"
ok "config: no key is on two rows of one tab" "$(jq -r '[.options | group_by([.tab, .key])[] | select(length > 1)] | length' <<< "$CA")" "0"
# every key the loader knows (scripts/factory-config.sh) has a row; a new loader key fails here until the page lists it
LOADER_KEYS=$(sed -n '/^\[$/,/\] as \$rows/p' "$HERE/factory-config.sh" | grep -o '\["[a-z_.]*","[a-z:|]*"' | tr -d '["' | awk -F, '$2 ~ /^(ne|str|list|int|bool|nat|sizes|enum:.*)$/ {print $1}' | sort -u)
ok "config: the loader's key list was found" "$([ "$(wc -l <<< "$LOADER_KEYS")" -gt 100 ] && echo yes)" "yes"
MISSING=$(comm -23 <(printf '%s\n' "$LOADER_KEYS") <(jq -r '.options[].key' <<< "$CA" | sort -u) | tr '\n' ' ')
ok "config: every key the loader knows has a row" "$MISSING" ""
ok "config: Keychain item names only" "$(jq -r '.tracker.keychain_items.api_key' <<< "$CA")" "acme-linear-item"
ok "config: a file that matches shows no difference" "$(jq -r '.config.differs' <<< "$(jq '.projects[] | select(.slug == "harbor")' <<< "$C")")" "false"
ok "config: harbor's own statuses" "$(jq -r '.projects[] | select(.slug == "harbor") | .options[] | select(.key == "tracker.statuses.done") | .value' <<< "$C")" "Shipped"
ok "config: a broken config shows its problem" "$(jq -r '.projects[] | select(.slug == "broken") | .problems[0] | startswith("yq could not parse")' <<< "$C")" "true"
ok "config: a string under limits is not shown, in /api/config or elsewhere" "$(for e in config status live flow logs; do curl -s "$U/api/$e"; done | grep -c 'LIMITSECRET-777')" "0"
ok "config: and the other projects have none" "$(jq -r '[.projects[] | select(.slug != "broken") | .problems | length] | add' <<< "$C")" "0"
ok "config: warning for a project served by two gate jobs" "$(jq -r '[.warnings[] | select(.kind == "several-gates")] | length' <<< "$C")" "1"
ok "config: the warning names the jobs" "$(jq -r '[.warnings[] | select(.kind == "several-gates")][0].text | contains("com.test.gate2")' <<< "$C")" "true"
ok "config: no warning while the folder exists" "$(jq -r '[.warnings[] | select(.kind == "missing-folder" and .project == "broken" and (.text | contains("repository")))] | length' <<< "$C")" "0"
rmdir "$T/repo-broken" 2>/dev/null; C=$(curl -s "$U/api/config")
ok "config: warning for a missing repository folder" "$(jq -r '[.warnings[] | select(.kind == "missing-folder" and .project == "broken" and (.text | contains("repository")))] | length' <<< "$C")" "1"

# a change to the registry and to a config shows without a restart
cat >> "$G/projects.yaml" <<Y
  - {slug: twin, repo: $T/repo-harbor, config: $T/twin.yaml, state_dir: $T/harbor-state}
Y
C=$(curl -s "$U/api/config")
ok "reload: a project added to the registry shows" "$(jq '.factory.project_count' <<< "$C")" "4"
ok "reload: two projects on one state folder are warned about" "$(jq -r '[.warnings[] | select(.kind == "shared-state-dir")][0].text | contains("Harbor and Twin")' <<< "$C")" "true"
sed -i.bak 's/ws-b/ws-NEW/' "$T/harbor.yaml"
ok "reload: a changed config shows" "$(curl -s "$U/api/status?project=harbor" | jq -r '.projects[] | select(.slug == "harbor") | .workspace_url')" "https://harbor.example/ws-NEW"
printf 'projects: [\n' > "$G/projects.yaml"
S=$(curl -s "$U/api/status")
ok "reload: a broken registry is shown, not a crash" "$(jq -r '.registry_problems[0] | contains("registry")' <<< "$S")" "true"

# no secret anywhere, and no Keychain read
LEAK=0
for r in "status" "status?project=acme" "config" "logs" "live" "flow?project=acme" "status?project=harbor"; do
  curl -s "$U/api/$r" | grep -q 'SECRET-TOKEN-123' && LEAK=1
done
ok "no secret in any response" "$LEAK" "0"
ok "the page names no project" "$(curl -s "$U/" | grep -c 'acme\|harbor')" "0"
kill $PID; wait $PID 2>/dev/null

# One directory spelled two ways is one lock.
mkdir -p "$T/one/watcher.lock"; printf '%s\t%s\tx\n' "$$" "$(date +%s)" > "$T/one/watcher.lock/info"; echo '{"id":"x"}' > "$T/one/watcher.lock/meta"
"$HERE/factory-dashboard.sh" --config "$T/none.yaml" --state-dir "$T/one" --log-dir "$T/logs" --global-dir "$T/one/" --port "$PORT" >"$T/out" 2>&1 &
PID=$!
for _ in $(seq 1 40); do curl -sf --max-time 2 "$U/api/logs" >/dev/null 2>&1 && break; sleep 0.25; done
ok "trailing slash reads the lock once" "$(curl -s "$U/api/live" | jq '.runs | length')" "1"

kill $PID; wait $PID 2>/dev/null

# Flow metrics (BUL-18) from a fixed history: now is 2026-03-31T12:00:00Z, the zone is UTC, and nothing calls the tracker.
mkdir -p "$T/flow" "$T/flowlogs"
issue() { # key state created completedAt labels
  jq -nc --arg k "$1" --arg s "$2" --arg c "$3" --arg d "$4" --argjson l "$5" \
    '{identifier:$k,title:("Issue "+$k),url:("https://t.example/"+$k),createdAt:$c,completedAt:(if $d=="" then null else $d end),state:{name:$s},labels:{nodes:($l|map({name:.}))},attachments:{nodes:[]},comments:{nodes:[]}}'
}
{
  issue ACM-1 Done 2026-03-10T00:00:00Z 2026-03-11T10:00:00Z '["S"]'
  issue ACM-2 Done 2026-03-10T00:00:00Z 2026-03-11T20:00:00Z '["S"]'
  issue ACM-3 Done 2026-03-10T00:00:00Z 2026-03-12T06:00:00Z '[]'
  issue ACM-4 Done 2026-03-10T00:00:00Z 2026-03-12T16:00:00Z '[]'
  issue ACM-5 Done 2026-03-10T00:00:00Z 2026-03-13T02:00:00Z '[]'
  issue ACM-6 "In Progress" 2026-03-20T00:00:00Z "" '[]'
  issue ACM-7 "Ready to implement" 2026-03-25T00:00:00Z "" '[]'
  issue ACM-8 Done 2026-01-01T00:00:00Z 2026-01-05T00:00:00Z '[]'
  issue ACM-9 "In Progress" 2026-03-01T00:00:00Z "" '[]'
} | jq -s . > "$T/flow/board-all.json"
cat > "$T/flow/board-history.json" <<'J2'
{
"ACM-1":{"created_at":"2026-03-10T00:00:00Z","updated_at":"x","changes":[{"from":"Ready to implement","to":"In Progress","at":"2026-03-11T00:00:00Z"},{"from":"In Progress","to":"Done","at":"2026-03-11T10:00:00Z"}]},
"ACM-2":{"created_at":"2026-03-10T00:00:00Z","updated_at":"x","changes":[{"from":"Ready to implement","to":"In Progress","at":"2026-03-11T00:00:00Z"},{"from":"In Progress","to":"Done","at":"2026-03-11T20:00:00Z"}]},
"ACM-3":{"created_at":"2026-03-10T00:00:00Z","updated_at":"x","changes":[{"from":"Ready to implement","to":"In Progress","at":"2026-03-11T00:00:00Z"},{"from":"In Progress","to":"Done","at":"2026-03-12T06:00:00Z"}]},
"ACM-4":{"created_at":"2026-03-10T00:00:00Z","updated_at":"x","changes":[{"from":"Ready to implement","to":"In Progress","at":"2026-03-11T00:00:00Z"},{"from":"In Progress","to":"Done","at":"2026-03-12T16:00:00Z"}]},
"ACM-5":{"created_at":"2026-03-10T00:00:00Z","updated_at":"x","changes":[{"from":"Ready to implement","to":"In Progress","at":"2026-03-11T00:00:00Z"},{"from":"In Progress","to":"Done","at":"2026-03-13T02:00:00Z"}]},
"ACM-6":{"created_at":"2026-03-20T00:00:00Z","updated_at":"x","changes":[{"from":"Ready to implement","to":"In Progress","at":"2026-03-21T00:00:00Z"},{"from":"In Progress","to":"Ready to implement","at":"2026-03-22T00:00:00Z"},{"from":"Ready to implement","to":"In Progress","at":"2026-03-23T00:00:00Z"}]},
"ACM-7":{"created_at":"2026-03-25T00:00:00Z","updated_at":"x","changes":[{"from":"Ready to implement","to":"Needs action","at":"2026-03-26T00:00:00Z"},{"from":"Needs action","to":"Ready to implement","at":"2026-03-27T00:00:00Z"}]},
"ACM-8":{"created_at":"2026-01-01T00:00:00Z","updated_at":"x","changes":[{"from":"Ready to implement","to":"In Progress","at":"2026-01-02T00:00:00Z"},{"from":"In Progress","to":"Done","at":"2026-01-05T00:00:00Z"}]}
}
J2
cat > "$T/flow/runs.jsonl" <<'J3'
{"run_id":"f1","issues":["ACM-1"],"started_at":"2026-03-11T01:00:00Z","wall_seconds":3600,"cost_usd":2.0,"exit":0}
{"run_id":"f2","issues":["ACM-2"],"started_at":"2026-03-11T02:00:00Z","wall_seconds":7200,"cost_usd":3.0,"exit":0}
{"run_id":"f3","issues":["ACM-6"],"started_at":"2026-03-21T01:00:00Z","wall_seconds":600,"cost_usd":0.5,"exit":0}
{"run_id":"f4","issues":["ACM-6"],"started_at":"2026-03-22T01:00:00Z","wall_seconds":600,"cost_usd":0.5,"exit":0}
J3
TZ=UTC FACTORY_DASHBOARD_NOW=1774958400 "$HERE/factory-dashboard.sh" --config "$T/none.yaml" --state-dir "$T/flow" --log-dir "$T/flowlogs" --global-dir "$T/flow" --port "$PORT" >"$T/out" 2>&1 &
PID=$!
for _ in $(seq 1 40); do curl -sf --max-time 2 "$U/api/logs" >/dev/null 2>&1 && break; sleep 0.25; done
ok "flow: fixed now is 2026-03-31T12:00:00Z" "$(TZ=UTC date -r 1774958400 '+%Y-%m-%dT%H:%M:%S' 2>/dev/null || TZ=UTC date -d @1774958400 '+%Y-%m-%dT%H:%M:%S')" "2026-03-31T12:00:00"
F=$(curl -s "$U/api/flow")
ok "flow: default range is 30 days to today" "$(jq -r '.range.from + " " + .range.to' <<< "$F")" "2026-03-02 2026-03-31"
ok "flow: issues without history are counted, not guessed" "$(jq '.issues_without_history' <<< "$F")" "1"
ok "flow: done in range leaves out the old one" "$(jq '.done_in_range' <<< "$F")" "5"
ok "flow: cycle time median" "$(jq '.cycle.p50' <<< "$F")" "30.0"
ok "flow: cycle time 85th percentile" "$(jq '.cycle.p85' <<< "$F")" "44.0"
ok "flow: lead time median" "$(jq '.lead.p50' <<< "$F")" "54.0"
ok "flow: cycle points link to the issue" "$(jq -r '.cycle.points[0].url' <<< "$F")" "https://t.example/ACM-1"
ok "flow: cfd counts new issues in their first state" "$(jq '[.cfd.days[] | select(.day == "2026-03-10")][0].counts["Ready to implement"]' <<< "$F")" "5"
ok "flow: cfd counts Done at the end of the range" "$(jq '.cfd.days[-1].counts.Done' <<< "$F")" "6"
ok "flow: time in In Progress, median" "$(jq '.state_time.by_state["In Progress"].p50' <<< "$F")" "30.0"
ok "flow: time in Ready to implement, median" "$(jq '.state_time.by_state["Ready to implement"].p50' <<< "$F")" "24.0"
ok "flow: flow efficiency is run time over cycle time" "$(jq -c '[.efficiency.points[] | .percent]' <<< "$F")" "[10.0,10.0]"
ok "flow: efficiency skips issues with no run, and says so" "$(jq '.efficiency.skipped' <<< "$F")" "3"
ok "flow: efficiency with 2 issues is too little data" "$(jq '.efficiency.too_little' <<< "$F")" "true"
ok "flow: wip counts open In Progress issues per day" "$(jq '[.wip[] | select(.day == "2026-03-21")][0].count' <<< "$F")" "1"
ok "flow: open issue age from its first In Progress" "$(jq '[.aging.issues[] | select(.key == "ACM-6")][0].age_hours' <<< "$F")" "252.0"
ok "flow: open issue without history is left out" "$(jq -r '.aging.issues[0].key' <<< "$F")" "ACM-6"
ok "flow: throughput per week (Monday start)" "$(jq '[.throughput[] | select(.week == "2026-03-09")][0].done' <<< "$F")" "5"
ok "flow: owner wait in Needs action" "$(jq '.waiting.by_state["Needs action"].total_hours' <<< "$F")" "24.0"
ok "flow: issue sent back to Ready to implement" "$(jq -r '.rework.sent_back[0].key' <<< "$F")" "ACM-6"
ok "flow: issue parked in Needs action" "$(jq -r '.rework.parked[0].key' <<< "$F")" "ACM-7"
ok "flow: issue run twice" "$(jq -c '[.rework.rerun[] | [.key, .runs]]' <<< "$F")" '[["ACM-6",2]]'
ok "flow: cost by size, S" "$(jq -c '.cost_by_size[0] | [.size, .issues, .cost_mean]' <<< "$F")" '["S",2,2.5]'
ok "flow: cost by size, no size has no runs" "$(jq -c '.cost_by_size[1] | [.size, .issues, .no_runs, .cost_mean]' <<< "$F")" '["no size",3,3,null]'
F2=$(curl -s "$U/api/flow?from=2026-03-12&to=2026-03-31")
ok "flow: the date range limits the issues" "$(jq '.done_in_range' <<< "$F2")" "3"
ok "flow: fewer than five issues say too little data" "$(jq -c '[.cycle.too_little, .cycle.p50]' <<< "$F2")" "[true,null]"
ok "flow: a bad date is an error, not a crash" "$(curl -s "$U/api/flow?from=nope" | jq -r 'has("error")')" "true"
ok "flow: history is read from the cache only" "$(ls "$T/flow" | tr '\n' ' ')" "board-all.json board-history.json runs.jsonl "
kill $PID; wait $PID 2>/dev/null

# A Done issue that skipped In Progress and In Review still has a cycle time, from its first change.
mkdir -p "$T/flow2"; PORT=$((PORT + 1)); U="http://127.0.0.1:$PORT"
{ issue ACM-20 Done 2026-03-14T00:00:00Z 2026-03-14T10:00:00Z '[]'; } | jq -s . > "$T/flow2/board-all.json"
echo '{"ACM-20":{"created_at":"2026-03-14T00:00:00Z","updated_at":"x","changes":[{"from":"Ready to implement","to":"Done","at":"2026-03-14T10:00:00Z"}]}}' > "$T/flow2/board-history.json"
: > "$T/flow2/runs.jsonl"
TZ=UTC FACTORY_DASHBOARD_NOW=1774958400 "$HERE/factory-dashboard.sh" --config "$T/none.yaml" --state-dir "$T/flow2" --log-dir "$T/flowlogs" --global-dir "$T/flow2" --port "$PORT" >"$T/out2" 2>&1 &
PID=$!
for _ in $(seq 1 40); do curl -sf --max-time 2 "$U/api/logs" >/dev/null 2>&1 && break; sleep 0.25; done
F3=$(curl -s "$U/api/flow")
ok "flow: Ready to implement straight to Done has a cycle time" "$(jq -c '[(.cycle.points | length), .cycle.missing]' <<< "$F3")" "[1,0]"
kill $PID; wait $PID 2>/dev/null

# A missing uv fails with a message that says what to install.
mkdir -p "$T/nobin"
MSG=$(env -i PATH="$T/nobin" /bin/bash "$HERE/factory-dashboard.sh" --port 1 2>&1); RC=$?
ok "missing uv: exit status" "$RC" "127"
ok "missing uv: says to install uv" "$(grep -c 'uv is not installed' <<< "$MSG")" "1"

# The WebSocket (BUL-19): refusals, pushed changes, a followed log, tabs closing. Client: scripts/dashboard/ws-test.py.
mkdir -p "$T/ws/state" "$T/ws/logs"; PORT=$((PORT + 1))
cp "$T/state/runs.jsonl" "$T/state/board-all.json" "$T/ws/state/"
"$HERE/factory-dashboard.sh" --config "$T/none.yaml" --state-dir "$T/ws/state" --log-dir "$T/ws/logs" --global-dir "$T/ws/state" --port "$PORT" >"$T/out3" 2>&1 &
PID=$!
for _ in $(seq 1 40); do curl -sf --max-time 2 "http://127.0.0.1:$PORT/api/logs" >/dev/null 2>&1 && break; sleep 0.25; done
WS=$("$HERE/dashboard/ws-test.py" "$PORT" "$PID" "$T/ws/state" "$T/ws/logs" 2>&1); WSRC=$?
echo "$WS" | grep -v '^ws-test:'
ok "websocket checks pass" "$WSRC" "0"
PASS=$((PASS + $(grep -oE 'ws-test: [0-9]+ passed' <<< "$WS" | grep -oE '[0-9]+' || echo 0)))
ok "plain GET to /ws is refused, not served as the page" "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/ws")" "404"
kill $PID; wait $PID 2>/dev/null
# Stopped and started again on the same port: a new connection works (the page reconnects by itself).
"$HERE/factory-dashboard.sh" --config "$T/none.yaml" --state-dir "$T/ws/state" --log-dir "$T/ws/logs" --global-dir "$T/ws/state" --port "$PORT" >"$T/out3" 2>&1 &
PID=$!
for _ in $(seq 1 40); do curl -sf --max-time 2 "http://127.0.0.1:$PORT/api/logs" >/dev/null 2>&1 && break; sleep 0.25; done
ok "restarted server serves again" "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/api/status")" "200"
kill $PID; wait $PID 2>/dev/null

# The doctor button (BUL-20): a stub doctor script, a short time limit. Client: scripts/dashboard/doctor-test.py.
mkdir -p "$T/doc/state" "$T/doc/logs"; PORT=$((PORT + 1))
cat > "$T/doc/stub-doctor.sh" <<'STUB'
#!/bin/bash
D=$(dirname "$0")
echo "args: $*" > "$D/args"
case "$(cat "$D/mode")" in
  slow) echo "ok   1 first: fine"; while [ ! -e "$D/GO" ]; do sleep 0.1; done; echo "FAIL 2 second: broken"; exit 1 ;;
  secret) PFX=lin_; echo "ok   3 tracker: key ${PFX}api_abcdefghijklmnopqrstuvwxyz0123456789ABCD"; exit 0 ;;   # built at run time: no key-shaped value in the file
  longfix) echo "FAIL 11 scripts: old"; printf "     fix (run): "; for i in $(seq 1 300); do printf "step%d; " $i; done; echo ENDMARK; exit 1 ;;
  hang) sleep 300 & echo $! > "$D/child"; echo "ok   1 started"; wait ;;
esac
STUB
chmod +x "$T/doc/stub-doctor.sh"; echo slow > "$T/doc/mode"
FACTORY_DASHBOARD_DOCTOR="$T/doc/stub-doctor.sh" FACTORY_DASHBOARD_DOCTOR_SECONDS=4 \
  "$HERE/factory-dashboard.sh" --config "$T/none.yaml" --state-dir "$T/doc/state" --log-dir "$T/doc/logs" --global-dir "$T/doc/state" --port "$PORT" >"$T/out4" 2>&1 &
PID=$!
for _ in $(seq 1 40); do curl -sf --max-time 2 "http://127.0.0.1:$PORT/api/logs" >/dev/null 2>&1 && break; sleep 0.25; done
DOC=$("$HERE/dashboard/doctor-test.py" "$PORT" "$T/doc/mode" "$T/doc/child" 2>&1); DOCRC=$?
echo "$DOC" | grep -v '^ws-test:'
ok "doctor checks pass" "$DOCRC" "0"
PASS=$((PASS + $(grep -oE 'ws-test: [0-9]+ passed' <<< "$DOC" | grep -oE '[0-9]+' || echo 0)))
ok "the doctor is run with the page's config and nothing else" "$(grep -c -- '^args: --config ' "$T/doc/args")" "1"
ok "the doctor gets no other argument" "$(wc -w < "$T/doc/args" | tr -d ' ')" "3"
kill $PID; wait $PID 2>/dev/null; sleep 1
CHILD=$(cat "$T/doc/child"); kill -0 "$CHILD" 2>/dev/null; ok "stopping the server stops the run's child process" "$?" "1"

# Run doctor from a factory dir with no doctor script (BUL-44): the dashboard finds the engine clone from FACTORY_ENGINE, then
# the factory-engine file, then the factory-repo file, and says where it looked when the script is missing.
# FACTORY_DASHBOARD_DOCTOR is not set here, so this is the real lookup.
mkdir -p "$T/eng/fdir/state" "$T/eng/logs"
for e in a b c; do
  mkdir -p "$T/eng/$e/scripts"
  printf '#!/bin/bash\necho "ok   1 clone-%s: cwd $(pwd -P) args $*"\n' "$e" > "$T/eng/$e/scripts/factory-doctor.sh"
done
mkdir -p "$T/eng/empty"
start_eng() {  # $1 = FACTORY_ENGINE value or empty
  PORT=$((PORT + 1))
  FACTORY_ENGINE="$1" "$HERE/factory-dashboard.sh" --config "$T/none.yaml" --state-dir "$T/eng/fdir/state" --log-dir "$T/eng/logs" --global-dir "$T/eng/fdir" --port "$PORT" >"$T/out5" 2>&1 &
  PID=$!
  for _ in $(seq 1 40); do curl -sf --max-time 2 "http://127.0.0.1:$PORT/api/logs" >/dev/null 2>&1 && break; sleep 0.25; done
}
run_eng() { "$HERE/dashboard/doctor-engine-test.py" "$PORT" 2>/dev/null; }
start_eng ""
echo "$T/eng/b" > "$T/eng/fdir/factory-repo"
OUT=$(run_eng)
ok "doctor: factory-repo names the clone" "$(jq -r '.lines[0]' <<< "$OUT" | grep -c 'clone-b: ')" "1"
ok "doctor: it runs from the clone" "$(jq -r '.lines[0]' <<< "$OUT" | grep -c "cwd .*/eng/b args --config ")" "1"
ok "doctor: its exit status is kept" "$(jq -r '.result.exit' <<< "$OUT")" "0"
echo "$T/eng/a" > "$T/eng/fdir/factory-engine"
OUT=$(run_eng)
ok "doctor: factory-engine beats factory-repo" "$(jq -r '.lines[0]' <<< "$OUT" | grep -c 'clone-a: ')" "1"
echo "$T/eng/empty" > "$T/eng/fdir/factory-engine"
OUT=$(run_eng)
ok "doctor: a clone without the script is a result, not a raw error" "$(jq -r '.result.error' <<< "$OUT" | grep -c "$T/eng/empty/scripts/factory-doctor.sh does not exist")" "1"
ok "doctor: the message says how to fix it" "$(jq -r '.lines[0]' <<< "$OUT" | grep -c 'factory-engine')" "1"
ok "doctor: a missing script has no exit status" "$(jq -r '.result.exit' <<< "$OUT")" "null"
kill $PID; wait $PID 2>/dev/null
start_eng "$T/eng/c"
OUT=$(run_eng)
ok "doctor: FACTORY_ENGINE beats both files" "$(jq -r '.lines[0]' <<< "$OUT" | grep -c 'clone-c: ')" "1"
kill $PID; wait $PID 2>/dev/null

# The stop script: it stops a dashboard on its port, leaves another program on the port alone, and unloads the launchd job
# (a killed process would be started again) through a stand-in launchctl.
STOP="$HERE/factory-dashboard-stop.sh"
PORT=$((PORT + 1))
"$HERE/factory-dashboard.sh" --config "$T/none.yaml" --state-dir "$T/ws/state" --log-dir "$T/ws/logs" --global-dir "$T/ws/state" --port "$PORT" >"$T/out4" 2>&1 &
PID=$!
for _ in $(seq 1 40); do curl -sf --max-time 2 "http://127.0.0.1:$PORT/api/logs" >/dev/null 2>&1 && break; sleep 0.25; done
printf '#!/bin/bash\necho "$*" >> "%s"\n[ "$1" = list ] && exit 1\nexit 0\n' "$T/lc.log" > "$T/launchctl-off"; chmod +x "$T/launchctl-off"
OUT=$(FACTORY_DASHBOARD_LAUNCHCTL="$T/launchctl-off" "$STOP" --port "$PORT" 2>&1); RC=$?
ok "stop: exit status" "$RC" "0"
ok "stop: says it stopped the dashboard" "$(grep -c 'Stopped the dashboard (process' <<< "$OUT")" "1"
wait $PID 2>/dev/null
ok "stop: the port no longer answers" "$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:$PORT/api/status")" "000"
OUT=$(FACTORY_DASHBOARD_LAUNCHCTL="$T/launchctl-off" "$STOP" --port "$PORT" 2>&1); RC=$?
ok "stop: nothing running is not an error" "$RC" "0"
ok "stop: nothing running says so" "$(grep -c 'is not running' <<< "$OUT")" "1"
# another program on the port is not stopped
uv run --offline python -c "
import socket,time,sys
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(('127.0.0.1',$PORT)); s.listen(1); print('up',flush=True); time.sleep(30)" >"$T/other.out" 2>&1 &
OTHER=$!
for _ in $(seq 1 40); do grep -q up "$T/other.out" && break; sleep 0.25; done
OUT=$(FACTORY_DASHBOARD_LAUNCHCTL="$T/launchctl-off" "$STOP" --port "$PORT" 2>&1); RC=$?
ok "stop: another program on the port: exit status" "$RC" "1"
ok "stop: another program on the port is left running" "$(kill -0 $OTHER 2>/dev/null && echo alive || echo dead)" "alive"
ok "stop: names the program it left alone" "$(grep -c 'not the dashboard' <<< "$OUT")" "1"
kill $OTHER 2>/dev/null; wait $OTHER 2>/dev/null
# a loaded launchd job is unloaded, not killed
printf '#!/bin/bash\necho "$*" >> "%s"\nexit 0\n' "$T/lc.log" > "$T/launchctl-on"; chmod +x "$T/launchctl-on"
: > "$T/lc.log"
OUT=$(FACTORY_DASHBOARD_LAUNCHCTL="$T/launchctl-on" "$STOP" --port "$PORT" 2>&1); RC=$?
ok "stop: loaded job: exit status" "$RC" "0"
ok "stop: loaded job is unloaded" "$(grep -c "^bootout gui/$(id -u)/com.bulletfarm.dashboard\$" "$T/lc.log")" "1"
ok "stop: says the job comes back at login" "$(grep -c 'starts again at your next login' <<< "$OUT")" "1"
ok "stop: a bad port is refused" "$("$STOP" --port abc >/dev/null 2>&1; echo $?)" "2"

# Editing the config from the page (BUL-52). A registry of two projects: loc has a local factory.yaml, trk's is tracked in git
# (on origin/main). The macOS prompt is a stand-in (FACTORY_DASHBOARD_AUTH) that logs each prompt and says yes or no from a file.
# Clients: scripts/dashboard/config-edit-test.py (the server) and scripts/dashboard/configedit-test.py (paths and symlinks).
CE="$T/ce"; mkdir -p "$CE/repo/docs/notes" "$CE/repo/.github" "$CE/outside" "$CE/state-loc" "$CE/state-trk" "$CE/trk" "$CE/shared" "$CE/engine" "$CE/agents"
echo "SECRET-CONTENT" > "$CE/outside/secret.txt"; ln -s "$CE/outside" "$CE/repo/escape"
echo "# rules" > "$CE/repo/CLAUDE.md"; echo "SECRET-CONTENT" > "$CE/repo/docs/x.md"; echo "t" > "$CE/repo/.github/pull_request_template.md"
cp "$HERE/../factory-models.yaml" "$CE/engine/factory-models.yaml"
cat > "$CE/factory.yaml" <<Y
# Local config for the edit test.
project:
  name: Loc          # the name
  slug: loc
  github: o/loc
  repo_path: $CE/repo
  branch_prefix: me/
tracker:
  team_key: LOC
people:
  owner: {name: Pat Q}
limits:
  tick_seconds: 120   # how often the gate checks
# Automation stays off until I say so.
automation:
  merge: {enabled: false}
Y
sed -e 's/name: Loc.*/name: Trk/' -e 's/slug: loc/slug: trk/' -e "s#repo_path: .*#repo_path: $CE/trk#" -e 's/team_key: LOC/team_key: TRK/' "$CE/factory.yaml" > "$CE/trk/factory.yaml"
# origin is a bare repository next to it, so a fetch and a push are real; gh is a stand-in that logs its arguments (gh.log), lists the
# open pull requests from gh-list, prints a URL for `pr create`, and fails when the file gh-fail exists.
env -u GIT_DIR git init -q --bare -b main "$CE/origin.git"
( cd "$CE/trk" && env -u GIT_DIR git init -q -b main && git add factory.yaml && git -c user.name=t -c user.email=t@t.example commit -q -m x \
  && git remote add origin "$CE/origin.git" && git push -q origin main && git fetch -q origin )
mkdir -p "$CE/bin"
cat > "$CE/bin/gh" <<'G'
#!/bin/bash
echo "$*" >> "$GH_STUB_DIR/gh.log"
[ -e "$GH_STUB_DIR/gh-fail" ] && { echo "gh: stand-in failure (HTTP 500)" >&2; exit 1; }
case "$1 $2" in
  "pr list") cat "$GH_STUB_DIR/gh-list" 2>/dev/null || echo '[]' ;;
  "pr create") echo "https://github.com/o/trk/pull/7" ;;
  *) echo "gh: unexpected $*" >&2; exit 2 ;;
esac
G
chmod +x "$CE/bin/gh"
cat > "$CE/projects.yaml" <<Y
global:
  log_dir: $CE/shared
projects:
  - {slug: loc, repo: $CE/repo, config: $CE/factory.yaml, state_dir: $CE/state-loc}
  - {slug: trk, repo: $CE/trk, state_dir: $CE/state-trk}
Y
printf '#!/bin/bash\necho "$1" >> "%s/auth.log"\n[ "$(cat "%s/mode")" = ok ]\n' "$CE" "$CE" > "$CE/auth.sh"; chmod +x "$CE/auth.sh"; echo ok > "$CE/mode"
PORT=$((PORT + 1))
PATH="$CE/bin:$PATH" GH_STUB_DIR="$CE" FACTORY_ENGINE="$CE/engine" FACTORY_DASHBOARD_AUTH="$CE/auth.sh" FACTORY_DASHBOARD_LAUNCH_AGENTS="$CE/agents" FACTORY_DASHBOARD_LAUNCHCTL=/usr/bin/false \
  "$HERE/factory-dashboard.sh" --factory-dir "$CE" --port "$PORT" >"$T/out-ce" 2>&1 &
PID=$!
for _ in $(seq 1 40); do curl -sf --max-time 2 "http://127.0.0.1:$PORT/api/logs" >/dev/null 2>&1 && break; sleep 0.25; done
CEOUT=$("$HERE/dashboard/config-edit-test.py" "$PORT" "$CE" 2>&1); CERC=$?
echo "$CEOUT" | grep -v '^ws-test:'
ok "config edit checks pass" "$CERC" "0"
[ "$CERC" = 0 ] || tail -n 30 "$T/out-ce"
PASS=$((PASS + $(grep -oE 'ws-test: [0-9]+ passed' <<< "$CEOUT" | grep -oE '[0-9]+' || echo 0)))
ok "a refused or failed save left no temp file behind" "$(ls -a "$CE" | grep -c 'factory.yaml\..*\.new')" "0"
ok "the registry is untouched" "$(grep -c 'slug: trk' "$CE/projects.yaml")" "1"
kill $PID; wait $PID 2>/dev/null
CEU=$("$HERE/dashboard/configedit-test.py" 2>&1); CEURC=$?
echo "$CEU" | grep -v '^ws-test:'
ok "config edit unit checks pass" "$CEURC" "0"
PASS=$((PASS + $(grep -oE 'ws-test: [0-9]+ passed' <<< "$CEU" | grep -oE '[0-9]+' || echo 0)))

# The Latest activity feed of a live run (BUL-59): groups, calls, ids, limits, logs without timestamps.
FDU=$("$HERE/dashboard/feed-test.py" 2>&1); FDURC=$?
echo "$FDU" | grep -v '^ws-test:'
ok "activity feed checks pass" "$FDURC" "0"
PASS=$((PASS + $(grep -oE 'ws-test: [0-9]+ passed' <<< "$FDU" | grep -oE '[0-9]+' || echo 0)))

# Started from a checkout with no build: the page says how to build it, and so does the start-up message.
mkdir -p "$T/nobuild"; NPORT=$((20000 + RANDOM % 20000))
FACTORY_DASHBOARD_DIST="$T/nobuild/dist" "$HERE/factory-dashboard.sh" --config "$T/none.yaml" --state-dir "$T/state" --log-dir "$T/logs" --global-dir "$T/state" --port "$NPORT" >"$T/nb.out" 2>&1 &
NB=$!
for _ in $(seq 1 40); do curl -sf --max-time 2 "http://127.0.0.1:$NPORT/api/logs" >/dev/null 2>&1 && break; sleep 0.25; done
ok "no build: the page is 503" "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$NPORT/")" "503"
ok "no build: the page says how to build" "$(curl -s "http://127.0.0.1:$NPORT/" | grep -c 'npm ci --ignore-scripts && npm run build')" "1"
ok "no build: the API still works" "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$NPORT/api/status")" "200"
ok "no build: the start-up message says how to build" "$(grep -c 'npm ci --ignore-scripts && npm run build' "$T/nb.out")" "1"
kill $NB 2>/dev/null; wait $NB 2>/dev/null

echo "factory-dashboard: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
