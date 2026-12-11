#!/bin/bash
# Tests for `factory upgrade` (scripts/factory-upgrade.sh), the config migrations (migrations/) and the doctor check that fails
# while one is pending. A clean temp HOME, a throwaway engine clone with its own origin, three project repos, and stubs for
# curl, security, launchctl, gh, claude, lsof, node and npm: it never touches the real Keychain, launchd, Linear, GitHub or the
# live state directory. The installs run from the clone's origin/main (not the working tree), as a real upgrade does.
#
#   scripts/test-factory-upgrade.sh
set -uo pipefail
for _v in $(compgen -e | grep '^FACTORY_' || true); do unset "$_v"; done

SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
FACTORY="$SCRIPTS/../factory/bin/factory"
T=$(mktemp -d "${TMPDIR:-/tmp}/factory-upgrade-test.XXXXXX")
trap '[ -n "${KEEP_TEST_DIR:-}" ] || rm -rf "$T"' EXIT   # KEEP_TEST_DIR=1 keeps the temp dir to look at after a failure
T="$(cd "$T" && pwd -P)"
FAILS=0
check() { if [ "$2" -eq 0 ]; then echo "ok   $1"; else echo "FAIL $1"; FAILS=$((FAILS + 1)); fi; }
has() { grep -qE -- "$2" <<< "$1"; }   # has <text> <regex>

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
printf '#!/bin/sh\necho "1.2.3 (Claude Code)"\n' > "$HOME/.local/bin/claude"
# The dashboard page is built with Node 24 and npm; stub both so the test does not depend on the host's Node (or the network).
cat > "$T/bin/node" <<'EOF'
#!/bin/sh
[ "$1" = "--version" ] && { echo "v${STUB_NODE_MAJOR:-24}.1.0"; exit 0; }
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
printf '{"claudeAiMcpEverConnected":["claude.ai Linear"]}\n' > "$HOME/.claude.json"   # doctor 13 reads it
reset_tracker() {
  printf '%s\n' Spec "Ready to implement" "In Progress" "In Review" Ready Done > "$STUB/states"   # "Needs action" is missing
  printf '%s\n' watcher queued needs-human agent-question parallel-safe agent:implementer agent:reviewer agent:verifier > "$STUB/labels"   # agent:upkeep is missing
}
reset_tracker

# ---- a throwaway engine clone with its own origin: the repo as it is now (version 1) ----
ROOT="$(cd "$SCRIPTS/.." && pwd)"
git init -q --bare -b main "$T/engine-origin.git"
mkdir -p "$T/engine"
rsync -a --exclude .git --exclude node_modules --exclude dist --exclude '.claude/worktrees' --exclude docs "$ROOT/" "$T/engine/"
rm -rf "$T/engine/migrations"; mkdir -p "$T/engine/migrations"
git -C "$T/engine" init -q -b main; git -C "$T/engine" remote add origin "$T/engine-origin.git"
git -C "$T/engine" add -A; git -C "$T/engine" commit -q -m v1; git -C "$T/engine" push -q origin main
git -C "$T/engine" fetch -q origin; git -C "$T/engine" branch -q --set-upstream-to=origin/main main
ENG="$T/engine"; FACTORY="$ENG/factory/bin/factory"
export FACTORY_ENGINE="$ENG"

