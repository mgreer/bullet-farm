#!/bin/bash
# Tests for releases (scripts/build-release.sh) and release mode: an unpacked archive with no .git and no Node, from which
# `factory init`, `doctor` and `upgrade` work, the installed gate renders its templates without fetching the engine, and an
# upgrade to the next release runs a pending migration and updates the installed scripts. A clean temp HOME and stubs for curl,
# security, launchctl, gh, claude, lsof, node, npm and git (a recording wrapper): it never touches the real Keychain, launchd,
# Linear, GitHub or the live state directory. Needs a commit at HEAD (the release is built with git archive).
#
#   scripts/test-release-mode.sh
set -uo pipefail
for _v in $(compgen -e | grep '^FACTORY_' || true); do unset "$_v"; done

SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPTS/.." && pwd)"
T=$(mktemp -d "${TMPDIR:-/tmp}/release-mode-test.XXXXXX")
trap '[ -n "${KEEP_TEST_DIR:-}" ] || rm -rf "$T"' EXIT
T="$(cd "$T" && pwd -P)"
FAILS=0
check() { if [ "$2" -eq 0 ]; then echo "ok   $1"; else echo "FAIL $1"; FAILS=$((FAILS + 1)); fi; }
has() { grep -qE -- "$2" <<< "$1"; }   # has <text> <regex>

. "$SCRIPTS/lib-test-safety.sh"; test_safety_init "$T"   # throwaway HOME, recording osascript on PATH
mkdir -p "$HOME/.local/bin" "$T/bin" "$T/stub/loaded"
export STUB="$T/stub"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
REAL_GIT="$(command -v git)"; export REAL_GIT

# ---- stubs ----
cat > "$T/bin/security" <<'EOF'
#!/bin/bash
svc=""; while [ $# -gt 0 ]; do [ "$1" = -s ] && svc=$2; shift; done
echo "key-for-$svc"
EOF
cat > "$T/bin/launchctl" <<'EOF'
#!/bin/bash
[ "$1" = list ] || echo "$*" >> "$STUB/launchctl.log"
case "$1" in
  bootstrap) touch "$STUB/loaded/$(basename "$3" .plist)"
    lg=$(sed -n '/<key>StandardOutPath<\/key>/{n;s/.*<string>\(.*\)<\/string>.*/\1/p;}' "$3")
    [ -z "$lg" ] || { mkdir -p "$(dirname "$lg")"; touch "$lg"; } ;;
  bootout) rm -f "$STUB/loaded/${2##*/}" ;;
  list) [ -e "$STUB/loaded/$2" ] || exit 113 ;;
esac
exit 0
EOF
cat > "$T/bin/curl" <<'EOF'
#!/bin/bash
case " $* " in *"/api/config"*) exit 0 ;; esac
case " $* " in *" --config - "*) cat > /dev/null ;; *) echo "curl 8.0.0 (stub)"; exit 0 ;; esac
body=""; while [ $# -gt 0 ]; do [ "$1" = --data ] && body=$2; shift; done
q=$(jq -r .query <<< "$body"); n=$(jq -r '.variables.n // empty' <<< "$body")
case "$q" in
  *workflowStateCreate*) echo "$n" >> "$STUB/states"; echo '{"data":{"workflowStateCreate":{"success":true}}}' ;;
  *issueLabelCreate*) echo "$n" >> "$STUB/labels"; echo '{"data":{"issueLabelCreate":{"success":true}}}' ;;
  *"teams("*) echo '{"data":{"teams":{"nodes":[{"id":"team-1"}]}}}' ;;
  *"workflowStates("*) jq -Rn '{data:{workflowStates:{nodes:[inputs|{name:.}]}}}' < "$STUB/states" ;;
  *"issueLabels("*) jq -Rn '{data:{issueLabels:{nodes:[inputs|{name:.}]}}}' < "$STUB/labels" ;;
  *"users("*) echo '{"data":{"users":{"nodes":[{"id":"u1"}]}}}' ;;
  *) echo '{"errors":[{"message":"unexpected query"}]}' ;;
