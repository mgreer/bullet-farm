#!/bin/bash
# Test for the dashboard's setup page (BUL-75), through its API: a throwaway home with no project and no gate, stubs for the
# Keychain, launchd, Linear, GitHub, Claude and Node, a stand-in for the macOS prompt, and a fixture repo. A dashboard started
# with no project takes the repo from nothing to a passing doctor (factory init, then the doctor, both the real scripts), and the
# same requests without the token, from a foreign origin, over Tailscale or with a cancelled prompt write nothing. The client is
# scripts/dashboard/setup-test.py. It also checks `factory setup` (installs the dashboard with no project, opens the page).
#
#   scripts/test-dashboard-setup.sh
set -uo pipefail
for _v in $(compgen -e | grep -E '^(FACTORY|BULLET)_' || true); do unset "$_v"; done
SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
REAL_UV="$(command -v uv)"
ROOT="$(cd "$SCRIPTS/.." && pwd)"
T=$(mktemp -d "${TMPDIR:-/tmp}/dashboard-setup-test.XXXXXX")
PID=""; trap 'kill $PID 2>/dev/null; rm -rf "$T"' EXIT
T="$(cd "$T" && pwd -P)"
FAILS=0
check() { if [ "$2" -eq 0 ]; then echo "ok   $1"; else echo "FAIL $1"; FAILS=$((FAILS + 1)); fi; }
has() { grep -qE -- "$2" <<< "$1"; }

. "$SCRIPTS/lib-test-safety.sh"; test_safety_init "$T"   # throwaway HOME, recording osascript on PATH
mkdir -p "$HOME/.local/bin" "$T/bin" "$T/stub/loaded"
export STUB="$T/stub"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
# ---- stubs ----
cat > "$T/bin/security" <<'EOF'
#!/bin/bash
# security find-generic-password -s <service> [-w]; STUB_NOKEY lists services that are absent
svc=""; while [ $# -gt 0 ]; do [ "$1" = -s ] && svc=$2; shift; done
case " ${STUB_NOKEY:-} " in *" $svc "*) exit 44 ;; esac
echo "key-for-$svc"
EOF
cat > "$T/bin/launchctl" <<'EOF'
#!/bin/bash
[ "$1" = list ] || echo "$*" >> "$STUB/launchctl.log"
case "$1" in
  bootstrap) touch "$STUB/loaded/$(basename "$3" .plist)"
    # RunAtLoad: a loaded job has run once, so its log exists (doctor 9 checks the log's age)
    lg=$(sed -n '/<key>StandardOutPath<\/key>/{n;s/.*<string>\(.*\)<\/string>.*/\1/p;}' "$3")
    [ -z "$lg" ] || { mkdir -p "$(dirname "$lg")"; touch "$lg"; } ;;
  bootout) rm -f "$STUB/loaded/${2##*/}" ;;
  list) [ -e "$STUB/loaded/$2" ] || exit 113 ;;
esac
exit 0
EOF
cat > "$T/bin/curl" <<'EOF'
#!/bin/bash
# Read stdin only when the real call does (--config -); `curl --version` must not wait on an open terminal.
case " $* " in *"/api/config"*) [ -z "${STUB_DASH_DOWN:-}" ] || exit 7; exit 0 ;; esac   # the dashboard's page (doctor 12)
case " $* " in *" --config - "*) cat > /dev/null ;; *) echo "curl 8.0.0 (stub)"; exit 0 ;; esac
body=""; while [ $# -gt 0 ]; do [ "$1" = --data ] && body=$2; shift; done
q=$(jq -r .query <<< "$body"); n=$(jq -r '.variables.n // empty' <<< "$body")
echo "$q" | head -c 60 >> "$STUB/curl.log"; echo >> "$STUB/curl.log"
case "$q" in
  *workflowStateCreate*) echo "$n" >> "$STUB/states"; echo '{"data":{"workflowStateCreate":{"success":true}}}' ;;
  *issueLabelCreate*) echo "$n" >> "$STUB/labels"; echo '{"data":{"issueLabelCreate":{"success":true}}}' ;;
  *"nodes { key name }"*) echo '{"data":{"teams":{"nodes":[{"key":"DMO","name":"Demo"},{"key":"OTH","name":"Other"}]}}}' ;;
  *"viewer {"*) echo '{"data":{"viewer":{"name":"Pat Doe"}}}' ;;
  *"teams("*) [ -z "${STUB_TEAM_FAIL:-}" ] && echo '{"data":{"teams":{"nodes":[{"id":"team-1"}]}}}' || echo '{"errors":[{"message":"Authentication required"}]}' ;;
  *"workflowStates("*) jq -Rn '{data:{workflowStates:{nodes:[inputs|{name:.}]}}}' < "$STUB/states" ;;
  *"issueLabels("*) jq -Rn '{data:{issueLabels:{nodes:[inputs|{name:.}]}}}' < "$STUB/labels" ;;
  *"users("*) c=${STUB_USERS:-1}; jq -nc --argjson c "$c" '{data:{users:{nodes:[range($c)|{id:"u\(.)"}]}}}' ;;
  *) echo '{"errors":[{"message":"unexpected query"}]}' ;;
