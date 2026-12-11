#!/bin/bash
# Install, update or remove the dashboard launchd job. A Mac has one dashboard, for every project: it starts at login and
# restarts if it dies. It listens on 127.0.0.1 and ::1 only: http://bulletfarm.localhost:<port>/ and http://127.0.0.1:<port>/.
# The port (default 27272) and whether it is installed (dashboard.enabled) are Mac-wide: the registry's global: block when
# there is a registry, else factory.yaml.
#   scripts/install-dashboard.sh            install / update
#   scripts/install-dashboard.sh --render   print the plist and exit (tests)
#   scripts/install-dashboard.sh --uninstall   (logs and state are left in place)
#   scripts/install-dashboard.sh --project <path>   use another repo's factory.yaml and checkout (this clone is its engine)
#   scripts/install-dashboard.sh --factory-dir <dir>   the factory dir with projects.yaml (default: the shared gate's, else the state dir)
#   scripts/install-dashboard.sh --from-working-tree   install the checkout's files, not origin/main
#   scripts/install-dashboard.sh --no-project   needs no factory.yaml: installs the dashboard for a Mac with no project and no gate
#                                yet (`factory setup`, BUL-75). The factory dir is the shared gate's, else the neutral default;
#                                the port is 27272. `factory init` adds the first project later.
# By default it fetches origin and installs the files as on origin/main. install-watcher-gate.sh runs this too.
# The page is built here with Node 24 (npm ci --ignore-scripts); the running dashboard does not need Node. Exit 3: the page
# could not be built (no Node 24, or the build failed); nothing was changed and the installed dashboard keeps working.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
DOMAIN="gui/$(id -u)"
. "$HERE/lib-install-source.sh"
NO_PROJECT=0; ARGS=()
for a in "$@"; do if [ "$a" = --no-project ]; then NO_PROJECT=1; else ARGS+=("$a"); fi; done
parse_install_args ${ARGS[@]+"${ARGS[@]}"}
if [ "$NO_PROJECT" = 1 ]; then
  # No project: the values install_config reads from a factory.yaml are the defaults of one.
  if [ "$IS_RELEASE" = 1 ]; then ENGINE_REPO="$(cd "$HERE/.." && pwd)"; else ENGINE_REPO="$(dirname "$(git -C "$HERE" rev-parse --path-format=absolute --git-common-dir)")"; fi
  MAIN_REPO="$ENGINE_REPO"; PROJECT_STATE=""; REG_CONFIG=""; BOOT_JSON=""; SLUG=""; ENV_PREFIX=""; LABEL_PREFIX=""
  GATE_INTERVAL=120; BOARD_INTERVAL=300; KEY_SERVICE=""
  DEST="${SHARED_DIR:-$DEFAULT_FACTORY_DIR}"
  LOG_DIR="$HOME/Library/Logs/bullet-farm-watcher"
  PATH_VALUE="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
else
  install_config
fi
LABEL="$DASHBOARD_LABEL"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

# The factory dir: --factory-dir, else the folder of the shared gate when it has a registry, else the state dir.
FDIR="${SHARED_DIR:-}"
if [ -z "$FDIR" ]; then
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    d=$(gate_dest "$p"); [ -f "$d/projects.yaml" ] || continue
    FDIR="$d"; break
  done <<< "$(gate_jobs)"
fi
[ -n "$FDIR" ] || FDIR="$DEST"
DEST="$FDIR"; PROJECT_STATE=""
if [ -f "$DEST/projects.yaml" ]; then LOG_DIR="$(registry_log_dir "$DEST/projects.yaml")"; fi
dashboard_settings "$DEST"
# FACTORY_SETUP_PORT: the port `factory setup` asked for, when the default is taken (and for tests); only with no project.
if [ "$NO_PROJECT" = 1 ] && [ -n "${FACTORY_SETUP_PORT:-}" ]; then DASH_PORT="$FACTORY_SETUP_PORT"; fi
case "$DASH_PORT" in ''|*[!0-9]*) echo "dashboard.port must be a whole number, got '$DASH_PORT'." >&2; exit 1 ;; esac
if [ "$DASH_PORT" -lt 1025 ] || [ "$DASH_PORT" -gt 49151 ]; then
  echo "dashboard.port $DASH_PORT is outside 1025 to 49151 (below 1025 needs admin rights; 49152 and up is macOS's temporary range)." >&2
  exit 1
fi

render() { render_plist launchd-dashboard.plist 0 "$LABEL"; }

if [ "$ACTION" = "--render" ]; then render; exit 0; fi

if [ "$ACTION" = "--uninstall" ]; then
  launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  rm -f "$PLIST"
  for f in $DASHBOARD_FILES; do rm -f "$DEST/$f"; done
  rm -f "$DEST/dashboard/installed-from" "$DEST/dashboard/index.html" "$DEST/dashboard/build-source"   # the record src_install keeps next to each copy
  rm -rf "$DEST/dashboard/dist"
  if [ -f "$DEST/installed-from" ]; then
    { grep -v '^factory-dashboard.py ' "$DEST/installed-from" || true; } > "$DEST/installed-from.tmp" && mv "$DEST/installed-from.tmp" "$DEST/installed-from"
  fi
  rmdir "$DEST/dashboard" 2>/dev/null || true
  echo "Removed the dashboard job $LABEL. (Logs and state kept.)"
  exit 0