# ---- two projects, set up with `factory init` (version 1) ----
mkproject() {  # mkproject <name>
  git init -q --bare -b main "$T/$1-origin.git"; git init -q -b main "$T/$1"
  git -C "$T/$1" remote add origin "$T/$1-origin.git"
  printf '.claude/worktrees/\nfactory.yaml\n' > "$T/$1/.gitignore"
  git -C "$T/$1" add -A; git -C "$T/$1" commit -q -m init; git -C "$T/$1" push -q origin main
}
FD="$HOME/Library/Application Support/bullet-farm"
mkdir -p "$FD"
# A real gate rewrites watcher-status.json every tick. This test can outlast the doctor's stale limit (300 s) on a slow
# machine, so every factory call below goes through a wrapper that refreshes the file first (when the test made one).
REAL_FACTORY="$FACTORY"; FACTORY="$T/bin/factory-fresh"
printf '#!/bin/bash\n[ ! -f "%s/watcher-status.json" ] || touch "%s/watcher-status.json"\nexec "%s" "$@"\n' "$FD" "$FD" "$REAL_FACTORY" > "$FACTORY"
chmod +x "$FACTORY"
printf 'projects: []\nglobal:\n  dashboard:\n    port: %s\n' "$((30000 + RANDOM % 10000))" > "$FD/projects.yaml"
mkproject demo1; mkproject demo2
for n in 1 2; do
  OUT=$("$FACTORY" init --project "$T/demo$n" --from-working-tree --yes --name "Demo $n" --slug "demo$n" --team-key "DM$n" --owner "Pat Doe" --github "owner/demo$n" < /dev/null 2>&1); RC=$?
  check "setup: init demo$n" $RC; [ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'
done
echo '{}' > "$FD/watcher-status.json"
C1="$T/demo1/factory.yaml"; C2="$T/demo2/factory.yaml"
OUT=$("$FACTORY" doctor --config "$C1" --factory-dir "$FD" 2>&1)
check "setup: init from the working tree leaves only check 12 (the page built from a tree) failing" "$([ "$(grep -c '^FAIL' <<< "$OUT")" = 1 ] && has "$OUT" 'FAIL 12 dashboard'; echo $?)"

# ---- version 2, pushed from another clone: a hook, a sync script, and four migrations ----
git clone -q "$T/engine-origin.git" "$T/engine2"
cd "$T/engine2" || exit 1
printf '\n# hook version 2\n' >> .claude/hooks/block-main-push.sh
printf '\n# sync version 2\n' >> scripts/sync-board.sh
mkdir -p migrations
cat > migrations/0001-add-marker.sh <<'EOF'
#!/bin/bash
# scope: project-config
# Test migration: adds a marker comment to factory.yaml (safe to run twice).
grep -q '^# migrated 0001' "$MIGRATE_CONFIG" || printf '# migrated 0001\n' >> "$MIGRATE_CONFIG"
EOF
cat > migrations/0002-fails-for-one.sh <<'EOF'
#!/bin/bash
# scope: project-config
# Test migration: changes the file, then fails for the project named in MIG_FAIL_SLUG.
printf '# half-done 0002\n' >> "$MIGRATE_CONFIG"
[ "${MIG_FAIL_SLUG:-}" != "$MIGRATE_SLUG" ] || { echo "cannot migrate $MIGRATE_SLUG"; exit 1; }
sed -i '' 's/^# half-done 0002$/# migrated 0002/' "$MIGRATE_CONFIG"
EOF
cat > migrations/0003-registry-marker.sh <<'EOF'
#!/bin/bash
# scope: registry
grep -q '^# migrated 0003' "$MIGRATE_REGISTRY" || printf '# migrated 0003\n' >> "$MIGRATE_REGISTRY"
EOF
git add -A; git commit -q -m v2; git push -q origin main
cd "$T" || exit 1

snapshot() { { find "$HOME" "$T/demo1" "$T/demo2" -path '*/.git' -prune -o -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256; cat "$STUB/states" "$STUB/labels"; } 2>/dev/null; }
LOG_LINES() { wc -l < "$STUB/launchctl.log"; }
state_dirs_ok() { true; }

# ---- a clone that is behind origin/main changes nothing and prints the pull command ----
BEFORE=$(snapshot); BL=$(LOG_LINES)
OUT=$("$FACTORY" upgrade 2>&1); RC=$?
check "behind: exits non-zero" "$([ $RC -ne 0 ]; echo $?)"
check "behind: prints the pull command" "$(has "$OUT" 'git -C .*engine.* pull --ff-only'; echo $?)"
check "behind: nothing changed, no job touched" "$([ "$BEFORE" = "$(snapshot)" ] && [ "$BL" = "$(LOG_LINES)" ]; echo $?)"
check "behind: it names --pull" "$(has "$OUT" '\-\-pull'; echo $?)"
git -C "$ENG" pull -q --ff-only

# ---- the doctor fails while a migration is pending, and prints the upgrade command ----
OUT=$("$FACTORY" doctor --config "$C1" --factory-dir "$FD" 2>&1)
check "doctor 3: fails with a pending migration and prints the upgrade command" "$(has "$OUT" 'FAIL +3 config: pending migration' && has "$OUT" 'factory.* upgrade'; echo $?)"

# ---- --dry-run writes no file and loads or unloads no job ----
BEFORE=$(snapshot); BL=$(LOG_LINES)
OUT=$("$FACTORY" upgrade --dry-run 2>&1); RC=$?
check "dry run: exits 0" $RC; [ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'
check "dry run: lists the migrations" "$(has "$OUT" 'would run 0001-add-marker for demo1' && has "$OUT" 'would run 0003-registry-marker for @mac'; echo $?)"
check "dry run: lists the installs" "$(has "$OUT" 'would run: .*install-watcher-gate.sh' && has "$OUT" 'would run: .*install-board-sync.sh'; echo $?)"
check "dry run: no file written, no job loaded or unloaded" "$([ "$BEFORE" = "$(snapshot)" ] && [ "$BL" = "$(LOG_LINES)" ] && [ ! -e "$FD/migrations-applied" ]; echo $?)"

# ---- a live run is not interrupted ----
sleep 60 & LIVE=$!
mkdir -p "$FD/watcher.lock"; printf '%s\t2026\n' "$LIVE" > "$FD/watcher.lock/info"; echo "$T/run.log" > "$FD/watcher.lock/log"
BEFORE=$(snapshot); BL=$(LOG_LINES)
OUT=$("$FACTORY" upgrade 2>&1); RC=$?
check "live run: upgrade exits non-zero, says a run is live and to try again" "$([ $RC -ne 0 ] && has "$OUT" 'run is live' && has "$OUT" 'run this again'; echo $?)"
check "live run: nothing changed" "$([ "$BEFORE" = "$(snapshot)" ] && [ "$BL" = "$(LOG_LINES)" ]; echo $?)"
kill "$LIVE" 2>/dev/null; rm -rf "$FD/watcher.lock"

# ---- the real upgrade; migration 0002 fails for demo2 ----
H1_BEFORE=$(shasum "$T/demo1/.claude/hooks/block-main-push.sh" | cut -c1-40)
C2_BEFORE=$(shasum "$C2" | cut -c1-40)
# demo2 customises a hook after init; its project steps are skipped in this run (0002 fails), so the hook is looked at in the next
printf '\n# my own change\n' >> "$T/demo2/.claude/hooks/block-main-push.sh"
OUT=$(MIG_FAIL_SLUG=demo2 "$FACTORY" upgrade 2>&1); RC=$?
echo "$OUT" > "$T/upgrade1.out"
check "upgrade 1: exits non-zero because a migration failed" "$([ $RC -ne 0 ]; echo $?)"
check "upgrade 1: demo1 ran 0001 and 0002, demo2 ran 0001; the Mac ran 0003; recorded in order" "$([ "$(cat "$FD/migrations-applied")" = "$(printf '0001-add-marker demo1\n0001-add-marker demo2\n0002-fails-for-one demo1\n0003-registry-marker @mac')" ]; echo $?)"
[ "$(cat "$FD/migrations-applied")" = "$(printf '0001-add-marker demo1\n0001-add-marker demo2\n0002-fails-for-one demo1\n0003-registry-marker @mac')" ] || sed 's/^/     /' "$FD/migrations-applied"
check "upgrade 1: the failed migration's file was restored (no half-done line), 0001 stayed" "$(! grep -q 'half-done' "$C2" && grep -q '^# migrated 0001' "$C2" && grep -q '^# migrated 0002' "$C1"; echo $?)"
check "upgrade 1: the output shows the diff and says it failed and stays pending" "$(has "$OUT" '^ +\+# migrated 0001' && has "$OUT" 'migration 0002-fails-for-one for demo2 failed' && has "$OUT" 'stays pending'; echo $?)"
check "upgrade 1: comments and blank lines of factory.yaml are kept" "$(grep -q '^# factory.yaml for Demo 1' "$C1" && [ "$(grep -c '^$' "$C1")" = "$(grep -c '^$' "$T/demo1/factory.yaml")" ] && grep -q '^$' "$C1"; echo $?)"
check "upgrade 1: demo2's later steps were skipped, demo1 carried on" "$(has "$OUT" 'demo2: install, update and doctor steps' && has "$OUT" '\-\- demo1' && has "$OUT" 'demo1 doctor: all checks passed'; echo $?)"
check "upgrade 1: demo1's old unchanged hook was updated" "$(grep -q 'hook version 2' "$T/demo1/.claude/hooks/block-main-push.sh" && [ "$H1_BEFORE" != "$(shasum "$T/demo1/.claude/hooks/block-main-push.sh" | cut -c1-40)" ]; echo $?)"
check "upgrade 1: the installed board sync script is the new one, installed from origin/main" "$(grep -q 'sync version 2' "$FD/sync-board.sh" && grep -q '^sync-board.sh origin' "$FD/installed-from"; echo $?)"
check "upgrade 1: the dashboard page was built from origin/main" "$([ "$(cut -d' ' -f2 "$FD/dashboard/build-source")" = origin ] && [ -f "$FD/dashboard/dist/index.html" ]; echo $?)"
check "upgrade 1: the summary is printed" "$(has "$OUT" '^== Summary' && has "$OUT" '^Failed:' ; echo $?)"

# ---- the second upgrade: demo2 catches up; a customised hook is left alone with its diff ----
OUT=$("$FACTORY" upgrade 2>&1); RC=$?
echo "$OUT" > "$T/upgrade2.out"
check "upgrade 2: exits 0" $RC; [ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'
check "upgrade 2: 0002 ran for demo2 and is recorded; nothing else is pending" "$([ "$(wc -l < "$FD/migrations-applied" | tr -d ' ')" = 5 ] && grep -qx '0002-fails-for-one demo2' "$FD/migrations-applied"; echo $?)"
check "upgrade 2: a customised hook is left alone, with its diff shown" "$(grep -q 'my own change' "$T/demo2/.claude/hooks/block-main-push.sh" && has "$OUT" 'customised' && has "$OUT" '^ +\+# my own change|^ +-# my own change'; echo $?)"
check "upgrade 2: the customised hook is on the to-do list" "$(has "$OUT" 'Left to do by hand' && has "$OUT" 'block-main-push.sh is customised'; echo $?)"
check "upgrade 2: the doctor passed for both projects" "$(has "$OUT" 'demo1 doctor: all checks passed' && has "$OUT" 'demo2 doctor: all checks passed'; echo $?)"
OUT=$("$FACTORY" doctor --config "$C2" --factory-dir "$FD" 2>&1)
check "doctor: no migration pending after the upgrade" "$(has "$OUT" 'ok +3 config'; echo $?)"

# ---- a third run changes nothing ----
BEFORE=$(snapshot)
OUT=$("$FACTORY" upgrade 2>&1); RC=$?
echo "$OUT" > "$T/upgrade3.out"
check "upgrade 3: exits 0" $RC; [ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'
check "upgrade 3: no file, config or tracker item changed" "$([ "$BEFORE" = "$(snapshot)" ]; echo $?)"
check "upgrade 3: it reports everything as current and changes nothing" "$(has "$OUT" '^Already current' && ! has "$OUT" '^Changed:'; echo $?)"
check "upgrade 3: no migration ran" "$(has "$OUT" 'no migrations pending'; echo $?)"

# ---- an installed notes sync (a job the engine no longer has) is unloaded and deleted; a second run changes nothing ----
NP=com.demo1
printf '<plist><dict><array><string>/bin/bash</string><string>%s/sync-notes.sh</string></array></dict></plist>\n' "$FD" > "$HOME/Library/LaunchAgents/$NP.notes-sync.plist"
echo "# old notes sync" > "$FD/sync-notes.sh"; touch "$STUB/loaded/$NP.notes-sync"
OUT=$("$FACTORY" upgrade --dry-run 2>&1)
check "notes sync: a dry run says what it would delete and deletes nothing" "$(has "$OUT" 'would unload and delete' && [ -f "$HOME/Library/LaunchAgents/$NP.notes-sync.plist" ] && [ -f "$FD/sync-notes.sh" ]; echo $?)"
OUT=$("$FACTORY" upgrade 2>&1); RC=$?
check "notes sync: upgrade exits 0" $RC; [ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'
check "notes sync: the job's plist and script are deleted and the job was unloaded" "$([ ! -e "$HOME/Library/LaunchAgents/$NP.notes-sync.plist" ] && [ ! -e "$FD/sync-notes.sh" ] && grep -q "bootout .*$NP.notes-sync" "$STUB/launchctl.log"; echo $?)"
check "notes sync: the board sync is untouched" "$([ -f "$HOME/Library/LaunchAgents/$NP.board-sync.plist" ] && [ -f "$FD/sync-board.sh" ]; echo $?)"
BEFORE=$(snapshot); BL=$(LOG_LINES)
OUT=$("$FACTORY" upgrade 2>&1); RC=$?
check "notes sync: a second upgrade changes nothing" "$([ $RC -eq 0 ] && [ "$BEFORE" = "$(snapshot)" ] && ! has "$OUT" 'removed the notes sync'; echo $?)"

# ---- missing tracker items: listed, created only with --yes ----
printf '%s\n' Spec "Ready to implement" "In Progress" "In Review" Ready Done > "$STUB/states"
OUT=$("$FACTORY" upgrade < /dev/null 2>&1); RC=$?
check "tracker: missing status is listed and not created without --yes" "$(has "$OUT" 'status: Needs action' && ! grep -q 'Needs action' "$STUB/states"; echo $?)"
check "tracker: the doctor fails for it, so the exit code is non-zero" "$([ $RC -ne 0 ]; echo $?)"
OUT=$("$FACTORY" upgrade --yes < /dev/null 2>&1); RC=$?
check "tracker: --yes creates it and the upgrade passes" "$([ $RC -eq 0 ] && grep -qx 'Needs action' "$STUB/states"; echo $?)"

# ---- --pull, and a migration on a tracked factory.yaml ----
cd "$T/engine2" || exit 1
cat > migrations/0004-tracked.sh <<'EOF'
#!/bin/bash
# scope: project-config
grep -q '^# migrated 0004' "$MIGRATE_CONFIG" || printf '# migrated 0004\n' >> "$MIGRATE_CONFIG"
EOF
git add -A; git commit -q -m v3; git push -q origin main
cd "$T" || exit 1
git -C "$T/demo2" add -f factory.yaml; git -C "$T/demo2" commit -q -m "track config"
HEAD2=$(git -C "$T/demo2" rev-parse HEAD)
git -C "$ENG" fetch -q origin   # a dry run does not fetch: the user (or an earlier run) has
OUT=$("$FACTORY" upgrade --dry-run --pull 2>&1)
check "--pull with --dry-run: says it would pull and does not" "$(has "$OUT" 'would run git pull' && [ ! -e "$ENG/migrations/0004-tracked.sh" ]; echo $?)"
OUT=$("$FACTORY" upgrade --pull 2>&1); RC=$?
check "--pull: pulls the clone, then continues and exits 0" "$([ $RC -eq 0 ] && [ -e "$ENG/migrations/0004-tracked.sh" ] && has "$OUT" '0004-tracked'; echo $?)"
[ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'
check "tracked config: the working tree is changed and uncommitted" "$(grep -q '^# migrated 0004' "$C2" && [ -n "$(git -C "$T/demo2" status --porcelain factory.yaml)" ] && [ "$HEAD2" = "$(git -C "$T/demo2" rev-parse HEAD)" ]; echo $?)"
check "tracked config: it says the change must be merged before the gate reads it" "$(has "$OUT" 'tracked in' && has "$OUT" 'merge'; echo $?)"
check "untracked config: demo1's change is not reported as tracked" "$(! has "$OUT" "$C1 is tracked"; echo $?)"

# ---- a new project made with init has nothing pending ----
mkproject demo3
OUT=$("$FACTORY" init --project "$T/demo3" --from-working-tree --yes --name Demo3 --slug demo3 --team-key DM3 --owner "Pat Doe" --github owner/demo3 < /dev/null 2>&1); RC=$?
check "init: a new project is set up" $RC
check "init: a new project has every project migration recorded" "$([ "$(grep -c " demo3$" "$FD/migrations-applied")" = 3 ]; echo $?)"

# ---- a dashboard that cannot be built leaves the installed one working ----
printf '\n// dashboard v4\n' > "$T/engine2/scripts/dashboard/web/.bul47-marker"
git -C "$T/engine2" add -A; git -C "$T/engine2" commit -q -m v4; git -C "$T/engine2" push -q origin main
git -C "$ENG" pull -q --ff-only
OUT=$(STUB_NODE_MAJOR=22 "$FACTORY" upgrade 2>&1); RC=$?
echo "$OUT" > "$T/upgrade-nodash.out"
check "dashboard build fails: upgrade exits non-zero and says so" "$([ $RC -ne 0 ] && has "$OUT" 'could not be built'; echo $?)"
check "dashboard build fails: the installed dashboard is untouched and the other steps ran" "$([ -f "$FD/dashboard/dist/index.html" ] && has "$OUT" 'demo1: board sync' && has "$OUT" 'FAIL 12 dashboard'; echo $?)"
OUT=$("$FACTORY" upgrade 2>&1); RC=$?
check "dashboard build works again: upgrade exits 0" "$RC"
[ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'

# ---- the command's help and the dispatcher ----
OUT=$("$FACTORY" help 2>&1); check "factory help lists upgrade" "$(has "$OUT" 'upgrade'; echo $?)"
OUT=$("$FACTORY" upgrade --nope 2>&1); RC=$?; check "upgrade: an unknown argument exits 2" "$([ $RC -eq 2 ]; echo $?)"

test_safety_check
echo
if [ $FAILS -eq 0 ]; then echo "All tests passed"; else echo "$FAILS test(s) failed"; exit 1; fi