esac
EOF
cat > "$T/bin/gh" <<'EOF'
#!/bin/bash
case "$1" in
  auth) [ "${STUB_GH_FAIL:-}" = auth ] && exit 1; exit 0 ;;
  api) [ "${STUB_GH_FAIL:-}" = repo ] && exit 1; echo owner/demo; exit 0 ;;
esac
exit 0
EOF
cat > "$T/bin/lsof" <<'EOF'
#!/bin/bash
case "$*" in
  *-iTCP:"${STUB_LSOF_PORT:-none}"*) echo 4242 ;;
  *"-p 4242"*) printf 'p4242\nn%s\n' "${STUB_LSOF_CWD:-/elsewhere}" ;;
esac
exit 0
EOF
cat > "$T/bin/uv" <<'EOF'
#!/bin/bash
[ "${STUB_UV_MISSING:-}" = 1 ] && exit 127
[ "$1" = python ] && [ "${STUB_UV_NO_PYTHON:-}" = 1 ] && exit 1
echo "uv 0.9.9"
exit 0
EOF
# STUB_CLAUDE_LOGIN=out: `claude auth status` says signed out (and exits 1, as the real one does)
cat > "$HOME/.local/bin/claude" <<'STUBEOF'
#!/bin/sh
if [ "$1" = auth ]; then
  if [ "${STUB_CLAUDE_LOGIN:-in}" = out ]; then echo '{"loggedIn": false, "authMethod": "none"}'; exit 1; fi
  echo '{"loggedIn": true}'; exit 0
fi
echo "1.2.3 (Claude Code)"
STUBEOF
# The dashboard page is built with Node 24 and npm; stub both so the test does not depend on the host's Node (or the network).
cat > "$T/bin/node" <<'EOF'
#!/bin/sh
[ "$1" = "--version" ] && { echo v24.1.0; exit 0; }
exit 0
EOF
cat > "$T/bin/npm" <<'EOF'
#!/bin/sh
case "$1" in
  ci) mkdir -p node_modules ;;
  run) mkdir -p ../dist/assets; echo '<meta name="doctor-token" content="__DOCTOR_TOKEN__">' > ../dist/index.html ;;
esac
exit 0
EOF
export FACTORY_DASHBOARD_NODE_DIRS=""   # no other Node is looked for outside PATH
chmod +x "$T/bin/"* "$HOME/.local/bin/claude"
export PATH="$T/bin:$PATH"
# what Claude Code writes when the Linear connector has been connected (doctor 13 reads it; it starts no run)
printf '{"claudeAiMcpEverConnected":["claude.ai Gmail","claude.ai Linear"]}\n' > "$HOME/.claude.json"
reset_tracker() {
  printf '%s\n' Spec "Ready to implement" "In Progress" "In Review" Ready Done > "$STUB/states"   # "Needs action" is missing
  printf '%s\n' watcher queued needs-human agent-question parallel-safe agent:implementer agent:reviewer agent:verifier > "$STUB/labels"   # agent:upkeep is missing
}
reset_tracker

