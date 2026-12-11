#!/bin/bash
# Tests for install-dashboard.sh: a fake HOME, a stub launchctl and throwaway repos, so it never touches the real
# LaunchAgents or launchd. A taken port is a real listener on a free port.
#
#   scripts/test-install-dashboard.sh
set -uo pipefail
SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
for v in $(env | grep -oE '^(FACTORY|BULLET)[A-Z_]*'); do unset "$v"; done
export FACTORY_CONFIG="$SCRIPTS/fixtures/acme.factory.yaml"
INSTALL="$SCRIPTS/install-dashboard.sh"
FAILS=0
check() { if [ "$2" -eq 0 ]; then echo "ok   $1"; else echo "FAIL $1"; FAILS=$((FAILS+1)); fi; }

# show_fail <what>: when the install just run ($OUT, $RC) failed, print its exit status and output, so a CI log says why.
show_fail() { [ "$RC" -eq 0 ] || { echo "     $1: the installer exited $RC; its output:"; printf '%s\n' "$OUT" | sed 's/^/       /'; }; }

T=$(mktemp -d "${TMPDIR:-/tmp}/install-dashboard-test.XXXXXX"); T="$(cd "$T" && pwd -P)"
LPID=""; trap 'kill $LPID 2>/dev/null; rm -rf "$T"' EXIT
. "$SCRIPTS/lib-test-safety.sh"; test_safety_init "$T"   # throwaway HOME, recording osascript on PATH
mkdir -p "$T/bin" "$HOME/Library/LaunchAgents"
# The stub logs its arguments. $T/stub/not_loaded makes `list` fail; $T/stub/bootstrap_fail holds how many bootstraps
# still fail (decremented on each call).
mkdir -p "$T/stub"
cat > "$T/bin/launchctl" <<STUB
#!/bin/sh
echo "\$@" >> "$T/launchctl.log"
case "\$1" in
  list) [ ! -f "$T/stub/not_loaded" ] || exit 1 ;;
  bootstrap)
    n=\$(cat "$T/stub/bootstrap_fail" 2>/dev/null || echo 0)
    if [ "\$n" -gt 0 ]; then echo \$((n-1)) > "$T/stub/bootstrap_fail"; echo "Input/output error" >&2; exit 5; fi ;;
esac
exit 0
STUB
chmod +x "$T/bin/launchctl"
# The page is built by npm, which this test must not run (no downloads, no build): stub node and npm. $T/stub/node_version
# sets what node reports (default v24.1.0); $T/stub/npm_fail makes `npm ci` fail. `npm run build` writes ../dist.
cat > "$T/bin/node" <<STUB
#!/bin/sh
[ "\$1" = "--version" ] && { cat "$T/stub/node_version" 2>/dev/null || echo v24.1.0; exit 0; }
exit 0
STUB
cat > "$T/bin/npm" <<STUB
#!/bin/sh
echo "npm \$*" >> "$T/npm.log"
case "\$1" in
  ci) [ ! -f "$T/stub/npm_fail" ] || { echo "npm error network down" >&2; exit 1; }; mkdir -p node_modules; [ ! -e LOCAL_MARK ] || echo found >> "$T/local_mark.log" ;;
  run) mkdir -p ../dist/assets; echo '<meta name="doctor-token" content="__DOCTOR_TOKEN__">' > ../dist/index.html; cat "$T/stub/build_mark" > ../dist/assets/app.js 2>/dev/null ;;
esac
exit 0
STUB
chmod +x "$T/bin/node" "$T/bin/npm"
export FACTORY_DASHBOARD_NODE_DIRS=""   # no other Node is looked for outside PATH
export FACTORY_DASHBOARD_RETRY_SLEEP=0.1 FACTORY_DASHBOARD_PORT_CHECKS=8
export PATH="$T/bin:$PATH"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
LA="$HOME/Library/LaunchAgents"; PLIST="$LA/com.bulletfarm.dashboard.plist"
STATE="$HOME/Library/Application Support/acme"
PORT=$((30000 + RANDOM % 10000))

