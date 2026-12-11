#!/bin/bash
# Install, update or remove the board sync launchd job: runs
# sync-board.sh every minute and at login. It only calls Linear when the watcher
# gate's change marker moved, so the dashboard's issue cache follows Linear.
#   scripts/install-board-sync.sh            install / update
#   scripts/install-board-sync.sh --render   print the plist and exit (tests)
#   scripts/install-board-sync.sh --uninstall   (the cache and logs are left in place)
#   scripts/install-board-sync.sh --project <path>   use another repo's factory.yaml and checkout (this clone is its engine)
#   scripts/install-board-sync.sh --from-working-tree   install the checkout's files, not origin/main
# By default it fetches origin and installs the files as on origin/main.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
DOMAIN="gui/$(id -u)"
. "$HERE/lib-install-source.sh"
parse_install_args "$@"
ADOPT_SHARED_GATE=1
install_config
LABEL="$LABEL_PREFIX.board-sync"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
label_guard "$PLIST"

render() { render_plist launchd-board-sync.plist "$BOARD_INTERVAL" "$LABEL"; }

if [ "$ACTION" = "--render" ]; then render; exit 0; fi

launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true

if [ "$ACTION" = "--uninstall" ]; then
  rm -f "$PLIST"
  [ -n "$SHARED_DIR" ] || rm -f "$DEST/sync-board.sh"   # with --factory-dir the script is shared with the other projects' jobs
  echo "Removed the board sync. (cache and logs kept.)"
  exit 0
fi

src_prepare "$FROM_TREE" sync-board.sh factory-config.sh lib-linear-token.sh launchd-board-sync.plist
mkdir -p "$DEST" "${PROJECT_STATE:-$DEST}" "$LOG_DIR" "$HOME/Library/LaunchAgents"
# A copy, so the job never depends on which branch the checkout is on.
src_install sync-board.sh "$DEST/sync-board.sh"
src_install factory-config.sh "$DEST/factory-config.sh"
src_install lib-linear-token.sh "$DEST/lib-linear-token.sh"
record_repos
PLIST_BODY=$(render)   # rendered and checked before anything is written
printf '%s\n' "$PLIST_BODY" > "$PLIST"
# bootstrap right after bootout sometimes fails with "Input/output error"; retry.
for attempt in 1 2 3 4 5; do
  if ERR=$(launchctl bootstrap "$DOMAIN" "$PLIST" 2>&1); then break; fi
  if [ $attempt = 5 ]; then
    echo "launchctl bootstrap failed: $ERR" >&2
    echo "Try again in a few seconds." >&2
    exit 1
  fi
  sleep 2
done
echo "Installed. Board sync runs every $BOARD_INTERVAL seconds and at login (calls the tracker only when the gate's marker changed)."
echo "Log: $LOG_DIR/board-sync.log"
echo "Re-run $(printf '%q' "$HERE/install-watcher-gate.sh") too, so the gate writes the change marker."
