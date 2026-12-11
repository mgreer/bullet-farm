#!/bin/bash
# Tests for factory doctor check 11 (installed scripts against origin/main), the state-dir checks of BUL-46, and projects that share a gate (second and third project, two gate jobs).
# Part of the factory init and doctor tests (lib-factory-cli-test.sh has the shared setup); runs on its own.
#
#   scripts/test-factory-doctor-scripts.sh
. "$(dirname "$0")/lib-factory-cli-test.sh"

demo_ready
OUT=$("$FACTORY" doctor --config "$CFG" 2>&1); RC=$?
check "doctor: a full run passes before the cases below break one thing each" "$([ $RC -eq 0 ]; echo $?)"

# ---- BUL-29: installed scripts that differ from the engine's origin/main ----
OUT=$("$FACTORY" doctor --check 11 --config "$CFG" 2>&1)
check "doctor 11: current scripts pass and it says the comparison is with the last fetch" "$(has "$OUT" '^ok +11 .*match origin/main.*not fetched now'; echo $?)"
for pair in "watcher-gate.sh:install-watcher-gate.sh" "sync-board.sh:install-board-sync.sh"; do
  f=${pair%%:*}; inst=${pair##*:}
  cp "$STATE/$f" "$T/$f.keep"; echo "# old" >> "$STATE/$f"
  OUT=$("$FACTORY" doctor --check 11 --config "$CFG" 2>&1); RC=$?
  check "doctor 11: an outdated $f fails and names the file and the update command" "$([ $RC -eq 1 ] && has "$OUT" "^FAIL +11 .*$STATE/$f" && has "$OUT" "pull --ff-only.*$T/engine/scripts/$inst"; echo $?)"
  check "doctor 11: ... a gate with its engine in another clone gets --project" "$(has "$OUT" "$inst --project $REPO"; echo $?)"
  cp "$T/$f.keep" "$STATE/$f"
done
echo "# old" >> "$STATE/render-prompt.sh"; echo "# old" >> "$STATE/run-summary.sh"
sed -i.bak '/^run-summary.sh /s/ tree$/ origin/' "$STATE/installed-from"; rm -f "$STATE/installed-from.bak"
check "doctor 11 setup: init installed from the working tree" "$(grep -qx 'render-prompt.sh tree' "$STATE/installed-from"; echo $?)"
OUT=$("$FACTORY" doctor --check 11 --config "$CFG" 2>&1)
check "doctor 11: a file installed with --from-working-tree is reported as such, with its path" "$(has "$OUT" 'Installed with --from-working-tree:.*render-prompt.sh'; echo $?)"
check "doctor 11: ... and a file installed from origin/main is still listed as differing but not as from the working tree" "$(has "$OUT" 'differ.*run-summary.sh' && ! has "$OUT" 'Installed with --from-working-tree:.*run-summary.sh'; echo $?)"
cp "$T/engine/scripts/run-summary.sh" "$STATE/run-summary.sh"
cp "$T/engine/scripts/render-prompt.sh" "$STATE/render-prompt.sh"
FACTORY_ENGINE="$T/nonexistent" fails 11 "the engine clone has no origin/main" --config "$CFG"
OUT=$("$FACTORY" doctor --check 11 --config "$CFG" 2>&1); check "doctor 11: passes again once the scripts are put back" "$(has "$OUT" '^ok +11 '; echo $?)"

# ---- BUL-46: old copies in the project's state dir are not run by any job ----
PSTATE="$STATE/projects/demo"
cp "$T/engine/scripts/sync-board.sh" "$PSTATE/sync-board.sh"; echo "# old" >> "$PSTATE/sync-board.sh"
cp "$T/engine/scripts/factory-config.sh" "$PSTATE/factory-config.sh"; echo "# old" >> "$PSTATE/factory-config.sh"
OUT=$("$FACTORY" doctor --check 11 --config "$CFG" 2>&1); RC=$?
check "bul46: old copies in the project's state dir pass check 11 and are named as removable" "$(has "$OUT" "^ok +11 .*can be removed.*$PSTATE/sync-board.sh" && has "$OUT" "$PSTATE/factory-config.sh"; echo $?)"
# an outdated shared script that the board job runs fails, and its command names the factory dir (so the job keeps the registry's dirs)
echo "# old" >> "$STATE/sync-board.sh"
OUT=$("$FACTORY" doctor --check 11 --config "$CFG" 2>&1)
check "bul46: an outdated shared script fails, and the command has --factory-dir" "$(has "$OUT" "^FAIL +11 .*$STATE/sync-board.sh" && has "$OUT" "install-board-sync.sh --project $REPO --factory-dir"; echo $?)"
check "bul46: ... the old copies are not in the failing list, only in the removable one" "$(! has "$(sed 's/Not run by any job.*//' <<< "$OUT")" "$PSTATE/" && has "$OUT" "can be removed.*$PSTATE/"; echo $?)"
cp "$T/engine/scripts/sync-board.sh" "$STATE/sync-board.sh"
rm -f "$PSTATE/sync-board.sh" "$PSTATE/factory-config.sh"
# a board job on another state dir, or reading the status from another folder, fails check 9 with the fix
BP="$HOME/Library/LaunchAgents/com.demo.board-sync.plist"; cp "$BP" "$T/board.plist.keep"
touch "$STATE/watcher-status.json"
OUT=$("$FACTORY" doctor --check 9 --config "$CFG" 2>&1); check "bul46: setup: the board job matches the gate" "$(has "$OUT" '^ok +9 '; echo $?)"
awk -v new="$HOME/old-state" '{ if (prev ~ /FACTORY_STATE_DIR/) { print "    <string>" new "</string>" } else print; prev=$0 }' "$T/board.plist.keep" > "$BP"
OUT=$("$FACTORY" doctor --check 9 --config "$CFG" 2>&1); RC=$?
check "bul46: a board job on another state dir fails check 9, with the command" "$([ $RC -eq 1 ] && has "$OUT" "^FAIL +9 .*board-sync\\(state dir is $HOME/old-state, the gate's is $PSTATE; run .*install-board-sync.sh .*--factory-dir"; echo $?)"
awk -v new="$HOME/old-state" '{ if (prev ~ /FACTORY_GLOBAL_DIR/) { print "    <string>" new "</string>" } else print; prev=$0 }' "$T/board.plist.keep" > "$BP"
OUT=$("$FACTORY" doctor --check 9 --config "$CFG" 2>&1); RC=$?
check "bul46: a board job reading another shared dir fails check 9, with the command" "$([ $RC -eq 1 ] && has "$OUT" "^FAIL +9 .*board-sync\\(shared dir is $HOME/old-state, the gate's is $STATE; run .*--factory-dir"; echo $?)"
cp "$T/board.plist.keep" "$BP"
# paths.state_dir that differs from the registry's: a warning, not a failure
OUT=$("$FACTORY" doctor --check 8 --config "$CFG" 2>&1)
check "bul46: paths.state_dir that differs from the registry's is a warning on check 8" "$(has "$OUT" "^ok +8 .*warning: paths.state_dir .*registry's state dir is $PSTATE"; echo $?)"

# a live template error in the gate's state, even though the checkout renders fine
printf 'bad.md:1: unknown variable config.ui_review.max_screenshots\n' > "$STATE/projects/demo/render-error-seen"
OUT=$("$FACTORY" doctor --check 4 --config "$CFG" 2>&1); RC=$?
check "doctor 4: a live template error of the gate fails the check and is shown" "$([ $RC -eq 1 ] && has "$OUT" '^FAIL +4 .*live template error.*max_screenshots'; echo $?)"
rm -f "$STATE/projects/demo/render-error-seen"

# ---- a second project: --factory-dir shares the gate; --project finds it in the registry ----
git init -q -b main "$T/other"; git -C "$T/other" remote add origin "$T/origin.git"; git -C "$T/other" commit -q --allow-empty -m o
printf '.claude/worktrees/\n' > "$T/other/.gitignore"
OUT=$("$FACTORY" init --project "$T/other" --factory-dir "$STATE" --from-working-tree --yes --name Other --slug other --team-key OTH --owner "Pat Doe" --github owner/other 2>&1); RC=$?
[ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'
check "second project: init succeeds" $RC
check "second project: it is in the registry with the default state dir" "$([ "$(yq '.projects | length' "$STATE/projects.yaml")" = 2 ] && [ "$(yq '.projects[1].state_dir' "$STATE/projects.yaml")" = null ] && [ -d "$STATE/projects/other" ]; echo $?)"
check "second project: its own board sync job, the gate job is not duplicated" "$([ -f "$HOME/Library/LaunchAgents/com.other.board-sync.plist" ] && [ ! -e "$HOME/Library/LaunchAgents/com.other.watcher-gate.plist" ]; echo $?)"
touch "$STATE/watcher-status.json"
OUT=$("$FACTORY" doctor --project other --factory-dir "$STATE" 2>&1); RC=$?
[ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'
check "second project: doctor --project passes" $RC
OUT=$("$FACTORY" doctor --project nosuch --factory-dir "$STATE" 2>&1); RC=$?
check "doctor --project: an unknown slug is a usage error" "$([ $RC -eq 2 ]; echo $?)"

OUT=$(env -u FACTORY_GLOBAL_DIR "$FACTORY" doctor --project other 2>&1); RC=$?
check "doctor --project without a factory dir is a usage error" "$([ $RC -eq 2 ] && has "$OUT" 'needs the factory dir'; echo $?)"

# ---- a project served by another project's gate: its own state dir has no gate plist ----
mkdir -p "$T/lone"; variant lone ".paths.state_dir = \"$T/lone\""
touch "$STATE/watcher-status.json"
OUT=$("$FACTORY" doctor --check 9 --config "$T/lone.yaml" 2>&1)
check "doctor 9: a project listed in a loaded gate's registry passes, whatever its own state dir holds" "$(has "$OUT" '^ok +9 '; echo $?)"
# registry paths that differ only by a trailing slash or a symlink match
cp "$STATE/projects.yaml" "$T/projects.yaml.keep"
yq -i '(.projects[] | select(.slug == "demo") | .repo) |= . + "/"' "$STATE/projects.yaml"
OUT=$("$FACTORY" doctor --check 9 --config "$T/lone.yaml" 2>&1)
check "doctor 9: a registry path with a trailing slash matches" "$(has "$OUT" '^ok +9 '; echo $?)"
ln -s "$REPO" "$T/demo-link"
yq -i '(.projects[] | select(.slug == "demo") | .repo) = "'"$T"'/demo-link"' "$STATE/projects.yaml"
OUT=$("$FACTORY" doctor --check 9 --config "$T/lone.yaml" 2>&1)
check "doctor 9: a registry path through a symlink matches" "$(has "$OUT" '^ok +9 '; echo $?)"
cp "$T/projects.yaml.keep" "$STATE/projects.yaml"; rm -f "$T/demo-link"
touch -t 202001010000 "$STATE/watcher-status.json"
fails 9 "the serving gate's status is old" --config "$T/lone.yaml"
touch "$STATE/watcher-status.json"
mv "$HOME/Library/LaunchAgents/com.bulletfarm.watcher-gate.plist" "$T/gate.plist.moved"
fails 9 "no gate serves the project" --config "$T/lone.yaml"
mv "$T/gate.plist.moved" "$HOME/Library/LaunchAgents/com.bulletfarm.watcher-gate.plist"

# ---- BUL-28: a third project, no --factory-dir: it joins the shared gate and never installs a second one ----
git init -q -b main "$T/third"; git -C "$T/third" remote add origin "$T/origin.git"; git -C "$T/third" commit -q --allow-empty -m t
printf '.claude/worktrees/\n' > "$T/third/.gitignore"
LAD="$HOME/Library/LaunchAgents"
OUT=$("$FACTORY" init --project "$T/third" --from-working-tree --yes --name Third --slug third --team-key THR --owner "Pat Doe" --github owner/third 2>&1); RC=$?
[ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'
check "third project: init without --factory-dir succeeds" $RC
check "third project: it is in the shared registry, and no second gate job exists" "$([ "$(yq '.projects[] | select(.slug == "third") | .slug' "$STATE/projects.yaml")" = third ] && [ ! -e "$LAD/com.third.watcher-gate.plist" ] && [ "$(grep -lE 'factory-gate\.sh|watcher-gate\.sh' "$LAD"/*.plist | wc -l | tr -d ' ')" = 1 ]; echo $?)"

# ---- doctor 9 fails when more than one gate job exists, and names them ----
sed 's/com.bulletfarm.watcher-gate/com.extra.watcher-gate/' "$LAD/com.bulletfarm.watcher-gate.plist" > "$LAD/com.extra.watcher-gate.plist"
touch "$STATE/watcher-status.json"
fails 9 "two gate jobs" --config "$CFG"
OUT=$("$FACTORY" doctor --check 9 --config "$CFG" 2>&1)
check "doctor 9: names both gate jobs" "$(has "$OUT" 'com.bulletfarm.watcher-gate' && has "$OUT" 'com.extra.watcher-gate'; echo $?)"
rm -f "$LAD/com.extra.watcher-gate.plist"
finish_tests
