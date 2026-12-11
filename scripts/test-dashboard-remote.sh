#!/bin/bash
# Hermetic test for the dashboard's Tailscale access (BUL-61): a throwaway registry with the Mac-wide setting on, a free
# port, a stub doctor, a stub confirmation prompt. Requests are hand-written the way `tailscale serve` forwards them (a Host
# of the tailnet name and a Tailscale-User-Login header). The server also runs once with the setting off.
# Client: scripts/dashboard/remote-test.py.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
for v in $(env | grep -oE '^(FACTORY|BULLET)[A-Z_]*' ); do unset "$v"; done
T=$(mktemp -d); trap 'kill $PID $PID2 2>/dev/null; rm -rf "$T"' EXIT
PID=""; PID2=""
mkdir -p "$T/dist" "$T/state" "$T/logs" "$T/repo" "$T/agents"
cp -R "$HERE/fixtures/dashboard-dist/." "$T/dist/"; export FACTORY_DASHBOARD_DIST="$T/dist"
cat > "$T/factory.yaml" <<Y
project:
  name: Loc
  slug: loc
  repo_path: $T/repo
tracker:
  team_key: LOC
Y
cat > "$T/projects.yaml" <<Y
global:
  log_dir: $T/logs
  dashboard:
    tailscale_host: Mac-Studio.tail1234.ts.net
    tailscale_login: Owner@example.com
projects:
  - {slug: loc, repo: $T/repo, config: $T/factory.yaml, state_dir: $T/state}
Y
printf '#!/bin/bash\necho "stub doctor"\necho "ok   1 tools: fine"\n' > "$T/doctor.sh"
printf '#!/bin/bash\necho "$1" >> "%s/auth.log"\nexit 0\n' "$T" > "$T/auth.sh"; chmod +x "$T/auth.sh"
PASS=0; FAIL=0

start() {  # start FACTORY_DIR PORT OUTFILE: runs in the background, sets nothing; the caller reads $!
  FACTORY_DASHBOARD_DOCTOR="$T/doctor.sh" FACTORY_DASHBOARD_AUTH="$T/auth.sh" FACTORY_DASHBOARD_LAUNCH_AGENTS="$T/agents" \
    FACTORY_DASHBOARD_LAUNCHCTL=/usr/bin/false "$HERE/factory-dashboard.sh" --factory-dir "$1" --port "$2" >"$3" 2>&1 &
}
wait_up() { for _ in $(seq 1 40); do curl -sf --max-time 2 "http://127.0.0.1:$1/api/logs" >/dev/null 2>&1 && break; sleep 0.25; done; }

PORT=$((20000 + RANDOM % 20000))
start "$T" "$PORT" "$T/out"; PID=$!
wait_up "$PORT"
OUT=$("$HERE/dashboard/remote-test.py" on "$PORT" "$T" 2>&1); RC=$?
echo "$OUT" | grep -v '^remote-test:'
PASS=$((PASS + $(grep -oE 'remote-test: [0-9]+ passed' <<< "$OUT" | grep -oE '[0-9]+' || echo 0)))
if [ $RC -ne 0 ]; then FAIL=$((FAIL + 1)); echo "FAIL: remote-test (on) exited $RC"; echo "--- server output"; cat "$T/out"; fi
kill $PID 2>/dev/null; wait $PID 2>/dev/null

# Off: the same registry without the setting. A request with the tailnet name is refused like any foreign Host.
mkdir -p "$T/off"; sed -e '/dashboard:/,/tailscale_login/d' "$T/projects.yaml" > "$T/off/projects.yaml"
PORT=$((PORT + 1))
start "$T/off" "$PORT" "$T/out2"; PID2=$!
wait_up "$PORT"
OUT=$("$HERE/dashboard/remote-test.py" off "$PORT" "$T" 2>&1); RC=$?
echo "$OUT" | grep -v '^remote-test:'
PASS=$((PASS + $(grep -oE 'remote-test: [0-9]+ passed' <<< "$OUT" | grep -oE '[0-9]+' || echo 0)))
if [ $RC -ne 0 ]; then FAIL=$((FAIL + 1)); echo "FAIL: remote-test (off) exited $RC"; echo "--- server output"; cat "$T/out2"; fi

echo "test-dashboard-remote: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
