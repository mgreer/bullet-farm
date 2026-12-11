#!/bin/bash
# Tests for install-board-sync.sh --render. Does not touch launchd.
#
#   scripts/test-install-board-sync.sh
set -uo pipefail
export FACTORY_CONFIG="$(cd "$(dirname "$0")" && pwd)/fixtures/acme.factory.yaml"
INSTALL="$(cd "$(dirname "$0")" && pwd)/install-board-sync.sh"
FAILS=0
check() { if [ "$2" -eq 0 ]; then echo "ok   $1"; else echo "FAIL $1"; FAILS=$((FAILS+1)); fi; }
# a throwaway HOME: a gate installed on this Mac must not change what the installer picks
H0=$(mktemp -d "${TMPDIR:-/tmp}/install-sync-home.XXXXXX"); export HOME="$H0/home"; mkdir -p "$HOME/Library/LaunchAgents"
trap 'rm -rf "$H0"' EXIT

OUT=$("$INSTALL" --render)
echo "$OUT" | grep -q '__'
check "no placeholders left" "$([ $? -ne 0 ]; echo $?)"
echo "$OUT" | grep -qF "$HOME/Library/Application Support/acme/sync-board.sh"
check "runs the installed copy" $?
echo "$OUT" | grep -A1 StartInterval | grep -q '<integer>60</integer>'
check "runs every minute" $?
echo "$OUT" | grep -A1 RunAtLoad | grep -q '<true/>'
check "runs at load" $?
echo "$OUT" | grep -A1 '<key>PATH</key>' | grep -q '/opt/homebrew/bin:/usr/local/bin'
check "PATH has homebrew (jq) and /usr/local" $?
echo "$OUT" | grep -q "<string>$HOME/Library/Logs/acme-watcher/board-sync.log</string>"
check "log path in plist" $?
echo "$OUT" | grep -A1 BOARD_SYNC_LOG | grep -q board-sync.log
check "sets BOARD_SYNC_LOG" $?

# ---- a second project: --factory-dir installs the shared script once, with this project's own state dir ----
T=$(mktemp -d "${TMPDIR:-/tmp}/install-board-test.XXXXXX"); trap 'rm -rf "$T" "$H0"' EXIT; T="$(cd "$T" && pwd -P)"
export HOME="$T/home"; mkdir -p "$HOME/Library/LaunchAgents" "$T/bin"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/launchctl"; chmod +x "$T/bin/launchctl"; export PATH="$T/bin:$PATH"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
git init -q -b main "$T/proj"; git -C "$T/proj" commit -q --allow-empty -m p
git init -q -b main "$T/other"; git -C "$T/other" commit -q --allow-empty -m o
FAC="$T/fac"; mkdir -p "$FAC"
printf 'projects:\n  - slug: acme\n    repo: %s\n    config: %s/proj.yaml\n    state_dir: %s/acme-state\n' "$T/proj" "$T" "$T" > "$FAC/projects.yaml"
OUT=$("$INSTALL" --render --project "$T/proj" --factory-dir "$FAC" 2>&1); RC=$?
check "factory-dir: render succeeds" $RC
echo "$OUT" | grep -q '__'
check "factory-dir: no placeholders left" "$([ $? -ne 0 ]; echo $?)"
echo "$OUT" | grep -qF "<string>$FAC/sync-board.sh</string>"
check "factory-dir: runs the shared script" $?
echo "$OUT" | grep -A1 FACTORY_STATE_DIR | grep -qF "<string>$T/acme-state</string>"
check "factory-dir: state dir is the registry's" $?
echo "$OUT" | grep -A1 FACTORY_GLOBAL_DIR | grep -qF "<string>$FAC</string>"
check "factory-dir: the status is read from the shared dir" $?
echo "$OUT" | grep -A1 FACTORY_CONFIG | grep -qF "<string>$T/proj.yaml</string>"
check "factory-dir: the registry's config file is passed on" $?
echo "$OUT" | grep -A1 FACTORY_REPO | grep -qF "<string>$T/proj</string>"
check "factory-dir: the project's repo" $?
OUT=$("$INSTALL" --render 2>&1)
echo "$OUT" | grep -q 'FACTORY_CONFIG'
check "no factory-dir: no FACTORY_CONFIG line, as before" "$([ $? -ne 0 ]; echo $?)"
echo "$OUT" | grep -A1 FACTORY_GLOBAL_DIR | grep -qF "<string>$HOME/Library/Application Support/acme</string>"
check "no factory-dir: the shared dir is the state dir, as before" $?