# ---- render: the default port, restart, login start, no network address ----
OUT=$("$INSTALL" --render 2>&1); RC=$?
check "render succeeds" $RC
echo "$OUT" | grep -q '__'
check "no placeholders left" "$([ $? -ne 0 ]; echo $?)"
echo "$OUT" | grep -A1 '<string>--port</string>' | grep -qF '<string>27272</string>'
check "the default port is 27272" $?
echo "$OUT" | grep -A1 '<key>KeepAlive</key>' | grep -q '<true/>'
check "restarts if it dies" $?
echo "$OUT" | grep -A1 '<key>RunAtLoad</key>' | grep -q '<true/>'
check "starts at login" $?
echo "$OUT" | grep -A1 '<key>ThrottleInterval</key>' | grep -q '<integer>60</integer>'
check "a failing start is throttled, not a tight loop" $?
echo "$OUT" | grep -qF "<string>$STATE/factory-dashboard.py</string>"
check "runs the installed copy, in the state dir when there is no registry" $?
echo "$OUT" | grep -qF "<string>$HOME/Library/Logs/acme-watcher/dashboard.log</string>"
check "logs to the log dir" $?
echo "$OUT" | grep -qE '0\.0\.0\.0|sudo'
check "nothing in the plist opens a network address or needs sudo" "$([ $? -ne 0 ]; echo $?)"

# ---- the port comes from factory.yaml without a registry, from the registry's global: block with one ----
printf 'dashboard:\n  port: 31234\n' > "$T/ports.yaml"; cat "$FACTORY_CONFIG" "$T/ports.yaml" > "$T/p.factory.yaml"
OUT=$(FACTORY_CONFIG="$T/p.factory.yaml" "$INSTALL" --render 2>&1)
echo "$OUT" | grep -A1 '<string>--port</string>' | grep -qF '<string>31234</string>'
check "no registry: dashboard.port from factory.yaml" $?
git init -q -b main "$T/proj"; git -C "$T/proj" commit -q --allow-empty -m p
git init -q -b main "$T/other"; git -C "$T/other" commit -q --allow-empty -m o
FAC="$T/fac"; mkdir -p "$FAC"
printf 'projects:\n  - slug: acme\n    repo: %s\n    state_dir: %s/acme-state\n  - slug: harbor\n    repo: %s\n    state_dir: %s/harbor-state\nglobal:\n  log_dir: %s/logs\n  dashboard:\n    port: %s\n' "$T/proj" "$T" "$T/other" "$T" "$T" "$PORT" > "$FAC/projects.yaml"
OUT=$(FACTORY_CONFIG="$T/p.factory.yaml" "$INSTALL" --render --project "$T/proj" --factory-dir "$FAC" 2>&1)
echo "$OUT" | grep -A1 '<string>--port</string>' | grep -qF "<string>$PORT</string>"
check "registry: dashboard.port from the global: block, not factory.yaml" $?
echo "$OUT" | grep -qF "<string>$FAC/factory-dashboard.py</string>" && echo "$OUT" | grep -qF "<string>$T/logs/dashboard.log</string>"
check "registry: runs from the factory dir and logs to global.log_dir" $?

