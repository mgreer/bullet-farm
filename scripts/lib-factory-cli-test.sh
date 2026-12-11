# Shared setup for the factory init and doctor tests (scripts/test-factory-*.sh). Source it; do not run it.
# A clean temp HOME, a throwaway project repo, and stubs for curl, security, launchctl, gh, claude, lsof, uv, node and npm:
# it never touches the real Keychain, launchd, Linear, GitHub or the live state directory.
#
# Each test file starts with:   . "$(dirname "$0")/lib-factory-cli-test.sh"
# and ends with:                finish_tests
# The files that need a installed project call init_demo (the same first `factory init` the init test checks) and then
# engine_clone; they run on their own.
set -uo pipefail
for _v in $(compgen -e | grep '^FACTORY_' || true); do unset "$_v"; done

SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
FACTORY="$SCRIPTS/../factory/bin/factory"
T=$(mktemp -d "${TMPDIR:-/tmp}/factory-cli-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
T="$(cd "$T" && pwd -P)"
FAILS=0
check() { if [ "$2" -eq 0 ]; then echo "ok   $1"; else echo "FAIL $1"; FAILS=$((FAILS + 1)); fi; }
has() { grep -qE -- "$2" <<< "$1"; }   # has <text> <regex>
# BUL-81: doctor check 9 fails when the gate's watcher-status.json or the board job's last-run file is older than its limit, and a
# loaded machine can take longer than that between the start of this test and a check that needs a clean doctor run. tick()
# stands in for a gate tick and a board sync run, so those checks do not depend on how long the test has taken.
tick() {
  echo '{}' > "$STATE/watcher-status.json"
  mkdir -p "$STATE/projects/demo"; touch "$STATE/projects/demo/board-sync-last-run" "$STATE/board-sync-last-run"
}
# doctor_clean <name> <regex> [VAR=value...]: a doctor run that must exit 0 with no FAIL line and match <regex>; on failure it prints the FAIL lines.
doctor_clean() {   # DOCTOR_CHECK=<n> runs only check <n>
  local name=$1 re=$2; shift 2
  tick
  OUT=$(env "$@" "$FACTORY" doctor ${DOCTOR_CHECK:+--check "$DOCTOR_CHECK"} --config "${DOCTOR_CFG:-$CFG}" 2>&1); RC=$?
  if [ $RC -eq 0 ] && ! has "$OUT" '^FAIL' && has "$OUT" "$re"; then check "$name" 0
  else check "$name" 1; echo "     doctor exit $RC; its FAIL lines:"; grep -E '^FAIL' <<< "$OUT" | sed 's/^/     /'; fi
}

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
    # RunAtLoad: a loaded job has run once, so its log exists
    lg=$(sed -n '/<key>StandardOutPath<\/key>/{n;s/.*<string>\(.*\)<\/string>.*/\1/p;}' "$3")
    [ -z "$lg" ] || { mkdir -p "$(dirname "$lg")"; touch "$lg"; }
    # the board sync records its run in its state dir (doctor 9 checks that file's age)
    sd=$(sed -n '/<key>FACTORY_STATE_DIR<\/key>/{n;s/.*<string>\(.*\)<\/string>.*/\1/p;}' "$3")
    case "$3" in *board-sync*) [ -z "$sd" ] || { mkdir -p "$sd"; touch "$sd/board-sync-last-run"; } ;; esac ;;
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

# ---- a project repo with an origin ----
git init -q --bare -b main "$T/origin.git"
git init -q -b main "$T/demo"
git -C "$T/demo" remote add origin "$T/origin.git"
printf '.claude/worktrees/\n' > "$T/demo/.gitignore"
git -C "$T/demo" add -A; git -C "$T/demo" commit -q -m init; git -C "$T/demo" push -q origin main
REPO="$T/demo"; CFG="$REPO/factory.yaml"

