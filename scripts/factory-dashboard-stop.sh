#!/bin/bash
# Stops the dashboard (scripts/factory-dashboard.py). See docs/factory/dashboard.md.
#   scripts/factory-dashboard-stop.sh [--port 27272]
# When the launchd job com.bulletfarm.dashboard is loaded it is unloaded (launchd would otherwise restart a process that
# is killed); the plist stays, so the dashboard starts again at the next login. Otherwise the program listening on the
# port is stopped, but only when it is the dashboard: any other program is left alone. Start it again with
# scripts/install-dashboard.sh (the job) or scripts/factory-dashboard.sh.
# FACTORY_DASHBOARD_LAUNCHCTL names another launchctl, for tests.
set -u
LABEL=com.bulletfarm.dashboard
PORT=27272
while [ $# -gt 0 ]; do
  case "$1" in
    --port) PORT="${2:-}"; shift 2 || break ;;
    -h|--help) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "factory-dashboard-stop: unknown argument '$1' (usage: factory-dashboard-stop.sh [--port N])" >&2; exit 2 ;;
  esac
done
case "$PORT" in ''|*[!0-9]*) echo "factory-dashboard-stop: --port needs a number" >&2; exit 2 ;; esac
LAUNCHCTL="${FACTORY_DASHBOARD_LAUNCHCTL:-launchctl}"

# The pids listening on the port, on any address.
listeners() { lsof -nP -iTCP:"$PORT" -sTCP:LISTEN -t 2>/dev/null | sort -u; }
is_dashboard() { ps -o command= -p "$1" 2>/dev/null | grep -q 'factory-dashboard\.py'; }

did=0
if "$LAUNCHCTL" list "$LABEL" >/dev/null 2>&1; then
  if "$LAUNCHCTL" bootout "gui/$(id -u)/$LABEL" 2>/dev/null; then
    did=1
    echo "Stopped the dashboard job $LABEL. It starts again at your next login."
    echo "Start it now with: scripts/install-dashboard.sh"
  else
    echo "factory-dashboard-stop: launchctl could not unload $LABEL." >&2
    exit 1
  fi
fi

found=0; others=""
for pid in $(listeners); do
  if is_dashboard "$pid"; then
    found=1; did=1
    kill "$pid" 2>/dev/null
    for _ in $(seq 1 20); do kill -0 "$pid" 2>/dev/null || break; sleep 0.25; done
    if kill -0 "$pid" 2>/dev/null; then
      echo "factory-dashboard-stop: process $pid did not exit after SIGTERM; stop it with: kill -9 $pid" >&2
      exit 1
    fi
    echo "Stopped the dashboard (process $pid, port $PORT)."
  else
    others="$others $pid"
  fi
done
if [ -n "$others" ]; then
  echo "factory-dashboard-stop: port $PORT is also held by a program that is not the dashboard (pid$others); left alone." >&2
  [ "$found" = 1 ] || exit 1
fi
[ "$did" = 1 ] || echo "The dashboard is not running (nothing listens on port $PORT, and $LABEL is not loaded)."
exit 0