esac
EOF
printf '#!/bin/bash\ncase "$1" in auth) exit 0 ;; api) echo owner/demo; exit 0 ;; esac\nexit 0\n' > "$T/bin/gh"
printf '#!/bin/bash\nexit 0\n' > "$T/bin/lsof"
printf '#!/bin/bash\necho "uv 0.9.9"\nexit 0\n' > "$T/bin/uv"
printf '#!/bin/sh\necho "1.2.3 (Claude Code)"\n' > "$HOME/.local/bin/claude"
# No Node for users: a node or npm that is ever called records it and fails.
printf '#!/bin/sh\necho "$0 $*" >> "%s/node-called"\nexit 1\n' "$T" > "$T/bin/node"
cp "$T/bin/node" "$T/bin/npm"
# git is real, but every call is logged, so the test can show that nothing ran git on the engine folder.
printf '#!/bin/bash\necho "$*" >> "%s/git.log"\nexec "$REAL_GIT" "$@"\n' "$T" > "$T/bin/git"
export FACTORY_DASHBOARD_NODE_DIRS=""
chmod +x "$T/bin/"* "$HOME/.local/bin/claude"
export PATH="$T/bin:$PATH"
printf '{"claudeAiMcpEverConnected":["claude.ai Linear"]}\n' > "$HOME/.claude.json"   # doctor 13 reads it
printf '%s\n' Spec "Ready to implement" "In Progress" "In Review" Ready Done "Needs action" > "$STUB/states"
printf '%s\n' watcher queued needs-human agent-question parallel-safe agent:implementer agent:reviewer agent:verifier agent:upkeep > "$STUB/labels"

