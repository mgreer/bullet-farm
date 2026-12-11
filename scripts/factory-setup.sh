#!/bin/bash
# factory setup: opens the dashboard's setup page, installing the dashboard first when it is not there. Needs no project and no
# gate on this Mac (BUL-75).
#
#   factory setup [--no-open] [--from-working-tree]
#
# What it does:
#   1. Looks for the dashboard job (com.bulletfarm.dashboard). When it is not installed, installs it with
#      install-dashboard.sh --no-project (this builds the page: Node 24 in a clone, none in a release).
#   2. Waits for the page to answer on 127.0.0.1, then opens http://bulletfarm.localhost:<port>/#setup in the browser.
# The page does the rest: prerequisites, a project folder, the config, `factory init`, then the doctor. Setup is only
# available on this Mac, never through the Tailscale address. Run it again at any time: with the dashboard installed it
# only opens the page.
# FACTORY_SETUP_OPEN replaces `open` (tests); FACTORY_SETUP_WAIT is how many seconds to wait for the page (default 30).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib-install-source.sh
. "$HERE/lib-install-source.sh"

OPEN=1; TREE=()
while [ $# -gt 0 ]; do
  case "$1" in
    --no-open) OPEN=0; shift ;;
    --from-working-tree) TREE=(--from-working-tree); shift ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    *) echo "factory setup: unknown argument $1" >&2; exit 2 ;;
  esac
done
say() { printf '%s\n' "$*"; }
[ "$(uname -s)" = Darwin ] || { echo "factory setup: this needs macOS (launchd and the Keychain). Linux is not supported." >&2; exit 1; }
command -v uv >/dev/null 2>&1 || { echo "factory setup: uv is not installed, and the dashboard needs it. Install it: brew install uv" >&2; exit 1; }

# The port is Mac-wide: the registry's global: block when the shared gate has one, else the default.
PORT=27272
for p in $(gate_jobs); do
  d=$(gate_dest "$p")
  if [ -f "$d/projects.yaml" ]; then
    v=$(yq '.global.dashboard.port // ""' "$d/projects.yaml" 2>/dev/null || true)
    case "$v" in ''|null|*[!0-9]*) ;; *) PORT="$v" ;; esac
    break
  fi
done
[ -z "${FACTORY_SETUP_PORT:-}" ] || PORT="$FACTORY_SETUP_PORT"   # when the default port is taken (install-dashboard.sh uses it too)
PLIST="$HOME/Library/LaunchAgents/$DASHBOARD_LABEL.plist"
if [ -f "$PLIST" ] && launchctl list "$DASHBOARD_LABEL" >/dev/null 2>&1; then
  say "The dashboard is installed."
else
  say "Installing the dashboard (no project is needed)..."
  "$HERE/install-dashboard.sh" --no-project ${TREE[@]+"${TREE[@]}"} || { echo "factory setup: the dashboard could not be installed (see above)." >&2; exit 1; }
fi
URL="http://bulletfarm.localhost:$PORT/#setup"
READY=0
for _ in $(seq 1 "${FACTORY_SETUP_WAIT:-30}"); do
  if curl -sf --max-time 2 "http://127.0.0.1:$PORT/api/live" >/dev/null 2>&1; then READY=1; break; fi
  sleep 1
done
if [ "$READY" != 1 ]; then
  echo "factory setup: the dashboard does not answer on port $PORT yet. Look at its log (dashboard.log in the log folder), then open $URL" >&2
  exit 1
fi
say "Setup page: $URL"
if [ $OPEN = 1 ]; then "${FACTORY_SETUP_OPEN:-open}" "$URL" >/dev/null 2>&1 || say "(could not open a browser: open the address above)"; fi