# ---- install: files, plist, launchctl; the address is printed ----
: > "$T/launchctl.log"
OUT=$("$INSTALL" --from-working-tree --project "$T/proj" --factory-dir "$FAC" 2>&1); RC=$?
show_fail "install"
check "install succeeds" $RC
check "install: the plist is written" "$([ -f "$PLIST" ]; echo $?)"
check "install: the script and the built page are copied to the factory dir" "$([ -x "$FAC/factory-dashboard.py" ] && [ -f "$FAC/dashboard/dist/index.html" ] && [ -f "$FAC/dashboard/flow.py" ] && [ -f "$FAC/dashboard/configedit.py" ]; echo $?)"
check "install: the page was built with npm ci --ignore-scripts" "$(grep -c '^npm ci --ignore-scripts' "$T/npm.log" | grep -qx 1; echo $?)"
check "install: the build keeps the doctor token placeholder" "$(grep -q __DOCTOR_TOKEN__ "$FAC/dashboard/dist/index.html"; echo $?)"
check "install: no front-end source or node_modules is installed" "$([ ! -e "$FAC/dashboard/web" ] && [ ! -e "$FAC/dashboard/node_modules" ]; echo $?)"
check "install: the source of the build is recorded (working tree)" "$([ "$(cat "$FAC/dashboard/build-source")" = "tree tree" ]; echo $?)"
echo "$OUT" | grep -qF "http://bulletfarm.localhost:$PORT/" && echo "$OUT" | grep -qF "http://127.0.0.1:$PORT/"
check "install: prints both addresses" $?
grep -q "bootstrap .*com.bulletfarm.dashboard.plist" "$T/launchctl.log"
check "install: the job is bootstrapped" $?
# ---- install from origin/main (no --from-working-tree): from any folder, and without the checkout's own changes ----
# A throwaway engine clone with its own bare origin, so the installer's `git fetch origin` stays local.
ENG="$T/eng"; mkdir -p "$ENG"; git init -q --bare -b main "$T/eng-origin.git"; git init -q -b main "$ENG"
git -C "$ENG" remote add origin "$T/eng-origin.git"
(cd "$(git -C "$SCRIPTS" rev-parse --show-toplevel)" && git ls-files -z | tar --null -T - -cf "$T/eng.tar") && tar -x -C "$ENG" -f "$T/eng.tar"   # via a file: a pipe fails now and then (see lib-install-source.sh)
git -C "$ENG" add -A; git -C "$ENG" -c user.name=t -c user.email=t@t commit -q -m engine; git -C "$ENG" push -q origin main 2>/dev/null
git -C "$ENG" fetch -q origin
touch "$ENG/scripts/dashboard/web/LOCAL_MARK"; : > "$T/local_mark.log"; WANT=$(git -C "$ENG" rev-parse origin/main:scripts/dashboard/web)
OUT=$(cd "$T" && "$ENG/scripts/install-dashboard.sh" --project "$T/proj" --factory-dir "$FAC" 2>&1); RC=$?
rm -f "$ENG/scripts/dashboard/web/LOCAL_MARK"
show_fail "origin install"
check "origin install: succeeds from another folder" $RC
check "origin install: the page is installed" "$([ -f "$FAC/dashboard/dist/index.html" ]; echo $?)"
check "origin install: the source of the build is recorded (origin)" "$([ "$(cat "$FAC/dashboard/build-source")" = "$WANT origin" ]; echo $?)"
check "origin install: a local change under scripts/dashboard/web is not in the build" "$([ ! -s "$T/local_mark.log" ]; echo $?)"
# a second project: the same single job is updated, never a second one
OUT=$("$INSTALL" --from-working-tree --project "$T/other" --factory-dir "$FAC" 2>&1); RC=$?
show_fail "second project"
check "second project: install succeeds" $RC
check "second project: exactly one dashboard job" "$([ "$(grep -l 'factory-dashboard.py' "$LA"/*.plist | wc -l | tr -d ' ')" = 1 ]; echo $?)"
grep -q "bootout .*com.bulletfarm.dashboard" "$T/launchctl.log"
check "second project: the old job is replaced in place" $?

# ---- Node: too old, or a failed build, leaves the installed dashboard as it is ----
echo "v1" > "$T/stub/build_mark"; run_inst() { "$INSTALL" --from-working-tree --project "$T/proj" --factory-dir "$FAC" 2>&1; }
run_inst >/dev/null; BEFORE=$(cat "$FAC/dashboard/dist/assets/app.js")
echo "v2" > "$T/stub/build_mark"; echo v16.18.1 > "$T/stub/node_version"; : > "$T/launchctl.log"
OUT=$(run_inst); RC=$?
check "old Node: exit status 3" "$([ $RC -eq 3 ]; echo $?)"
echo "$OUT" | grep -q 'wrong version' && echo "$OUT" | grep -q 'brew install node@24'
check "old Node: says why and what to do" $?
check "old Node: the installed page is unchanged" "$([ "$(cat "$FAC/dashboard/dist/assets/app.js")" = "$BEFORE" ]; echo $?)"
check "old Node: the job is not touched" "$(! grep -q 'bootout\|bootstrap' "$T/launchctl.log"; echo $?)"
echo "$OUT" | grep -q 'keeps running as it is'
check "old Node: says the installed dashboard keeps running" $?
# no Node at all: PATH holds only the stub tools minus node and npm
mv "$T/bin/node" "$T/bin/node.off"; mv "$T/bin/npm" "$T/bin/npm.off"; : > "$T/launchctl.log"
# A PATH with every tool the host has except node, npm and npx: a folder of links to them (the stubs are not among them).
mkdir -p "$T/nonode"; IFS=: read -ra PD <<< "$PATH"
for d in "${PD[@]}"; do [ "$d" = "$T/bin" ] && continue; for f in "$d"/*; do b="${f##*/}"; case "$b" in node|npm|npx) continue ;; esac; [ -x "$f" ] && [ ! -d "$f" ] && [ ! -e "$T/nonode/$b" ] && ln -s "$f" "$T/nonode/$b"; done; done
for b in launchctl; do ln -sf "$T/bin/$b" "$T/nonode/$b"; done
OUT=$(PATH="$T/nonode" run_inst); RC=$?
check "no Node: exit status 3" "$([ $RC -eq 3 ]; echo $?)"
echo "$OUT" | grep -q 'is not installed' && echo "$OUT" | grep -q 'brew install node@24'
check "no Node: says why and what to do" $?
check "no Node: the installed page is unchanged" "$([ "$(cat "$FAC/dashboard/dist/assets/app.js")" = "$BEFORE" ]; echo $?)"
check "no Node: the job is not touched" "$(! grep -q 'bootout\|bootstrap' "$T/launchctl.log"; echo $?)"
mv "$T/bin/node.off" "$T/bin/node"; mv "$T/bin/npm.off" "$T/bin/npm"
echo v24.1.0 > "$T/stub/node_version"; touch "$T/stub/npm_fail"
OUT=$(run_inst); RC=$?
check "failed build: exit status 3" "$([ $RC -eq 3 ]; echo $?)"
grep -q 'network down' <<< "$OUT"; GRC=$?
[ $GRC -eq 0 ] || { echo "     the installer exited $RC; its output:"; printf '%s\n' "$OUT" | sed 's/^/       /'; }
check "failed build: shows the end of the build output" $GRC
check "failed build: the installed page is unchanged" "$([ "$(cat "$FAC/dashboard/dist/assets/app.js")" = "$BEFORE" ]; echo $?)"
rm -f "$T/stub/npm_fail"
OUT=$(run_inst); RC=$?
show_fail "working Node and build"
check "a working Node and build updates the page" "$([ $RC -eq 0 ] && [ "$(cat "$FAC/dashboard/dist/assets/app.js")" = v2 ]; echo $?)"