# ---- build release 0.1.0 from HEAD, and release 0.2.0 from a copy of HEAD with a migration and changed scripts ----
mkdir -p "$T/dist"; echo '<meta name="doctor-token" content="__DOCTOR_TOKEN__">' > "$T/dist/index.html"
check "build: a tag that does not match VERSION is refused" "$(bash "$SCRIPTS/build-release.sh" --tag v9.9.9 --ref HEAD --out "$T/out" --dist "$T/dist" >/dev/null 2>&1; [ $? -ne 0 ]; echo $?)"
check "build: a tag that is not a version is refused" "$(bash "$SCRIPTS/build-release.sh" --tag release-1 --ref HEAD --out "$T/out" --dist "$T/dist" >/dev/null 2>&1; [ $? -ne 0 ]; echo $?)"
V1="$(head -n 1 "$ROOT/VERSION")"
OUT=$(bash "$SCRIPTS/build-release.sh" --tag "v$V1" --ref HEAD --out "$T/out1" --dist "$T/dist" 2>&1); RC=$?
check "build: v$V1 builds" $RC; [ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'
mkdir -p "$T/unpack1"; tar -x -C "$T/unpack1" -f "$T/out1/bullet-farm-$V1.tar.gz"
REL1="$T/unpack1/bullet-farm-$V1"
check "build: the checksum file matches" "$(cd "$T/out1" && shasum -a 256 -c "bullet-farm-$V1.tar.gz.sha256" >/dev/null 2>&1; echo $?)"
check "build: the archive has the engine, the page, the version and no .git" "$([ -x "$REL1/factory/bin/factory" ] && [ -f "$REL1/scripts/dashboard/dist/index.html" ] && [ "$(head -n 1 "$REL1/VERSION")" = "$V1" ] && grep -q "^version $V1" "$REL1/RELEASE" && [ ! -e "$REL1/.git" ]; echo $?)"
check "build: tests, CI config and the page's source are left out" "$([ ! -e "$REL1/.github" ] && [ ! -e "$REL1/scripts/dashboard/web" ] && ! ls "$REL1"/scripts/test-*.sh >/dev/null 2>&1; echo $?)"

V2=0.2.0
mkdir -p "$T/src2"; git -C "$ROOT" archive HEAD | tar -x -C "$T/src2"
printf '%s\n' "$V2" > "$T/src2/VERSION"
printf '\n# release 2\n' >> "$T/src2/scripts/sync-board.sh"; printf '\n# release 2\n' >> "$T/src2/scripts/watcher-gate.sh"
printf '\n# hook release 2\n' >> "$T/src2/.claude/hooks/block-main-push.sh"
cat > "$T/src2/migrations/9001-release-marker.sh" <<'EOF'
#!/bin/bash
# scope: project-config
# Test migration: adds a marker comment to factory.yaml (safe to run twice).
grep -q '^# migrated 9001' "$MIGRATE_CONFIG" || printf '# migrated 9001\n' >> "$MIGRATE_CONFIG"
EOF
git -C "$T/src2" init -q -b main; git -C "$T/src2" add -A; git -C "$T/src2" commit -q -m v2
OUT=$(bash "$T/src2/scripts/build-release.sh" --tag "v$V2" --ref HEAD --out "$T/out2" --dist "$T/dist" 2>&1); RC=$?
check "build: v$V2 builds" $RC; [ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'
mkdir -p "$T/unpack2"; tar -x -C "$T/unpack2" -f "$T/out2/bullet-farm-$V2.tar.gz"
REL2="$T/unpack2/bullet-farm-$V2"

# ---- a project, and `factory init` from release 1: no .git in the engine, no Node ----
git init -q --bare -b main "$T/demo-origin.git"; git init -q -b main "$T/demo"
git -C "$T/demo" remote add origin "$T/demo-origin.git"
printf '.claude/worktrees/\nfactory.yaml\n' > "$T/demo/.gitignore"
git -C "$T/demo" add -A; git -C "$T/demo" commit -q -m init; git -C "$T/demo" push -q origin main
FD="$HOME/Library/Application Support/bullet-farm"; mkdir -p "$FD"
printf 'projects: []\nglobal:\n  dashboard:\n    port: %s\n' "$((30000 + RANDOM % 10000))" > "$FD/projects.yaml"
C="$T/demo/factory.yaml"
: > "$T/git.log"
OUT=$("$REL1/factory/bin/factory" init --project "$T/demo" --yes --name Demo --slug demo --team-key DM --owner "Pat Doe" --github owner/demo < /dev/null 2>&1); RC=$?
check "init: works from an unpacked release" $RC; [ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'
check "init: the scripts were installed from the release, not a clone" "$(grep -q '^watcher-gate.sh release' "$FD/installed-from" && cmp -s "$REL1/scripts/watcher-gate.sh" "$FD/watcher-gate.sh"; echo $?)"
check "init: the dashboard page came from the archive; Node was never called" "$([ "$(cat "$FD/dashboard/build-source")" = "$V1 release" ] && [ -f "$FD/dashboard/dist/index.html" ] && [ ! -e "$T/node-called" ]; echo $?)"
check "init: the gate is pointed at the release folder" "$([ "$(cat "$FD/factory-engine" 2>/dev/null || cat "$FD/factory-repo")" = "$REL1" ]; echo $?)"
check "init: the hooks came from the release" "$(cmp -s "$REL1/.claude/hooks/block-main-push.sh" "$T/demo/.claude/hooks/block-main-push.sh"; echo $?)"
echo '{}' > "$FD/watcher-status.json"
OUT=$("$REL1/factory/bin/factory" doctor --config "$C" --factory-dir "$FD" 2>&1); RC=$?
check "doctor: every check passes against the release folder" $RC; [ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'
check "doctor: checks 11 and 12 compare with the release" "$(has "$OUT" "ok +11 scripts: installed scripts match the release $V1" && has "$OUT" 'ok +12 dashboard'; echo $?)"
OUT=$("$REL1/factory/bin/factory" doctor --config "$C" --factory-dir "$FD" 2>&1)
printf '\n# edited\n' >> "$FD/sync-board.sh"
OUT=$("$REL1/factory/bin/factory" doctor --config "$C" --factory-dir "$FD" 2>&1)
check "doctor 11: an installed script that differs from the release fails and says to run upgrade" "$(has "$OUT" 'FAIL +11 scripts' && has "$OUT" 'upgrade'; echo $?)"
cp "$REL1/scripts/sync-board.sh" "$FD/sync-board.sh"

# ---- the installed gate renders the release's templates ----
CFG=$(mktemp "$T/cfg.XXXXXX"); yq -o=json '.' "$C" > "$CFG.in"
OUT=$(bash -c '. "$1/scripts/factory-config.sh"; REPO="$2"; _factory_config_check "$3" | sed -n 2p' _ "$REL1" "$T/demo" "$C"); echo "$OUT" > "$CFG"
RENDERED=$("$FD/render-prompt.sh" --config "$CFG" --dir "$REL1/factory/prompts" --out "$T/rendered" --dummy --engine-dir "$REL1" --engine-ref origin/main 2>&1); RC=$?
check "render: the templates render with the release as the engine" $RC; [ $RC -eq 0 ] || echo "$RENDERED" | sed 's/^/     /'
check "render: scripts are read with cat from the release, not git show" "$(grep -rq "cat $REL1/scripts/linear-write.sh" "$T/rendered" && ! grep -rq 'git -C .* show origin' "$T/rendered"; echo $?)"

# ---- the gate itself: a tick with the release as engine renders its templates and never fetches the engine ----
# (the gate, installed by init, reads the engine from factory-engine / factory-repo; a dry run prints what it would do)
OUT=$(FACTORY_NEUTRAL_GATE=1 FACTORY_STATE_DIR="$FD/projects/demo" FACTORY_LOG_DIR="$T/gate-logs" FACTORY_REPO="$T/demo" FACTORY_CONFIG="$C" "$FD/watcher-gate.sh" --dry-run 2>&1 < /dev/null); RC=$?
check "gate: a dry-run tick does not report a template error" "$(! has "$OUT" 'template error|no templates in'; echo $?)"

# ---- upgrade to release 2: a pending migration runs, the installed scripts are updated ----
OUT=$("$REL2/factory/bin/factory" doctor --config "$C" --factory-dir "$FD" 2>&1)
check "release 2 doctor, before upgrading: check 3 names the pending migration" "$(has "$OUT" 'FAIL +3 config: pending migration'; echo $?)"
OUT=$("$REL2/factory/bin/factory" upgrade --dry-run 2>&1); RC=$?
check "upgrade --dry-run: exits 0 and fetches nothing" $RC; [ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'
check "upgrade --dry-run: lists the migration and says it is a release" "$(has "$OUT" 'would run 9001-release-marker for demo' && has "$OUT" "release $V2"; echo $?)"
check "upgrade --dry-run: changed nothing" "$(cmp -s "$REL1/scripts/sync-board.sh" "$FD/sync-board.sh" && ! grep -q 9001 "$C"; echo $?)"
OUT=$("$REL2/factory/bin/factory" upgrade 2>&1); RC=$?
check "upgrade: works from the unpacked release 2" $RC; [ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'
check "upgrade: the pending migration ran and is recorded" "$(grep -q '^# migrated 9001' "$C" && grep -qx '9001-release-marker demo' "$FD/migrations-applied"; echo $?)"
check "upgrade: the installed scripts are release 2's" "$(cmp -s "$REL2/scripts/sync-board.sh" "$FD/sync-board.sh" && cmp -s "$REL2/scripts/watcher-gate.sh" "$FD/watcher-gate.sh" && grep -q 'release 2' "$FD/watcher-gate.sh"; echo $?)"
check "upgrade: the gate now reads templates from release 2" "$([ "$(cat "$FD/factory-engine" 2>/dev/null || cat "$FD/factory-repo")" = "$REL2" ]; echo $?)"
check "upgrade: the dashboard page is release 2's, and Node was never called" "$([ "$(cat "$FD/dashboard/build-source")" = "$V2 release" ] && [ ! -e "$T/node-called" ]; echo $?)"
check "upgrade: the project's old hook was updated or left alone, never failed" "$(has "$OUT" 'factory upgrade: done'; echo $?)"
check "upgrade: the doctor passed" "$(has "$OUT" 'demo doctor: all checks passed'; echo $?)"
OUT=$("$REL2/factory/bin/factory" doctor --config "$C" --factory-dir "$FD" 2>&1); RC=$?
check "doctor: release 2 passes after the upgrade" $RC; [ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'

# ---- nothing ran git on an engine folder, in any step ----
check "no git command named a release folder" "$(! grep -F -e "$T/unpack1" -e "$T/unpack2" "$T/git.log" | grep -qE 'fetch|show|cat-file|archive|rev-parse|log|pull'; echo $?)"
check "no git fetch ran at all except in the project" "$(! grep -E '(^| )fetch( |$)' "$T/git.log" | grep -v "$T/demo" | grep -q .; echo $?)"

[ $FAILS -eq 0 ] && echo "all release-mode tests passed" || { echo "$FAILS release-mode test(s) failed"; exit 1; }