# the stub uv (for the doctor's tool check) hands `uv run` to the real one, which starts the dashboard and the client
cat > "$T/bin/uv" <<STUB
#!/bin/bash
[ "\$1" = run ] && exec "$REAL_UV" "\$@"
[ "\$1" = python ] && exit 0
echo "uv 0.9.9"
STUB
chmod +x "$T/bin/uv"

# the fixture dashboard page has the token placeholder the server fills in
mkdir -p "$T/dist"; cp -R "$SCRIPTS/fixtures/dashboard-dist/." "$T/dist/"; export FACTORY_DASHBOARD_DIST="$T/dist"

# ---- `factory setup` on a Mac with no project: it installs the dashboard (no factory.yaml needed) and opens the page ----
H2="$T/home2"; mkdir -p "$H2/Library/LaunchAgents"
SPORT=$((30000 + RANDOM % 10000))
printf '#!/bin/sh\necho "$@" >> "%s/open.log"\n' "$T" > "$T/bin/open-stub"; chmod +x "$T/bin/open-stub"
OUT=$(HOME="$H2" FACTORY_SETUP_PORT=$SPORT FACTORY_SETUP_OPEN="$T/bin/open-stub" FACTORY_SETUP_WAIT=3 "$ROOT/factory/bin/factory" setup --from-working-tree 2>&1 < /dev/null); RC=$?
check "factory setup: installs the dashboard with no project and no gate, then opens the page" "$([ $RC -eq 0 ] && has "$OUT" 'Installed the dashboard job' && grep -q "http://bulletfarm.localhost:$SPORT/#setup" "$T/open.log"; echo $?)"
[ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'
FD2="$H2/Library/Application Support/bullet-farm"
check "factory setup: the dashboard job, its files (setup module included) and the engine record are in the factory dir" "$([ -f "$H2/Library/LaunchAgents/com.bulletfarm.dashboard.plist" ] && [ -f "$FD2/dashboard/setupflow.py" ] && [ -f "$FD2/factory-repo" ] && [ ! -e "$H2/Library/LaunchAgents/com.bulletfarm.watcher-gate.plist" ]; echo $?)"
check "factory setup: the job's port is the one asked for" "$(grep -qF "<string>$SPORT</string>" "$H2/Library/LaunchAgents/com.bulletfarm.dashboard.plist"; echo $?)"
: > "$T/open.log"
OUT=$(HOME="$H2" FACTORY_SETUP_PORT=$SPORT FACTORY_SETUP_OPEN="$T/bin/open-stub" FACTORY_SETUP_WAIT=3 "$ROOT/factory/bin/factory" setup --from-working-tree 2>&1 < /dev/null)
check "factory setup: run again it only opens the page" "$(has "$OUT" 'The dashboard is installed' && ! has "$OUT" 'Installed the dashboard job' && [ -s "$T/open.log" ]; echo $?)"

# ---- a throwaway engine clone: this tree's files, pushed to its own origin/main, so the doctor's checks of the installed scripts pass ----
git init -q --bare -b main "$T/engine-origin.git"
git init -q -b main "$T/engine"; git -C "$T/engine" remote add origin "$T/engine-origin.git"
git -C "$ROOT" ls-files --cached --others --exclude-standard | rsync -a --files-from=- "$ROOT/" "$T/engine/"
git -C "$T/engine" add -A >/dev/null; git -C "$T/engine" commit -q -m engine; git -C "$T/engine" push -q origin main
export FACTORY_ENGINE="$T/engine" FACTORY_DASHBOARD_SETUP_FROM_TREE=1   # the engine the page runs; init installs its working tree

# ---- the fixture project: a git repo with an origin URL and no factory.yaml ----
REPO="$HOME/code/demo"; mkdir -p "$REPO"
git init -q -b main "$REPO"; git -C "$REPO" remote add origin "git@github.com:owner/demo.git"
printf '{"name":"demo","scripts":{"test":"echo ok"}}\n' > "$REPO/package.json"; echo '{}' > "$REPO/package-lock.json"
printf '.claude/worktrees/\n' > "$REPO/.gitignore"
git -C "$REPO" add -A; git -C "$REPO" commit -q -m init
# nothing is set up on this Mac: no gate, no registry (it has only the Mac-wide dashboard block, as a user who set Tailscale up first would)
FD="$HOME/Library/Application Support/bullet-farm"; mkdir -p "$FD"
PORT=$((30000 + RANDOM % 10000))
printf 'global:\n  dashboard:\n    port: %s\n    tailscale_host: mac-studio.tail1234.ts.net\n    tailscale_login: owner@example.com\nprojects: []\n' "$PORT" > "$FD/projects.yaml"
echo '{}' > "$FD/watcher-status.json"   # stands in for a gate tick
# Tailscale is serving the dashboard (the doctor checks it when tailscale_host is set)
printf '#!/bin/bash\ncat "%s/ts.json"\n' "$T" > "$T/tailscale"; chmod +x "$T/tailscale"; export FACTORY_TAILSCALE="$T/tailscale"
printf '{"TCP":{"443":{"HTTPS":true}},"Web":{"mac-studio.tail1234.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:%s"}}}}}\n' "$PORT" > "$T/ts.json"
# what `factory setup` leaves: the dashboard job loaded, its page built from the engine's current source
touch "$STUB/loaded/com.bulletfarm.dashboard"; mkdir -p "$FD/dashboard"
printf '%s origin\n' "$(git -C "$T/engine" rev-parse origin/main:scripts/dashboard/web)" > "$FD/dashboard/build-source"
printf '#!/bin/bash\necho "$1" >> "%s/dir/auth.log"\n[ "$(cat "%s/dir/mode")" = ok ]\n' "$T" "$T" > "$T/auth.sh"; chmod +x "$T/auth.sh"
mkdir -p "$T/dir"; echo ok > "$T/dir/mode"
FACTORY_DASHBOARD_AUTH="$T/auth.sh" FACTORY_DASHBOARD_LAUNCH_AGENTS="$HOME/Library/LaunchAgents" \
  "$SCRIPTS/factory-dashboard.sh" --factory-dir "$FD" --state-dir "$FD" --log-dir "$HOME/Library/Logs/bullet-farm-watcher" --port "$PORT" >"$T/dash.out" 2>&1 &
PID=$!
for _ in $(seq 1 60); do /usr/bin/curl -sf --max-time 2 "http://127.0.0.1:$PORT/api/live" >/dev/null 2>&1 && break; sleep 0.25; done
"$SCRIPTS/dashboard/setup-test.py" "$PORT" "$T/dir" "$REPO" > "$T/client.out" 2>&1; RC=$?
grep -v '^setup-test:' "$T/client.out"
check "setup page API: every check passes" "$RC"
[ $RC -eq 0 ] || tail -n 30 "$T/dash.out"
PASS=$(grep -oE 'setup-test: [0-9]+ passed' "$T/client.out" | grep -oE '[0-9]+' || echo 0)
echo "setup page API: $PASS checks passed in the client"
kill $PID 2>/dev/null; wait $PID 2>/dev/null; PID=""
BEFORE=$(git -C "$REPO" status --porcelain; cat "$REPO/factory.yaml")
OUT=$("$ROOT/factory/bin/factory" init --project "$REPO" --from-working-tree --yes 2>&1 < /dev/null); RC=$?
check "the terminal path still works: factory init on the set-up project succeeds and changes nothing" "$([ $RC -eq 0 ] && has "$OUT" '6. launchd jobs are already installed' && [ "$BEFORE" = "$(git -C "$REPO" status --porcelain; cat "$REPO/factory.yaml")" ]; echo $?)"
[ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'
OUT=$("$ROOT/factory/bin/factory" init --project "$T/home/code" --from-working-tree --print-config 2>&1 < /dev/null); RC=$?
check "init --print-config on a folder that is not a repository fails and writes nothing" "$([ $RC -ne 0 ] && [ ! -e "$T/home/code/factory.yaml" ]; echo $?)"

test_safety_check
echo "dashboard setup: $FAILS failed"
[ "$FAILS" = 0 ]