# ---- a taken port ----
# listen <seconds>: a real listener on $PORT for that long; returns once it is up.
listen() {
  : > "$T/listener.out"
  uv run --offline python -c "
import socket, sys, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(('127.0.0.1', $PORT)); s.listen(5)
print('up', flush=True); s.settimeout($1)
end = time.time() + $1
while time.time() < end:
    try: s.accept()[0].close()
    except Exception: pass" > "$T/listener.out" 2>&1 &
  LPID=$!
  for _ in $(seq 1 40); do grep -q up "$T/listener.out" 2>/dev/null && break; sleep 0.25; done
}
# `uv run` starts python as a child: killing only uv leaves the listener holding the port until its timer ends, which made the
# next listen() fail to bind on a slow machine. Kill whatever listens on the port too, and wait until it is free.
stop_listener() {
  kill $LPID 2>/dev/null; pkill -P "$LPID" 2>/dev/null; wait $LPID 2>/dev/null; LPID=""
  for _ in $(seq 1 40); do
    p="$(lsof -ti "tcp:$PORT" -sTCP:LISTEN 2>/dev/null)"; [ -z "$p" ] && break
    kill $p 2>/dev/null; sleep 0.25
  done
}
run_install() { "$INSTALL" --from-working-tree --project "$T/proj" --factory-dir "$FAC" 2>&1; }

# no job loaded: refused at once, nothing written
rm -f "$PLIST"; touch "$T/stub/not_loaded"; : > "$T/launchctl.log"
listen 120
START=$SECONDS
# A wait would be 50 s here (200 checks), far above what a slow, busy machine needs for the page build; the build and
# the installer's own work are counted in the elapsed time, so the limit is well under the wait, not near zero.
OUT=$(FACTORY_DASHBOARD_PORT_CHECKS=200 run_install); RC=$?
check "taken port, no job loaded: refused" "$([ $RC -ne 0 ]; echo $?)"
echo "$OUT" | grep -q "Port $PORT is already in use"
check "taken port, no job loaded: the message names the port" $?
check "taken port, no job loaded: no plist written" "$([ ! -f "$PLIST" ]; echo $?)"
check "taken port, no job loaded: no waiting" "$([ $((SECONDS - START)) -lt 40 ]; echo $?)"
check "taken port, no job loaded: nothing bootstrapped" "$(! grep -q bootstrap "$T/launchctl.log"; echo $?)"
stop_listener
rm -f "$T/stub/not_loaded"

