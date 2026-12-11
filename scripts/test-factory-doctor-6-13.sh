#!/bin/bash
# Tests for factory doctor checks 6 to 10 and 13 (tracker, repo, dirs, launchd, ports, connector): one failing case each.
# Part of the factory init and doctor tests (lib-factory-cli-test.sh has the shared setup); runs on its own.
#
#   scripts/test-factory-doctor-6-13.sh
. "$(dirname "$0")/lib-factory-cli-test.sh"

demo_ready
grep -v '^queued$' "$STUB/labels" > "$STUB/labels.new"; mv "$STUB/labels.new" "$STUB/labels"
OUT=$("$FACTORY" doctor --check 6 --config "$CFG" 2>&1)
fails 6 "a label is missing" --config "$CFG"
check "doctor 6: the missing label is named" "$(has "$OUT" 'labels: queued'; echo $?)"
echo queued >> "$STUB/labels"

variant nobranch '.project.default_branch = "no-such-branch"'
fails 7 "default_branch does not exist" --config "$T/nobranch.yaml"
variant notignored '.workspace.root = "worktrees-not-ignored"'
fails 7 "workspace.root is inside the repo and not ignored" --config "$T/notignored.yaml"

mv "$HOME/Library/Logs/demo-watcher" "$T/logs.moved"
fails 8 "the log dir is missing" --config "$CFG"
mv "$T/logs.moved" "$HOME/Library/Logs/demo-watcher"

# doctor 4 with an empty repo path: the config is invalid, nothing is copied and no temp folder is left
variant norepo '.project.repo_path = ""'
OUT=$(TMPDIR="$SMALL" "$FACTORY" doctor --check 4 --config "$T/norepo.yaml" 2>&1); RC=$?
check "doctor 4: an empty repo path copies nothing and leaves no temp folder" "$([ $RC -eq 1 ] && has "$OUT" '^FAIL +4 .*not checked' && [ -z "$(ls -A "$SMALL")" ]; echo $?)"

rm -f "$STUB/loaded/com.demo.board-sync"
fails 9 "a launchd job is not loaded" --config "$CFG"
touch "$STUB/loaded/com.demo.board-sync"
touch -t 202001010000 "$STATE/projects/demo/board-sync-last-run"
touch "$HOME/Library/Logs/demo-watcher/board-sync.log"   # a fresh log does not hide a stopped job
fails 9 "the board sync is loaded but has not run lately" --config "$CFG"
OUT=$("$FACTORY" doctor --check 9 --config "$CFG" 2>&1)
check "doctor 9: the stopped job and its limit are named" "$(has "$OUT" 'com.demo.board-sync\(not running: .*limit 300s'; echo $?)"
touch "$STATE/projects/demo/board-sync-last-run"
touch -t 202001010000 "$HOME/Library/Logs/demo-watcher/board-sync.log"   # an old log does not matter
touch -t 202001010000 "$STATE/watcher-status.json"
fails 9 "the status file is old" --config "$CFG"
touch "$STATE/watcher-status.json"
mkdir "$STATE/watcher.lock"; printf '999999\t0\tx\n' > "$STATE/watcher.lock/info"
fails 9 "a stale lock" --config "$CFG"
rm -rf "$STATE/watcher.lock"

mv "$HOME/.claude.json" "$T/claude.json.moved"
fails 13 "no Linear connector is added in Claude Code" --config "$CFG"
printf '{"mcpServers":{"linear":{"type":"http","url":"https://mcp.linear.app/mcp"}}}\n' > "$HOME/.claude.json"
check "doctor 13: a Linear server added with claude mcp add passes" "$(has "$("$FACTORY" doctor --check 13 --config "$CFG" 2>&1)" '^ok +13 '; echo $?)"
mv "$T/claude.json.moved" "$HOME/.claude.json"

variant ports '.commands.dev.parallel_ports = [5201, 5202]'
STUB_LSOF_PORT=5201 fails 10 "a port is held by something else" --config "$T/ports.yaml"
STUB_LSOF_PORT=5201 STUB_LSOF_CWD="$REPO/.claude/worktrees/x" "$FACTORY" doctor --check 10 --config "$T/ports.yaml" >/dev/null 2>&1
check "doctor 10: a port held by a verifier in a worktree passes" $?

OUT=$("$FACTORY" doctor --config "$CFG" 2>&1); RC=$?
check "doctor: passes again once everything is put back" $RC
finish_tests
