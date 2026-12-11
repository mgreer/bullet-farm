#!/bin/bash
# Tests for BUL-42: the commands factory prints are full, escaped paths that work from another folder.
# Part of the factory init and doctor tests (lib-factory-cli-test.sh has the shared setup); runs on its own.
#
#   scripts/test-factory-paths.sh
. "$(dirname "$0")/lib-factory-cli-test.sh"

demo_ready
# ---- BUL-42: printed commands are full, escaped paths that work from another folder, with factory off PATH and BF_HOME unset ----
unset BF_HOME
rx() { sed 's/[][\\.*^$/]/\\&/g' <<< "$1"; }   # a literal string as a regex
check "bul42: factory is not on PATH" "$(! command -v factory >/dev/null 2>&1; echo $?)"
CLONE="$T/my clone"; PROJ="$T/my proj"
mkdir -p "$CLONE/scripts" "$CLONE/factory/bin"
cp "$SCRIPTS"/*.sh "$SCRIPTS"/*.jq "$SCRIPTS"/*.plist "$CLONE/scripts/" 2>/dev/null
cp "$SCRIPTS/../factory/bin/factory" "$CLONE/factory/bin/"
git init -q --bare -b main "$T/clone-origin.git"
git init -q -b main "$CLONE"; git -C "$CLONE" remote add origin "$T/clone-origin.git"
git -C "$CLONE" add -A; git -C "$CLONE" commit -q -m engine; git -C "$CLONE" push -q origin main
git init -q -b main "$PROJ"; git -C "$PROJ" remote add origin "$T/origin.git"
printf '.claude/worktrees/\n' > "$PROJ/.gitignore"; git -C "$PROJ" add -A; git -C "$PROJ" commit -q -m init
CF="$(printf '%q' "$CLONE/factory/bin/factory")"
other=$(mktemp -d "$T/elsewhere.XXXXXX")

OUT=$(cd "$other" && bash "$CLONE/factory/bin/factory" --help 2>&1)
check "bul42: factory --help prints the full path of the command" "$(has "$OUT" "^  $(rx "$CF") init"; echo $?)"
OUT=$(cd "$other" && bash "$CLONE/factory/bin/factory" bogus 2>&1)
check "bul42: an unknown command names the full path" "$(has "$OUT" "try: $(rx "$CF") init"; echo $?)"

OUT=$(cd "$other" && "$CLONE/factory/bin/factory" init --project "$PROJ" --from-working-tree --name Spacey --slug spacey 2>&1); RC=$?
check "bul42: the CHANGE-ME stop prints the full init command with escaped paths" "$([ $RC -eq 1 ] && has "$OUT" "run:  $(rx "$CF") init --project .*my\\\\ proj"; echo $?)"
CMD=$(grep -o 'run:  .*' <<< "$OUT" | sed 's/^run:  //')
OUT2=$(cd "$other" && eval "$CMD --from-working-tree" 2>&1); RC=$?
check "bul42: that printed command runs from another folder (it stops at CHANGE-ME again)" "$([ $RC -eq 1 ] && has "$OUT2" 'CHANGE-ME'; echo $?)"

rm -f "$PROJ/factory.yaml"
OUT=$(cd "$other" && STUB_NOKEY="spacey-linear spacey-linear-app spacey-linear-app-client" "$CLONE/factory/bin/factory" init --project "$PROJ" --from-working-tree --name Spacey --slug spacey --team-key SPC --owner "Pat Doe" --github owner/spacey 2>&1); RC=$?
check "bul42: the missing-key stop prints the full init command" "$([ $RC -eq 1 ] && has "$OUT" "Then run:  $(rx "$CF") init --project"; echo $?)"
CMD=$(grep -o 'Then run:  .*' <<< "$OUT" | sed 's/^Then run:  //')
OUT2=$(cd "$other" && STUB_NOKEY="spacey-linear spacey-linear-app spacey-linear-app-client" eval "$CMD" 2>&1); RC=$?
check "bul42: that printed command runs from another folder" "$([ $RC -eq 1 ] && has "$OUT2" 'No Linear credentials are in the Keychain'; echo $?)"

reset_tracker
OUT=$(cd "$other" && "$CLONE/factory/bin/factory" init --project "$PROJ" --from-working-tree < /dev/null 2>&1); RC=$?
[ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'
check "bul42: init for a project with a space joins the shared gate" "$RC"
check "bul42: the no-terminal hint prints the full init --yes command" "$(has "$OUT" "Run:  $(rx "$CF") init --project .* --yes"; echo $?)"
check "bul42: the Done line prints the full doctor command" "$(has "$OUT" "Done. Check the setup with:  $(rx "$CF") doctor --config"; echo $?)"
CMD=$(grep -o 'Done. Check the setup with:  .*' <<< "$OUT" | sed 's/^Done. Check the setup with:  //')
OUT2=$(cd "$other" && eval "$CMD" 2>&1)
check "bul42: the doctor command it printed runs from another folder" "$(has "$OUT2" '(ok|FAIL) +1 '; echo $?)"
check "bul42: doctor 6 prints the full init command" "$(has "$OUT2" "FAIL +6 tracker.*$(rx "$CF") init --project"; echo $?)"

# the installer for a project the shared gate does not list prints a full, escaped init command
yq -i 'del(.projects[] | select(.slug == "spacey"))' "$STATE/projects.yaml"
OUT=$(cd "$other" && "$CLONE/scripts/install-watcher-gate.sh" --project "$PROJ" --from-working-tree 2>&1); RC=$?
check "bul42: the gate installer refuses a project the shared gate does not list" "$([ $RC -eq 2 ]; echo $?)"
check "bul42: ... and prints the full init command" "$(has "$OUT" "Add the project to it:  $(rx "$CF") init --project .*my\\\\ proj --factory-dir"; echo $?)"
CMD=$(grep -o 'Add the project to it:  .*' <<< "$OUT" | sed 's/^Add the project to it:  //')
OUT2=$(cd "$other" && eval "$CMD --from-working-tree --yes" 2>&1); RC=$?
check "bul42: that printed command runs from another folder and adds the project" "$([ $RC -eq 0 ] && [ "$(yq '.projects[] | select(.slug == "spacey") | .slug' "$STATE/projects.yaml")" = spacey ]; echo $?)"

# the board sync installer names the gate installer by full path
OUT=$(cd "$other" && "$CLONE/scripts/install-board-sync.sh" --project "$PROJ" --from-working-tree --factory-dir "$STATE" 2>&1)
check "bul42: the board sync installer prints the full gate installer path" "$(has "$OUT" "Re-run $(rx "$(printf '%q' "$CLONE/scripts/install-watcher-gate.sh")") too"; echo $?)"

# the documented dry-run command reads the user's projects (not the clone)
check "bul42: gate-owner names the factory dir" "$([ "$(cat "$HOME/.factory/gate-owner")" = "$STATE" ]; echo $?)"
OUT=$(cd "$other" && "$(cat "$HOME/.factory/gate-owner")/factory-gate.sh" --dry-run 2>&1)
check "bul42: the documented --dry-run command reads the user's project, not the clone" "$(has "$OUT" '== spacey ==' && ! grep -qF "$CLONE" <<< "$OUT"; echo $?)"
[ "$FAILS" -eq 0 ] || echo "$OUT" | sed 's/^/     /'
finish_tests
