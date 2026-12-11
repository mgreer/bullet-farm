#!/bin/bash
# Tests for install-watcher-gate.sh: installs from origin/main, not the
# checkout. Uses a fake HOME, stub launchctl/security and a throwaway repo, so it
# never touches the real LaunchAgents or launchd.
#
#   scripts/test-install-watcher-gate.sh
set -uo pipefail
export FACTORY_CONFIG="$(cd "$(dirname "$0")" && pwd)/fixtures/acme.factory.yaml"
SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
FAILS=0
check() { if [ "$2" -eq 0 ]; then echo "ok   $1"; else echo "FAIL $1"; FAILS=$((FAILS+1)); fi; }

T=$(mktemp -d "${TMPDIR:-/tmp}/install-gate-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
T="$(cd "$T" && pwd -P)"
. "$SCRIPTS/lib-test-safety.sh"; test_safety_init "$T"   # throwaway HOME, recording osascript on PATH
mkdir -p "$T/bin"
for c in launchctl security; do printf '#!/bin/sh\nexit 0\n' > "$T/bin/$c"; chmod +x "$T/bin/$c"; done
export PATH="$T/bin:$PATH"
unset FACTORY_STATE_DIR FACTORY_REPO FACTORY_GLOBAL_DIR FACTORY_LOG_DIR FACTORY_REGISTRY
export FACTORY_OWNER_FILE="$HOME/.factory/gate-owner"
# A Mac with no gate: no gate plist, no registry, no ownership record.
fresh() { rm -f "$HOME"/Library/LaunchAgents/*.plist "$HOME/Library/Application Support/bullet-farm/projects.yaml" "$FACTORY_OWNER_FILE"; }
# A stub launchctl that logs its calls, so tests can see which jobs were booted out.
printf '#!/bin/sh\necho "$@" >> "%s/launchctl.log"\nexit 0\n' "$T" > "$T/bin/launchctl"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

git init -q --bare -b main "$T/origin.git"
git init -q -b main "$T/repo"
git -C "$T/repo" remote add origin "$T/origin.git"
mkdir "$T/repo/scripts"
cp "$SCRIPTS/install-watcher-gate.sh" "$SCRIPTS/lib-install-source.sh" "$SCRIPTS/launchd-watcher-gate.plist" "$SCRIPTS/factory-config.sh" "$SCRIPTS/lib-linear-token.sh" "$SCRIPTS/render-prompt.sh" "$SCRIPTS/render-prompt.jq" "$T/repo/scripts/"
# The gate installer runs install-dashboard.sh; here a stub records its arguments (that installer has its own test).
DASHSTUB='#!/bin/bash\necho "$*" >> "'"$T"'/dashboard.log"\n'
printf "$DASHSTUB" > "$T/repo/scripts/install-dashboard.sh"; chmod +x "$T/repo/scripts/install-dashboard.sh"
echo 'echo DRIVER' > "$T/repo/scripts/factory-gate.sh"
cp "$SCRIPTS/../factory.yaml" "$T/repo/factory.yaml"   # the installer reads the project from factory.yaml
echo 'echo OLD-GATE' > "$T/repo/scripts/watcher-gate.sh"
echo 'echo SUMMARY' > "$T/repo/scripts/run-summary.sh"
git -C "$T/repo" add -A
git -C "$T/repo" commit -q -m "old gate"
git -C "$T/repo" push -q origin main 2>/dev/null
# origin moves on; the checkout stays behind.
git clone -q "$T/origin.git" "$T/other" 2>/dev/null
echo 'echo NEW-GATE' > "$T/other/scripts/watcher-gate.sh"
git -C "$T/other" commit -qam "Add upkeep to the gate"
git -C "$T/other" push -q origin main 2>/dev/null
INSTALL="$T/repo/scripts/install-watcher-gate.sh"
NEWDIR="$HOME/Library/Application Support/bullet-farm"   # BUL-41: the neutral factory dir, not the first project's state dir
GATE="$NEWDIR/watcher-gate.sh"
PLIST="$HOME/Library/LaunchAgents/com.bulletfarm.watcher-gate.plist"

OUT=$("$INSTALL" 2>&1); RC=$?
check "default install succeeds" $RC
grep -q NEW-GATE "$GATE"
check "installs origin/main's gate, not the stale checkout" $?
echo "$OUT" | grep -q "Add upkeep to the gate"
check "names the commit installed from" $?
echo "$OUT" | grep -q "differs from origin/main"
check "says the checkout differs" $?
grep -q OLD-GATE "$T/repo/scripts/watcher-gate.sh"
check "checkout left unchanged" $?
grep -q '__HOME__' "$PLIST"
check "plist placeholder substituted" "$([ $? -ne 0 ]; echo $?)"
grep -qF "$NEWDIR/factory-gate.sh" "$PLIST"
check "plist runs the installed driver" $?
grep -q DRIVER "$NEWDIR/factory-gate.sh"
check "the driver is installed next to the gate" $?

rm -f "$GATE"
OUT=$("$INSTALL" --from-working-tree 2>&1); RC=$?
check "--from-working-tree succeeds" $RC
grep -q OLD-GATE "$GATE"
check "--from-working-tree installs the checkout's file" $?
echo "$OUT" | grep -q "working tree"
check "--from-working-tree says so" $?

rm -f "$GATE"
git -C "$T/repo" remote set-url origin "$T/missing.git"
OUT=$("$INSTALL" 2>&1); RC=$?
check "failing fetch exits non-zero" "$([ $RC -ne 0 ]; echo $?)"
[ ! -e "$GATE" ]
check "failing fetch installs nothing" $?
echo "$OUT" | grep -q "fetch origin failed"
check "failing fetch explains" $?

# --project: the engine is this clone, the project is another repo. Files come from the engine's origin/main; the
# gate is told where the project (factory-repo) and the engine (factory-engine) are.
STATE="$NEWDIR"
git init -q --bare -b main "$T/eng-origin.git"
git init -q -b main "$T/eng"
git -C "$T/eng" remote add origin "$T/eng-origin.git"
mkdir "$T/eng/scripts"
cp "$SCRIPTS/install-watcher-gate.sh" "$SCRIPTS/lib-install-source.sh" "$SCRIPTS/launchd-watcher-gate.plist" "$SCRIPTS/factory-config.sh" "$SCRIPTS/lib-linear-token.sh" "$SCRIPTS/render-prompt.sh" "$SCRIPTS/render-prompt.jq" "$T/eng/scripts/"
printf "$DASHSTUB" > "$T/eng/scripts/install-dashboard.sh"; chmod +x "$T/eng/scripts/install-dashboard.sh"
echo 'echo ENGINE-DRIVER' > "$T/eng/scripts/factory-gate.sh"
echo 'echo ENGINE-GATE' > "$T/eng/scripts/watcher-gate.sh"
echo 'echo SUMMARY' > "$T/eng/scripts/run-summary.sh"
git -C "$T/eng" add -A && git -C "$T/eng" commit -q -m engine && git -C "$T/eng" push -q origin main 2>/dev/null
git init -q -b main "$T/project"
git -C "$T/project" commit -q --allow-empty -m project
fresh; rm -f "$GATE" "$STATE/factory-repo" "$STATE/factory-engine"
OUT=$("$T/eng/scripts/install-watcher-gate.sh" --project "$T/project" 2>&1); RC=$?
check "--project install succeeds" $RC
grep -q ENGINE-GATE "$GATE"
check "--project installs the engine's gate" $?
[ "$(cat "$STATE/factory-repo")" = "$T/eng" ] && [ ! -e "$STATE/factory-engine" ]
check "--project: the neutral factory dir belongs to no project: factory-repo names the engine clone" $?
! grep -q "$T/project" "$PLIST" && ! grep -q 'FACTORY_REPO\|FACTORY_ENV_PREFIX' "$PLIST"
check "--project: the plist names no project (no FACTORY_REPO, no FACTORY_ENV_PREFIX)" $?
[ "$(yq '.projects[0].repo' "$STATE/projects.yaml")" = "$T/project" ] && [ "$(yq '.projects[0] | has("state_dir")' "$STATE/projects.yaml")" = false ]
check "--project: the registry lists the project, with the default state dir" $?
OUT=$("$T/eng/scripts/install-watcher-gate.sh" --project="$T/nope" 2>&1); RC=$?
check "--project with a non-repo path is refused" "$([ $RC -eq 2 ]; echo $?)"
OUT=$("$T/eng/scripts/install-watcher-gate.sh" --uninstall --project "$T/project" 2>&1); RC=$?
check "--uninstall works with --project" $RC
[ ! -e "$STATE/factory-engine" ]
check "--uninstall removes factory-engine" $?
[ ! -e "$GATE" ] && [ ! -e "$HOME/Library/Application Support/acme/factory-gate.sh" ]
check "--uninstall removes the gate and the driver" $?
OUT=$("$T/eng/scripts/install-watcher-gate.sh" 2>&1); RC=$?
[ ! -e "$STATE/factory-engine" ] && [ "$(cat "$STATE/factory-repo")" = "$T/eng" ]
check "without --project the engine is the project (no factory-engine file)" $?

# Installer code older than origin/main is refused: it would fill in newer templates and files with old logic.
git -C "$T/repo" remote set-url origin "$T/origin.git"   # an earlier section pointed it at a missing repo
echo '# newer installer library' >> "$T/other/scripts/lib-install-source.sh"
git -C "$T/other" commit -qam "newer library"; git -C "$T/other" push -q origin main 2>/dev/null
fresh; rm -f "$GATE"
OUT=$("$INSTALL" 2>&1); RC=$?
check "stale installer code is refused" "$([ $RC -eq 1 ]; echo $?)"
echo "$OUT" | grep -q 'differs from origin/main in: scripts/lib-install-source.sh'
check "...and says which file" $?
echo "$OUT" | grep -q 'pull --ff-only'
check "...and what to do" $?
[ ! -e "$GATE" ] && [ ! -e "$PLIST" ]
check "...and installs nothing" $?
OUT=$("$INSTALL" --from-working-tree 2>&1); RC=$?
check "--from-working-tree still installs (for trying installer changes)" $RC

printf 'projects:\n  - slug: acme\n    repo: %s\n' "$T/repo" > "$STATE/projects.yaml"
"$INSTALL" --from-working-tree >/dev/null 2>&1
grep -A1 FACTORY_LOG_DIR "$PLIST" | grep -qF "<string>$HOME/Library/Logs/bullet-farm-watcher</string>"
check "registry: the plist logs to ~/Library/Logs/bullet-farm-watcher by default" $?
grep -A0 'launchd.log' "$PLIST" | grep -qF "$HOME/Library/Logs/bullet-farm-watcher/launchd.log"
check "registry: launchd's own output goes there too" $?
printf 'global:\n  log_dir: ~/Library/Logs/mine\nprojects:\n  - slug: acme\n    repo: %s\n' "$T/repo" > "$STATE/projects.yaml"
"$INSTALL" --from-working-tree >/dev/null 2>&1
grep -A1 FACTORY_LOG_DIR "$PLIST" | grep -qF "<string>$HOME/Library/Logs/mine</string>"
check "registry: global.log_dir overrides the default" $?
rm -f "$STATE/projects.yaml"

# ---- BUL-28: a Mac has one gate, the shared gate ----
LA="$HOME/Library/LaunchAgents"
mkgate() {  # mkgate <label> <dir> <first project's repo>: a gate job as an earlier install left it
  mkdir -p "$2"; echo 'echo STALE' > "$2/factory-gate.sh"; echo 'echo STALE' > "$2/watcher-gate.sh"; printf '%s\n' "$3" > "$2/factory-repo"
  cat > "$LA/$1.plist" <<PLIST
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$1</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$2/factory-gate.sh</string>
  </array>
  <key>StartInterval</key>
  <integer>77</integer>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>/usr/bin:/bin</string>
    <key>FACTORY_REPO</key>
    <string>$3</string>
    <key>FACTORY_STATE_DIR</key>
    <string>$2</string>
    <key>FACTORY_LOG_DIR</key>
    <string>$HOME/shared-logs</string>
    <key>FACTORY_ENV_PREFIX</key>
    <string>FIRST</string>
  </dict>
</dict>
</plist>
PLIST
}
gates() { ls "$LA"/*.plist 2>/dev/null | wc -l | tr -d ' '; }
SH="$T/shared"

# no gate: one gate, in registry mode, listing this project with its current state dir; the owner is recorded
fresh; rm -rf "$STATE/factory-repo"; : > "$T/launchctl.log"
OUT=$("$INSTALL" --from-working-tree 2>&1); RC=$?
check "no gate: installs one" "$([ $RC -eq 0 ] && [ "$(gates)" = 1 ]; echo $?)"
[ "$(yq '.projects[0].repo' "$STATE/projects.yaml")" = "$T/repo" ] && [ "$(yq '.projects[0] | has("state_dir")' "$STATE/projects.yaml")" = false ]
check "no gate: the registry lists this project, its state is <factory dir>/projects/<slug> (no state_dir)" $?
[ "$(cat "$FACTORY_OWNER_FILE")" = "$STATE" ]
check "no gate: the owning folder is recorded in the fixed per-user place" $?
[ -f "$LA/com.bulletfarm.watcher-gate.plist" ] && [ ! -e "$LA/com.acme.watcher-gate.plist" ]
check "no gate: the gate job is com.bulletfarm.watcher-gate, not named after the project" $?
grep -A1 FACTORY_STATE_DIR "$LA/com.bulletfarm.watcher-gate.plist" | grep -qF "<string>$STATE</string>"
check "no gate: the plist's state dir is the factory dir" $?
[ ! -e "$HOME/Library/Application Support/acme" ]
check "no gate: nothing is created in the project's own state dir" $?
# a second plain install updates the neutral gate in place and keeps the registry
OUT=$("$INSTALL" --from-working-tree 2>&1); RC=$?
check "neutral gate: a plain install updates it in place" "$([ $RC -eq 0 ] && [ "$(gates)" = 1 ] && echo "$OUT" | grep -q "updating the shared gate com.bulletfarm.watcher-gate in $STATE"; echo $?)"
! grep -q 'FACTORY_REPO' "$LA/com.bulletfarm.watcher-gate.plist" && [ "$(yq '.projects | length' "$STATE/projects.yaml")" = 1 ]
check "neutral gate: still no project in the plist, registry unchanged" $?
# removing the first project's registry entry leaves the shared gate working
yq -i '.projects += [{"slug": "second", "repo": "'"$T/project"'"}]' "$STATE/projects.yaml"
yq -i 'del(.projects[] | select(.slug == "acme"))' "$STATE/projects.yaml"
OUT=$("$INSTALL" --from-working-tree --project "$T/project" 2>&1); RC=$?
check "neutral gate: after the first project is removed, another project's install still updates the gate" "$([ $RC -eq 0 ] && [ "$(gates)" = 1 ] && [ -f "$STATE/factory-gate.sh" ]; echo $?)"

# a shared gate that lists this project: updated in place from any listed project; its own settings stay
fresh; rm -rf "$SH" "$T/extra"
mkgate com.shared.watcher-gate "$SH" "$T/project"
printf 'projects:\n  - slug: first\n    repo: %s\n  - slug: acme\n    repo: %s\n' "$T/project" "$T/repo" > "$SH/projects.yaml"
OUT=$("$INSTALL" --from-working-tree 2>&1); RC=$?
check "shared gate: a plain install from a listed project succeeds" $RC
check "shared gate: exactly one gate job is left, the shared one" "$([ "$(gates)" = 1 ] && [ -f "$LA/com.shared.watcher-gate.plist" ]; echo $?)"
grep -q OLD-GATE "$SH/watcher-gate.sh" && grep -q DRIVER "$SH/factory-gate.sh"
check "shared gate: its scripts are updated" $?
echo "$OUT" | grep -q "updating the shared gate com.shared.watcher-gate in $SH"
check "shared gate: the output says which gate was updated" $?
[ "$(cat "$SH/factory-repo")" = "$T/project" ] && [ ! -e "$SH/factory-engine" ]
check "shared gate: factory-repo and factory-engine are the first project's, not rewritten" $?
grep -qF "<string>com.shared.watcher-gate</string>" "$LA/com.shared.watcher-gate.plist" \
  && grep -A1 FACTORY_LOG_DIR "$LA/com.shared.watcher-gate.plist" | grep -qF "<string>$HOME/Library/Logs/bullet-farm-watcher</string>" \
  && grep -A1 FACTORY_REPO "$LA/com.shared.watcher-gate.plist" | grep -qF "<string>$T/project</string>" \
  && grep -A1 StartInterval "$LA/com.shared.watcher-gate.plist" | grep -qF "<integer>77</integer>" \
  && grep -A1 FACTORY_ENV_PREFIX "$LA/com.shared.watcher-gate.plist" | grep -qF "<string>FIRST</string>"
check "shared gate: label, log folder and first-project settings are kept" $?
[ "$(cat "$FACTORY_OWNER_FILE")" = "$SH" ]
check "shared gate: the owner is the shared gate's folder" $?
OUT=$("$T/eng/scripts/install-watcher-gate.sh" --from-working-tree --project "$T/repo" 2>&1); RC=$?
check "shared gate: --project updates the same gate" "$([ $RC -eq 0 ] && [ "$(gates)" = 1 ]; echo $?)"

# a shared gate that does not list this project: nothing changes, and the error says what to do
fresh; rm -rf "$SH"
mkgate com.shared.watcher-gate "$SH" "$T/project"
printf 'projects:\n  - slug: first\n    repo: %s\n' "$T/project" > "$SH/projects.yaml"
BEFORE=$(cat "$LA/com.shared.watcher-gate.plist" "$SH/watcher-gate.sh" | shasum)
OUT=$("$INSTALL" --from-working-tree 2>&1); RC=$?
check "unlisted project: exits with an error" "$([ $RC -eq 2 ]; echo $?)"
echo "$OUT" | grep -q "does not list this project" && echo "$OUT" | grep -q "factory init --project $T/repo --factory-dir $SH"
check "unlisted project: the error says how to add the project" $?
[ "$BEFORE" = "$(cat "$LA/com.shared.watcher-gate.plist" "$SH/watcher-gate.sh" | shasum)" ] && [ "$(gates)" = 1 ] && [ ! -e "$FACTORY_OWNER_FILE" ]
check "unlisted project: nothing changed" $?

# an idle second gate is removed with its scripts; state and logs are kept
fresh; rm -rf "$SH" "$T/extra"
mkgate com.shared.watcher-gate "$SH" "$T/project"
printf 'projects:\n  - slug: acme\n    repo: %s\n' "$T/repo" > "$SH/projects.yaml"
mkgate com.extra.watcher-gate "$T/extra" "$T/other-project"
mkdir -p "$T/extra/projects/x"; echo keep > "$T/extra/projects/x/state"; echo keep > "$T/extra/runs.jsonl"
: > "$T/launchctl.log"
OUT=$("$INSTALL" --from-working-tree 2>&1); RC=$?
check "extra gate: the install succeeds" $RC
check "extra gate: its job is removed, the shared one stays" "$([ ! -e "$LA/com.extra.watcher-gate.plist" ] && [ -f "$LA/com.shared.watcher-gate.plist" ] && [ "$(gates)" = 1 ]; echo $?)"
check "extra gate: its installed scripts are removed" "$([ ! -e "$T/extra/factory-gate.sh" ] && [ ! -e "$T/extra/watcher-gate.sh" ] && [ ! -e "$T/extra/factory-repo" ]; echo $?)"
check "extra gate: its state and logs are kept" "$([ -f "$T/extra/projects/x/state" ] && [ -f "$T/extra/runs.jsonl" ]; echo $?)"
grep -q "bootout .*com.extra.watcher-gate" "$T/launchctl.log"
check "extra gate: it is unloaded from launchd" $?
echo "$OUT" | grep -q "Removed the extra gate job com.extra.watcher-gate"
check "extra gate: the output says it was removed" $?

# a second gate with a live run blocks the install
mkgate com.extra.watcher-gate "$T/extra" "$T/other-project"
mkdir -p "$T/extra/watcher.lock"; printf '%s\t1\t1\n' "$$" > "$T/extra/watcher.lock/info"; echo "$T/logs/run-live-1.log" > "$T/extra/watcher.lock/log"
echo 'echo STALE' > "$SH/watcher-gate.sh"
OUT=$("$INSTALL" --from-working-tree 2>&1); RC=$?
check "live extra gate: the install is refused" "$([ $RC -eq 1 ]; echo $?)"
echo "$OUT" | grep -q "run-live-1.log" && echo "$OUT" | grep -qi "wait"
check "live extra gate: it says which run to wait for" $?
check "live extra gate: nothing changed" "$([ -f "$LA/com.extra.watcher-gate.plist" ] && [ -f "$T/extra/factory-gate.sh" ] && grep -q STALE "$SH/watcher-gate.sh"; echo $?)"
rm -rf "$T/extra/watcher.lock"

# --uninstall does not remove a shared gate that serves other projects unless asked
printf 'projects:\n  - slug: acme\n    repo: %s\n  - slug: first\n    repo: %s\n' "$T/repo" "$T/project" > "$SH/projects.yaml"
rm -f "$LA/com.extra.watcher-gate.plist"; record_ok=$(printf '%s\n' "$SH" > "$FACTORY_OWNER_FILE")
# --uninstall refuses while the gate has a live run, with and without --remove-shared-gate, and removes nothing
mkdir -p "$SH/watcher.lock"; printf '%s\t1\t1\n' "$$" > "$SH/watcher.lock/info"; echo "$T/logs/run-live-2.log" > "$SH/watcher.lock/log"
for flag in "" "--remove-shared-gate"; do
  OUT=$("$INSTALL" --uninstall $flag 2>&1); RC=$?
  check "--uninstall ${flag:-alone} with a live run: refused, naming the run" "$([ $RC -eq 1 ] && echo "$OUT" | grep -q 'run-live-2.log'; echo $?)"
  check "--uninstall ${flag:-alone} with a live run: nothing was removed" "$([ -f "$LA/com.shared.watcher-gate.plist" ] && [ -f "$SH/factory-gate.sh" ] && [ -f "$SH/watcher-gate.sh" ] && [ "$(cat "$FACTORY_OWNER_FILE")" = "$SH" ]; echo $?)"
done
rm -rf "$SH/watcher.lock"
OUT=$("$INSTALL" --uninstall 2>&1); RC=$?
check "--uninstall: refused while the gate serves other projects" "$([ $RC -eq 1 ] && [ -f "$LA/com.shared.watcher-gate.plist" ] && [ -f "$SH/factory-gate.sh" ]; echo $?)"
echo "$OUT" | grep -q "delete its entry from $SH/projects.yaml" && echo "$OUT" | grep -q -- "--remove-shared-gate"
check "--uninstall: says how to remove one project, and how to remove the gate" $?
OUT=$("$INSTALL" --uninstall --remove-shared-gate 2>&1); RC=$?
check "--uninstall --remove-shared-gate: removes the shared gate" "$([ $RC -eq 0 ] && [ "$(gates)" = 0 ] && [ ! -e "$SH/factory-gate.sh" ] && [ -f "$SH/projects.yaml" ] && [ ! -e "$FACTORY_OWNER_FILE" ]; echo $?)"

# an old gate (no registry) for this project is updated in place and gets a registry
fresh; rm -rf "$SH"
mkgate com.shared.watcher-gate "$SH" "$T/repo"
OUT=$("$INSTALL" --from-working-tree 2>&1); RC=$?
check "old gate for this project: updated in place, now with a registry" "$([ $RC -eq 0 ] && [ "$(gates)" = 1 ] && [ "$(yq '.projects[0].repo' "$SH/projects.yaml")" = "$T/repo" ]; echo $?)"

# an old gate whose state folder is apart from its scripts is updated, and its state folder is kept in the registry
fresh; rm -rf "$SH" "$T/sep-state"; mkdir -p "$T/sep-state"
mkgate com.shared.watcher-gate "$SH" "$T/repo"
sed -i.bak "s|<string>$SH</string>\$|<string>$T/sep-state</string>|" "$LA/com.shared.watcher-gate.plist"; rm -f "$LA/com.shared.watcher-gate.plist.bak"
grep -A1 FACTORY_STATE_DIR "$LA/com.shared.watcher-gate.plist" | grep -qF "$T/sep-state"
check "separate state folder: the setup has a state folder apart from the scripts" $?
OUT=$("$INSTALL" --from-working-tree 2>&1); RC=$?
check "separate state folder: the installer updates the gate" "$([ $RC -eq 0 ] && [ "$(gates)" = 1 ] && grep -q OLD-GATE "$SH/watcher-gate.sh"; echo $?)"
check "separate state folder: the registry keeps the state folder" "$([ "$(yq '.projects[0].state_dir' "$SH/projects.yaml")" = "$T/sep-state" ]; echo $?)"

# a recorded owner folder that no longer exists owns nothing: the gate runs
G3="$T/gone-owner-gate"; rm -rf "$G3" "$T/gone-owner"; mkdir -p "$G3"
cp "$SCRIPTS/factory-gate.sh" "$G3/factory-gate.sh"
printf 'projects:\n  - slug: p3\n    repo: %s\n' "$T/repo" > "$G3/projects.yaml"
printf '#!/bin/bash\necho "ran $*" >> "%s/worker3.log"\n' "$T" > "$G3/watcher-gate.sh"
rm -f "$T/worker3.log"; mkdir -p "$T/g3logs"
printf '%s\n' "$T/gone-owner" > "$FACTORY_OWNER_FILE"
env -u FACTORY_REGISTRY FACTORY_LOG_DIR="$T/g3logs" /bin/bash "$G3/factory-gate.sh"
check "owner folder gone: the gate runs" "$([ -f "$T/worker3.log" ]; echo $?)"
rm -rf "$G3" "$T/worker3.log"

# a gate running from a folder that does not own the gate starts nothing; --dry-run still works
G2="$T/other-gate"; rm -rf "$G2"; mkdir -p "$G2"
cp "$SCRIPTS/factory-gate.sh" "$G2/factory-gate.sh"
printf 'projects:\n  - slug: p2\n    repo: %s\n' "$T/repo" > "$G2/projects.yaml"
printf '#!/bin/bash\necho "ran $*" >> "%s/worker.log"\n' "$T" > "$G2/watcher-gate.sh"
rm -f "$T/worker.log"; mkdir -p "$T/g2logs"
printf '%s\n' "$SH" > "$FACTORY_OWNER_FILE"
env -u FACTORY_REGISTRY FACTORY_LOG_DIR="$T/g2logs" /bin/bash "$G2/factory-gate.sh"; RC=$?
env -u FACTORY_REGISTRY FACTORY_LOG_DIR="$T/g2logs" /bin/bash "$G2/factory-gate.sh"
check "not the owner: no run is started" "$([ $RC -eq 0 ] && [ ! -e "$T/worker.log" ]; echo $?)"
SHLOG="$HOME/Library/Logs/bullet-farm-watcher"
[ "$(grep -c 'not the gate for this Mac' "$SHLOG/gate.log")" = 1 ]
check "not the owner: it logs why once, in the shared log folder" $?
[ ! -e "$T/g2logs/gate.log" ]
check "not the owner: nothing goes to the project's log folder" $?
printf 'global:\n  log_dir: %s\nprojects: []\n' "$T/reg-logs" > "$SH/projects.yaml"
rm -f "$SHLOG/not-owner-seen"
env -u FACTORY_REGISTRY FACTORY_LOG_DIR="$T/g2logs" /bin/bash "$G2/factory-gate.sh"
grep -q 'not the gate for this Mac' "$T/reg-logs/gate.log"
check "not the owner: the owner's registry global.log_dir is the shared log folder" $?
rm -f "$SH/projects.yaml"
env -u FACTORY_REGISTRY FACTORY_LOG_DIR="$T/g2logs" /bin/bash "$G2/factory-gate.sh" --dry-run >/dev/null
grep -q "ran --dry-run" "$T/worker.log"
check "not the owner: --dry-run still works" $?
rm -f "$T/worker.log"; printf '%s\n' "$G2" > "$FACTORY_OWNER_FILE"
env -u FACTORY_REGISTRY FACTORY_LOG_DIR="$T/g2logs" /bin/bash "$G2/factory-gate.sh"
grep -q "ran" "$T/worker.log"
check "the owner runs as before" $?

test_safety_check

# ---- the dashboard (BUL-23): installed with the gate unless the registry's global: block turns it off ----
fresh; rm -rf "$STATE"; : > "$T/dashboard.log"
OUT=$("$INSTALL" --from-working-tree 2>&1); RC=$?
check "dashboard: the gate install runs the dashboard installer for the factory dir" "$([ $RC -eq 0 ] && grep -qxF -- "--factory-dir $STATE --from-working-tree" "$T/dashboard.log"; echo $?)"
fresh; rm -rf "$STATE"; mkdir -p "$STATE"; : > "$T/dashboard.log"
printf 'projects: []\nglobal:\n  dashboard:\n    enabled: false\n' > "$STATE/projects.yaml"
OUT=$("$INSTALL" --from-working-tree 2>&1); RC=$?
check "dashboard: enabled false in the registry's global block: not installed, and says so" "$([ $RC -eq 0 ] && [ ! -s "$T/dashboard.log" ] && echo "$OUT" | grep -q 'Dashboard: not installed'; echo $?)"
check "dashboard: that install kept the registry's global block" "$([ "$(yq '.global.dashboard.enabled' "$STATE/projects.yaml")" = false ]; echo $?)"
fresh; rm -rf "$STATE"; : > "$T/dashboard.log"
printf '#!/bin/bash\necho "port taken" >&2\nexit 1\n' > "$T/repo/scripts/install-dashboard.sh"
OUT=$("$INSTALL" --from-working-tree 2>&1); RC=$?
check "dashboard: a dashboard that cannot be installed is reported and fails the install" "$([ $RC -eq 1 ] && echo "$OUT" | grep -q 'port taken' && echo "$OUT" | grep -q 'The dashboard was not installed'; echo $?)"
printf "$DASHSTUB" > "$T/repo/scripts/install-dashboard.sh"
fresh; rm -rf "$STATE"; "$INSTALL" --from-working-tree >/dev/null 2>&1; : > "$T/dashboard.log"
"$INSTALL" --uninstall >/dev/null 2>&1
check "dashboard: removing the last gate removes the dashboard job too" "$(grep -qxF -- '--uninstall' "$T/dashboard.log"; echo $?)"
exit $((FAILS > 0))
