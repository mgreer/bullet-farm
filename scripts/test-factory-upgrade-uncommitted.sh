#!/bin/bash
# Tests for `factory upgrade` (BUL-54): hook files and settings.json that are not committed are listed, once each, and the
# old push guard entry is replaced in the printed diff. The other upgrade cases are in test-factory-upgrade.sh. A clean temp
# HOME, a throwaway engine clone with its own origin, one project repo, and the same stubs: it never touches the real
# Keychain, launchd, Linear, GitHub or the live state directory.
#
#   scripts/test-factory-upgrade-uncommitted.sh
set -uo pipefail
for _v in $(compgen -e | grep '^FACTORY_' || true); do unset "$_v"; done

SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
FACTORY="$SCRIPTS/../factory/bin/factory"
T=$(mktemp -d "${TMPDIR:-/tmp}/factory-upgrade-uncommitted-test.XXXXXX")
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
printf 'projects: []\nglobal:\n  dashboard:\n    port: %s\n' "$((30000 + RANDOM % 10000))" > "$FD/projects.yaml"
mkproject demo3
OUT=$("$FACTORY" init --project "$T/demo3" --from-working-tree --yes --name Demo3 --slug demo3 --team-key DM3 --owner "Pat Doe" --github owner/demo3 < /dev/null 2>&1); RC=$?
check "setup: init demo3" $RC; [ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'
echo '{}' > "$FD/watcher-status.json"

# ---- BUL-54: hook files and settings.json that are not committed are listed, once each ----
D3="$T/demo3"; todo3() { grep -F -- "$D3: " <<< "$1" | grep -E 'commit'; }
OUT=$("$FACTORY" upgrade --dry-run 2>&1)
check "uncommitted: a dry run lists untracked hook files and settings.json as new files" "$(has "$OUT" "$D3: new file .claude/hooks/block-main-push.sh; add and commit it" && has "$OUT" "$D3: new file .claude/settings.json; add and commit it"; echo $?)"
check "uncommitted: ... each file once" "$([ "$(todo3 "$OUT" | grep -cF 'block-main-push.sh;')" = 1 ] && [ "$(todo3 "$OUT" | grep -cF 'settings.json;')" = 1 ]; echo $?)"
git -C "$D3" add -A .claude; git -C "$D3" commit -q -m hooks
OUT=$("$FACTORY" upgrade 2>&1)
check "uncommitted: committed files are not listed" "$([ -z "$(todo3 "$OUT")" ]; echo $?)"
# stop-run-tests.sh: HEAD has an older version, the working tree (staged) has the engine's: up to date but uncommitted
printf '\n# old\n' >> "$D3/.claude/hooks/stop-run-tests.sh"; git -C "$D3" commit -q -am old
git -C "$D3" checkout -q HEAD~1 -- .claude/hooks/stop-run-tests.sh
git -C "$D3" rm -q --cached .claude/hooks/post-edit-format.sh                  # untracked
git -C "$D3" rm -q --cached .claude/hooks/block-main-push.py; echo '.claude/hooks/block-main-push.py' >> "$D3/.git/info/exclude"   # untracked and ignored
jq '. + {"BUL54": true}' "$D3/.claude/settings.json" > "$T/s54.json"; cp "$T/s54.json" "$D3/.claude/settings.json"   # changed, not staged
OUT=$("$FACTORY" upgrade 2>&1)
check "uncommitted: a staged but uncommitted change is listed as changed" "$(has "$OUT" "$D3: .claude/hooks/stop-run-tests.sh is changed; commit it" 2>/dev/null; echo $?)"
check "uncommitted: ... an unstaged change to settings.json too" "$(has "$OUT" "$D3: .claude/settings.json is changed; commit it"; echo $?)"
check "uncommitted: ... an untracked file is a new file" "$(has "$OUT" "$D3: new file .claude/hooks/post-edit-format.sh; add and commit it"; echo $?)"
check "uncommitted: ... a git-ignored file is not listed" "$(! has "$(todo3 "$OUT")" 'block-main-push\.py; add and commit'; echo $?)"
check "uncommitted: ... no file twice" "$([ -z "$(todo3 "$OUT" | sort | uniq -d)" ] && [ "$(todo3 "$OUT" | wc -l | tr -d ' ')" = 3 ]; echo $?)"
# the old push guard entry is replaced in the printed diff
git -C "$D3" checkout -q -- .claude/settings.json 2>/dev/null; git -C "$D3" reset -q
jq '.hooks.PreToolUse[0].hooks[0].command |= sub("block-main-push\\.sh"; "block-main-push.py")' "$D3/.claude/settings.json" > "$T/s54.json"; cp "$T/s54.json" "$D3/.claude/settings.json"
OUT=$("$FACTORY" upgrade 2>&1)
check "old push guard: the diff replaces the .py command with the .sh one" "$(has "$OUT" '^ +-.*block-main-push\.py' && has "$OUT" '^ +\+.*block-main-push\.sh'; echo $?)"
check "old push guard: the file itself is not changed" "$(grep -q 'block-main-push.py' "$D3/.claude/settings.json"; echo $?)"

test_safety_check
echo
if [ $FAILS -eq 0 ]; then echo "All tests passed"; else echo "$FAILS test(s) failed"; exit 1; fi