# job loaded, port held a short time after the unload: the install waits and succeeds
run_install >/dev/null
: > "$T/launchctl.log"
listen 1.5
OUT=$(run_install); RC=$?
show_fail "port freed after the unload"
check "port freed shortly after the unload: install succeeds" "$RC"
check "port freed shortly after the unload: the job is bootstrapped" "$(grep -q 'bootstrap .*dashboard.plist' "$T/launchctl.log"; echo $?)"
stop_listener

# job loaded, port taken by another program throughout: refused, port named, old job loaded again
: > "$T/launchctl.log"
listen 120
OUT=$(run_install); RC=$?
check "taken port, job loaded: refused" "$([ $RC -ne 0 ]; echo $?)"
echo "$OUT" | grep -q "Port $PORT is already in use"
check "taken port, job loaded: the message names the port" $?
check "taken port, job loaded: the old job is loaded again" "$([ "$(grep -c bootstrap "$T/launchctl.log")" = 1 ]; echo $?)"
echo "$OUT" | grep -q "loaded again"
check "taken port, job loaded: says so" $?

# the first reload fails: retried, the old job is loaded
: > "$T/launchctl.log"; echo 1 > "$T/stub/bootstrap_fail"
OUT=$(run_install); RC=$?
check "first reload fails: still refused" "$([ $RC -ne 0 ]; echo $?)"
check "first reload fails: retried" "$([ "$(grep -c bootstrap "$T/launchctl.log")" = 2 ]; echo $?)"
echo "$OUT" | grep -q "loaded again"
check "first reload fails: the old job is loaded" $?

# every reload fails: the dashboard is stopped, and how to start it is said
: > "$T/launchctl.log"; echo 99 > "$T/stub/bootstrap_fail"
OUT=$(run_install); RC=$?
check "every reload fails: refused" "$([ $RC -ne 0 ]; echo $?)"
check "every reload fails: five attempts" "$([ "$(grep -c bootstrap "$T/launchctl.log")" = 5 ]; echo $?)"
echo "$OUT" | grep -q "dashboard is stopped"
check "every reload fails: says the dashboard is stopped" $?
echo "$OUT" | grep -q "Start it with:  launchctl bootstrap"
check "every reload fails: says how to start it" $?
echo 0 > "$T/stub/bootstrap_fail"; rm -f "$PLIST"
stop_listener

# ---- dashboard.enabled: false, and a port that cannot be used ----
cp "$FAC/projects.yaml" "$T/projects.good"
yq -i '.global.dashboard.enabled = false' "$FAC/projects.yaml"
OUT=$("$INSTALL" --from-working-tree --project "$T/proj" --factory-dir "$FAC" 2>&1); RC=$?
check "enabled false in the registry: refuses and installs nothing" "$([ $RC -ne 0 ] && [ ! -f "$PLIST" ] && echo "$OUT" | grep -q 'dashboard.enabled is false'; echo $?)"
cp "$T/projects.good" "$FAC/projects.yaml"
for bad in 80 49152 abc; do
  yq -i ".global.dashboard.port = \"$bad\"" "$FAC/projects.yaml"
  "$INSTALL" --from-working-tree --project "$T/proj" --factory-dir "$FAC" >/dev/null 2>&1; RC=$?
  check "port $bad: refused" "$([ $RC -ne 0 ] && [ ! -f "$PLIST" ]; echo $?)"
done
cp "$T/projects.good" "$FAC/projects.yaml"

# ---- uninstall: the job and its copies go; logs and state stay ----
"$INSTALL" --from-working-tree --project "$T/proj" --factory-dir "$FAC" >/dev/null 2>&1
mkdir -p "$T/logs"; echo log > "$T/logs/dashboard.log"
: > "$T/launchctl.log"
OUT=$("$INSTALL" --uninstall --project "$T/proj" --factory-dir "$FAC" 2>&1); RC=$?
check "uninstall succeeds" $RC
check "uninstall: plist and copies removed" "$([ ! -f "$PLIST" ] && [ ! -e "$FAC/factory-dashboard.py" ] && [ ! -e "$FAC/dashboard" ]; echo $?)"
check "uninstall: the job is booted out" "$(grep -q 'bootout .*com.bulletfarm.dashboard' "$T/launchctl.log"; echo $?)"
check "uninstall: logs and the registry are left" "$([ -f "$T/logs/dashboard.log" ] && [ -f "$FAC/projects.yaml" ]; echo $?)"

exit $((FAILS > 0))