fi

if [ "$DASH_ENABLED" = false ]; then
  echo "dashboard.enabled is false (in $([ -f "$DEST/projects.yaml" ] && echo "the registry's global: block" || echo factory.yaml)). Nothing was installed." >&2
  exit 1
fi

src_prepare "$FROM_TREE" $DASHBOARD_FILES launchd-dashboard.plist
PLIST_BODY=$(render)   # rendered and checked before anything is changed
# The page is built before anything is changed: when it cannot be, the installed dashboard is left as it is and still
# works (exit 3, which the gate installer reports as a warning).
BUILD_TMP="$(mktemp -d "${TMPDIR:-/tmp}/dashboard-out.XXXXXX")"; trap 'rm -rf "$BUILD_TMP"' EXIT
if ! dashboard_build "$BUILD_TMP/out"; then
  echo "The dashboard page could not be built, so the dashboard was NOT installed or updated:" >&2
  echo "  $BUILD_PROBLEM" >&2
  if [ -f "$DEST/dashboard/dist/index.html" ]; then echo "The dashboard that is installed keeps running as it is." >&2; fi
  exit 3
fi
# An update stops the old job first, so its own listener is not mistaken for another program's.
WAS_LOADED=0
if launchctl list "$LABEL" >/dev/null 2>&1; then WAS_LOADED=1; fi
launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
# bootstrap_job: bootstrap right after bootout sometimes fails with "Input/output error"; retry. Sets ERR on failure.
bootstrap_job() {
  local attempt
  for attempt in 1 2 3 4 5; do
    if ERR=$(launchctl bootstrap "$DOMAIN" "$PLIST" 2>&1); then return 0; fi
    [ $attempt = 5 ] || sleep "${FACTORY_DASHBOARD_RETRY_SLEEP:-2}"
  done
  return 1
}
# The old process can still hold the port for a moment after bootout: when the job was loaded, wait up to 10 seconds
# (40 checks, 0.25 s apart). With no job loaded, whatever holds the port is another program: refuse at once.
if [ "$WAS_LOADED" = 1 ]; then
  for _ in $(seq 1 "${FACTORY_DASHBOARD_PORT_CHECKS:-40}"); do
    port_in_use "$DASH_PORT" || break
    sleep 0.25
  done
fi
if port_in_use "$DASH_PORT"; then
  echo "Port $DASH_PORT is already in use by another program, so the dashboard was not installed." >&2
  echo "Free it, or set dashboard.port in the registry's global: block (or factory.yaml without a registry) and run this again." >&2
  echo "Find the program with:  lsof -nP -iTCP:$DASH_PORT -sTCP:LISTEN" >&2
  if [ "$WAS_LOADED" = 1 ] && [ -f "$PLIST" ]; then
    if bootstrap_job; then
      echo "The old dashboard job was loaded again." >&2
    else
      echo "The dashboard is stopped: the old job could not be loaded again ($ERR)." >&2
      echo "Start it with:  launchctl bootstrap $DOMAIN \"$PLIST\"   (after freeing port $DASH_PORT)" >&2
    fi
  fi
  exit 1
fi
mkdir -p "$DEST/dashboard" "$LOG_DIR" "$HOME/Library/LaunchAgents"
# With no project the dashboard still has to find the engine (the doctor, init and detection run from there): the factory-repo
# file names it, as for a gate with no project. An existing record is left alone.
if [ "$NO_PROJECT" = 1 ] && [ ! -f "$DEST/factory-repo" ] && [ ! -f "$DEST/factory-engine" ]; then printf '%s\n' "$ENGINE_REPO" > "$DEST/factory-repo"; fi
# Copies, so the job never depends on which branch the checkout is on.
for f in $DASHBOARD_FILES; do src_install "$f" "$DEST/$f"; done
# The built page: the new build goes in beside the old one and is swapped in, so the page is never half there.
rm -rf "$DEST/dashboard/dist.new" "$DEST/dashboard/dist.old"
cp -R "$BUILD_TMP/out/dist" "$DEST/dashboard/dist.new"
[ ! -d "$DEST/dashboard/dist" ] || mv "$DEST/dashboard/dist" "$DEST/dashboard/dist.old"
mv "$DEST/dashboard/dist.new" "$DEST/dashboard/dist"
rm -rf "$DEST/dashboard/dist.old" "$DEST/dashboard/index.html"
cp "$BUILD_TMP/out/source" "$DEST/dashboard/build-source"
printf '%s\n' "$PLIST_BODY" > "$PLIST"
if ! bootstrap_job; then
  echo "launchctl bootstrap failed: $ERR" >&2
  echo "Try again in a few seconds." >&2
  exit 1
fi
echo "Installed the dashboard job $LABEL. It starts at login and restarts if it stops."
echo "Dashboard: http://bulletfarm.localhost:$DASH_PORT/   (also http://127.0.0.1:$DASH_PORT/)"
echo "Factory dir: $DEST"
echo "Log: $LOG_DIR/dashboard.log"