printf 'projects:\n  - slug: acme\n    repo: %s\n' "$T/proj" > "$FAC/projects.yaml"
OUT=$("$INSTALL" --render --project "$T/proj" --factory-dir "$FAC" 2>&1)
echo "$OUT" | grep -A1 FACTORY_STATE_DIR | grep -qF "<string>$FAC/projects/acme</string>"
check "factory-dir: no state_dir: <factory dir>/projects/<slug>" $?
echo "$OUT" | grep -q 'FACTORY_CONFIG'
check "factory-dir: no config in the registry: no FACTORY_CONFIG line" "$([ $? -ne 0 ]; echo $?)"
"$INSTALL" --render --project "$T/other" --factory-dir "$FAC" >/dev/null 2>&1
check "factory-dir: a project not in the registry is refused" "$([ $? -eq 2 ]; echo $?)"
"$INSTALL" --render --project "$T/proj" --factory-dir "$T/nowhere" >/dev/null 2>&1
check "factory-dir: a dir without projects.yaml is refused" "$([ $? -eq 2 ]; echo $?)"

# the launchd label is taken: another project's job is never replaced
LABELPLIST="$HOME/Library/LaunchAgents/com.acme.board-sync.plist"
printf '<plist><dict><key>EnvironmentVariables</key><dict><key>FACTORY_REPO</key>\n<string>%s</string></dict></dict></plist>\n' "$T/other" > "$LABELPLIST"
ERR=$("$INSTALL" --render --project "$T/proj" --factory-dir "$FAC" 2>&1 >/dev/null); RC=$?
check "label guard: another project's job is not taken over" "$([ $RC -eq 2 ]; echo $?)"
echo "$ERR" | grep -q "belongs to $T/other"
check "label guard: says whose it is and what to do" $?
printf '<plist><dict><key>EnvironmentVariables</key><dict><key>FACTORY_REPO</key>\n<string>%s</string></dict></dict></plist>\n' "$T/proj" > "$LABELPLIST"
"$INSTALL" --render --project "$T/proj" --factory-dir "$FAC" >/dev/null 2>&1
check "label guard: the same project's own job is fine" $?
rm -f "$LABELPLIST"

# a real install (launchctl stubbed): the shared files stay the gate's
echo "$T/gate-project" > "$FAC/factory-repo"; echo "$T/engine-clone" > "$FAC/factory-engine"
"$INSTALL" --from-working-tree --project "$T/proj" --factory-dir "$FAC" >/dev/null 2>&1
check "factory-dir install: succeeds" $?
[ -f "$FAC/sync-board.sh" ] && [ -f "$FAC/factory-config.sh" ]
check "factory-dir install: the script is installed in the shared dir" $?
[ "$(cat "$FAC/factory-repo")" = "$T/gate-project" ] && [ "$(cat "$FAC/factory-engine")" = "$T/engine-clone" ]
check "factory-dir install: leaves the gate's factory-repo and factory-engine alone" $?
[ -f "$LABELPLIST" ]
check "factory-dir install: writes the job's plist" $?
mkdir -p "$FAC/projects/acme/out"; echo board > "$FAC/projects/acme/out/board-all.json"
"$INSTALL" --uninstall --project "$T/proj" --factory-dir "$FAC" >/dev/null 2>&1
check "factory-dir uninstall: succeeds" $?
[ "$(cat "$FAC/projects/acme/out/board-all.json" 2>/dev/null)" = board ]
check "uninstall never removes board-all.json" $?
[ ! -e "$LABELPLIST" ] && [ -f "$FAC/sync-board.sh" ]
check "factory-dir uninstall: removes the job, keeps the shared script" $?