# fails <n> <description> [doctor args...]: the doctor run must exit 1 and report FAIL on that check. Only check <n> is run.
fails() {  # fails <n> <description> [doctor args...]: the doctor run must exit 1 and report FAIL on that check
  local n=$1 d=$2 out rc; shift 2
  out=$("$FACTORY" doctor --check "$n" "$@" 2>&1); rc=$?
  check "doctor $n fails: $d" "$([ $rc -eq 1 ] && has "$out" "^FAIL +$n "; echo $?)"
  # BUL-73: the same failure has a fix in the text and in --json
  check "doctor $n fails: $d: the text has a fix line" "$(has "$out" "^FAIL +$n " && has "$out" '^ +fix \((run|manual)\): .+'; echo $?)"
  jo=$("$FACTORY" doctor --check "$n" "$@" --json 2>/dev/null)
  check "doctor $n fails: $d: no run fix has a placeholder or a prose comment" "$(jq -e --argjson n "$n" '.[] | select(.number == $n) | (.fix.type != "command") or ((.fix.text | test("<[A-Za-z][^>]*>|  # ")) | not)' <<< "$jo" >/dev/null; echo $?)"
  check "doctor $n fails: $d: --json gives that check a non-empty fix" "$(jq -e --argjson n "$n" '.[] | select(.number == $n) | .result == "fail" and (.fix.type | IN("command","manual")) and (.fix.text | length) > 0 and (.fix.docs | length) > 0' <<< "$jo" >/dev/null; echo $?)"
}
variant() {  # variant <name> <yq expression>: a copy of the config with one change, in the project dir
  cp "$CFG" "$T/$1.yaml"; yq -i "$2" "$T/$1.yaml"
}
SMALL="$T/small-tmp"; mkdir -p "$SMALL"
STATE="$HOME/Library/Application Support/bullet-farm"
REG="$STATE/projects.yaml"

# init_demo: the first init of the demo project on a clean HOME, as the init test checks it. The outputs are kept for the
# init test: OUT1/RC1 (no --yes, no terminal), NOCREATE1 (0 when nothing was created), OUT2/RC2 (--yes without the personal
# key), NOCREATE2, OUT3/RC3 (--yes).
init_demo() {
  DASHPORT=$((30000 + RANDOM % 10000))
  mkdir -p "$HOME/Library/Application Support/bullet-farm"
  printf 'projects: []\nglobal:\n  dashboard:\n    port: %s\n' "$DASHPORT" > "$HOME/Library/Application Support/bullet-farm/projects.yaml"
  OUT1=$("$FACTORY" init --project "$REPO" --from-working-tree --config "$CFG" --name Demo --slug demo --team-key DMO --owner "Pat Doe" --github owner/demo < /dev/null 2>&1); RC1=$?
  ! grep -q 'Needs action' "$STUB/states"; NOCREATE1=$?
  OUT2=$(STUB_NOKEY="demo-linear" "$FACTORY" init --project "$REPO" --from-working-tree --yes 2>&1); RC2=$?
  ! grep -q 'Needs action' "$STUB/states"; NOCREATE2=$?
  OUT3=$("$FACTORY" init --project "$REPO" --from-working-tree --yes 2>&1); RC3=$?
}
# engine_clone: a throwaway engine clone with the scripts, pushed to its own origin/main; doctor compares the installed scripts with it.
engine_clone() {
  git init -q --bare -b main "$T/engine-origin.git"
  git init -q -b main "$T/engine"; git -C "$T/engine" remote add origin "$T/engine-origin.git"
  mkdir -p "$T/engine/scripts"; cp "$SCRIPTS"/*.sh "$SCRIPTS"/*.jq "$T/engine/scripts/"
  git -C "$T/engine" add -A; git -C "$T/engine" commit -q -m engine; git -C "$T/engine" push -q origin main
  export FACTORY_ENGINE="$T/engine"
}
# demo_ready: init_demo, engine_clone and a fresh gate tick; stops the file when the init failed.
demo_ready() {
  init_demo; engine_clone; tick
  [ $RC3 -eq 0 ] || { echo "init failed ($RC3):"; echo "$OUT3" | sed 's/^/     /'; FAILS=$((FAILS + 1)); }
}
finish_tests() {
  test_safety_check
  echo
  if [ $FAILS -eq 0 ]; then echo "All tests passed"; else echo "$FAILS test(s) failed"; exit 1; fi
}