# every other uninstall path: without --factory-dir (the job's own copy of the script goes)
BOARDS="$HOME/Library/Application Support/acme/out"
while IFS= read -r bd; do mkdir -p "$bd"; echo board > "$bd/board-all.json"; done <<< "$BOARDS"
"$INSTALL" --from-working-tree >/dev/null 2>&1
check "plain install: succeeds" $?
[ -f "$LABELPLIST" ] && [ -f "$HOME/Library/Application Support/acme/sync-board.sh" ]
check "plain install: writes the job and its own copy of the script" $?
"$INSTALL" --uninstall >/dev/null 2>&1
check "plain uninstall: succeeds" $?
ALLKEPT=0; while IFS= read -r bd; do [ "$(cat "$bd/board-all.json" 2>/dev/null)" = board ] || ALLKEPT=1; done <<< "$BOARDS"
check "plain uninstall never removes board-all.json" "$ALLKEPT"
[ ! -e "$LABELPLIST" ] && [ ! -e "$HOME/Library/Application Support/acme/sync-board.sh" ]
check "plain uninstall: removes the job and the script" $?
"$INSTALL" --uninstall --project "$T/proj" >/dev/null 2>&1
check "uninstall with --project and no --factory-dir: succeeds, board-all.json kept" "$([ $? -eq 0 ] && [ "$(cat "$HOME/Library/Application Support/acme/out/board-all.json" 2>/dev/null)" = board ]; echo $?)"

# A placeholder the installer does not know: nothing is written, and a plist that is already there is kept.
mkdir -p "$T/s"; cp -R "$(dirname "$INSTALL")" "$T/s/scripts"
git init -q -b main "$T/s"; git -C "$T/s" add -A; git -C "$T/s" commit -q -m s
sed 's|__ENV_PREFIX__|__ENV_PREFIX__ __NOT_A_THING__|' "$T/s/scripts/launchd-board-sync.plist" > "$T/tpl" && mv "$T/tpl" "$T/s/scripts/launchd-board-sync.plist"
OUT=$("$T/s/scripts/install-board-sync.sh" --from-working-tree --render 2>"$T/err"); RC=$?
check "unfilled placeholder: --render fails" "$([ $RC -ne 0 ]; echo $?)"
[ -z "$OUT" ]
check "unfilled placeholder: --render prints no plist" $?
grep -q '__NOT_A_THING__' "$T/err"
check "unfilled placeholder: the message names it" $?
printf 'KEEP\n' > "$LABELPLIST"
"$T/s/scripts/install-board-sync.sh" --from-working-tree >/dev/null 2>"$T/err"; RC=$?
check "unfilled placeholder: install fails" "$([ $RC -ne 0 ]; echo $?)"
[ "$(cat "$LABELPLIST")" = KEEP ]
check "unfilled placeholder: the existing plist is not overwritten" $?
rm -f "$LABELPLIST"

# ---- BUL-46: a project on the shared gate gets the registry's directories whatever its factory.yaml says ----
printf '<plist><dict><array><string>%s/factory-gate.sh</string></array></dict></plist>\n' "$FAC" > "$HOME/Library/LaunchAgents/com.bulletfarm.watcher-gate.plist"
touch "$FAC/factory-gate.sh"
OUT=$("$INSTALL" --render --project "$T/proj" 2>&1); RC=$?
check "shared gate, no --factory-dir: render succeeds" $RC
echo "$OUT" | grep -A1 FACTORY_STATE_DIR | grep -qF "<string>$FAC/projects/acme</string>"
check "shared gate, no --factory-dir: the job keeps the registry's state dir (not paths.state_dir)" $?
echo "$OUT" | grep -A1 FACTORY_GLOBAL_DIR | grep -qF "<string>$FAC</string>"
check "shared gate, no --factory-dir: the status is read from the shared factory dir" $?
echo "$OUT" | grep -qF "$FAC/sync-board.sh"
check "shared gate, no --factory-dir: it runs the shared script" $?
"$INSTALL" --render --project "$T/other" 2>&1 | grep -A1 FACTORY_GLOBAL_DIR | grep -qF "<string>$FAC</string>"
check "a project the registry does not list is not adopted: single-project paths as before" "$([ $? -ne 0 ]; echo $?)"
rm -f "$HOME/Library/LaunchAgents/com.bulletfarm.watcher-gate.plist"

exit $((FAILS > 0))
