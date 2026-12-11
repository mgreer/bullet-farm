#!/bin/bash
# Shared by the install-*.sh scripts: install files as they are on
# origin/main, not whatever the main checkout has. Source it; needs HERE (the
# scripts dir) set. Without src_prepare, src_cat reads the working tree.
SRC_MODE=tree
# Release mode: the engine folder is an unpacked release archive (it has a RELEASE file and no .git), not a clone. Then the
# installers use the files in that folder, run no git fetch on it and need no Node (the built page is in the archive).
IS_RELEASE=0
[ ! -f "${HERE:-/nonexistent}/../RELEASE" ] || IS_RELEASE=1
# The engine is the checkout this script lives in (a Bullet Farm clone). The project is the repo whose factory.yaml
# configures the factory: the engine checkout itself by default, or another repo given with --project <path>
# (or FACTORY_PROJECT). With --project, the installed copies come from the engine's origin/main and the project's
# path is recorded for the gate and the sync jobs; the gate also learns where the engine clone is (factory-engine).

# parse_install_args "$@": sets FROM_TREE (0|1), PROJECT (path or empty), SHARED_DIR (path or empty) and ACTION (the first
# other argument: --uninstall, --render or empty). Exits 2 on a bad --project or --factory-dir.
# --factory-dir <dir>: the shared factory dir of a multi-project gate (the one with projects.yaml and the gate). The sync
# scripts are installed there once for all projects, and this project's own state dir comes from its registry entry.
parse_install_args() {
  FROM_TREE=0; PROJECT="${FACTORY_PROJECT:-}"; ACTION=""; SHARED_DIR=""; REMOVE_SHARED=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --remove-shared-gate) REMOVE_SHARED=1 ;;
      --from-working-tree) FROM_TREE=1 ;;
      --project) PROJECT="${2:-}"; [ $# -gt 1 ] && shift ;;
      --project=*) PROJECT="${1#--project=}" ;;
      --factory-dir) SHARED_DIR="${2:-}"; [ $# -gt 1 ] && shift ;;
      --factory-dir=*) SHARED_DIR="${1#--factory-dir=}" ;;
      *) [ -n "$ACTION" ] || ACTION="$1" ;;
    esac
    shift
  done
  if [ -n "$SHARED_DIR" ]; then
    SHARED_DIR="${SHARED_DIR/#\~/$HOME}"
    if [ ! -f "$SHARED_DIR/projects.yaml" ]; then
      echo "--factory-dir: no projects.yaml in $SHARED_DIR. Give the factory dir the gate is installed in, and list the project in its projects.yaml first." >&2
      exit 2
    fi
    SHARED_DIR="$(cd "$SHARED_DIR" && pwd)"
  fi
  if [ -n "$PROJECT" ]; then
    if ! PROJECT="$(cd "$PROJECT" 2>/dev/null && git rev-parse --show-toplevel 2>/dev/null)"; then
      echo "--project: not a git repository. Give the path of the project's main checkout (the one with factory.yaml)." >&2
      exit 2
    fi
  fi
}

# src_prepare <from-working-tree: 0|1> <file under scripts/>...
# Fetches origin and switches src_cat to origin/main (or keeps the working tree
# for --from-working-tree), then reports what is being installed.
src_prepare() {
  local from_tree=$1; shift
  if [ "$IS_RELEASE" = 1 ]; then
    SRC_MODE=release
    echo "Installing from the release $(head -n 1 "$HERE/../VERSION" 2>/dev/null || echo unknown) in $(cd "$HERE/.." && pwd) (the files in that folder; no git fetch)."
    return 0
  fi
  local top; top="$(git -C "$HERE" rev-parse --show-toplevel)"
  if [ "$from_tree" = 1 ]; then
    SRC_MODE=tree
    echo "Installing from the working tree ($top), NOT origin/main (--from-working-tree)."
    return 0
  fi
  if ! git -C "$top" fetch -q origin; then
    echo "git fetch origin failed; nothing installed. Fix the network/remote, or use --from-working-tree to install the checkout's files." >&2
    exit 1
  fi
  SRC_MODE=origin
  echo "Installing from origin/main: $(git -C "$top" log -1 --format='%h %s' origin/main)"
  # The installer itself (this library, the config loader and the script that sourced it) must be what origin/main has:
  # old installer code would fill in newer templates and files wrongly. Update the clone first.
  local code=""
  for f in lib-install-source.sh factory-config.sh "$(basename "${BASH_SOURCE[1]:-$0}")"; do
    git -C "$top" diff --quiet origin/main -- "scripts/$f" 2>/dev/null || code="$code scripts/$f"
  done
  if [ -n "$code" ]; then
    echo "error: the installer code in $top differs from origin/main in:$code" >&2
    echo "       Installing now would run old installer logic on newer files. Nothing was installed." >&2
    echo "       Update the clone first:  git -C \"$top\" pull --ff-only   and run this again." >&2
    echo "       (To try installer changes that are not on origin/main yet, use --from-working-tree.)" >&2
    exit 1
  fi
  local f dirty=""
  for f in "$@"; do
    git -C "$top" diff --quiet origin/main -- "scripts/$f" 2>/dev/null || dirty="$dirty scripts/$f"
  done
  if [ -n "$dirty" ]; then
    echo "Note: the checkout at $top differs from origin/main in:$dirty"
    echo "      (behind origin/main, or local changes). The checkout was not changed."
  fi
}

# src_cat <file under scripts/>: the file's contents from the chosen source.
src_cat() {
  if [ "$SRC_MODE" = origin ]; then   # tree and release read the folder
    git -C "$HERE" show "origin/main:scripts/$1"
  else
    cat "$HERE/$1"
  fi
}

# src_install <file under scripts/> <dest>: install -m 755 from the chosen source.
src_install() {
  local tmp; tmp="$(mktemp)"
  if ! src_cat "$1" > "$tmp"; then rm -f "$tmp"; echo "could not read $1" >&2; exit 1; fi
  install -m 755 "$tmp" "$2"
  rm -f "$tmp"
  # <dir>/installed-from: one "<file> <origin|tree>" line per installed file, so `factory doctor` can say which files
  # came from a working tree (--from-working-tree) rather than origin/main.
  local rec; rec="$(dirname "$2")/installed-from"
  { grep -v "^$(basename "$2") " "$rec" 2>/dev/null || true; printf '%s %s\n' "$(basename "$2")" "$SRC_MODE"; } > "$rec.tmp" && mv "$rec.tmp" "$rec"
}

# install_config: reads factory.yaml for the installers and sets MAIN_REPO and the values the plist
# templates need: SLUG ENV_PREFIX LABEL_PREFIX DEST (state dir) LOG_DIR PATH_VALUE GATE_INTERVAL BOARD_INTERVAL
# KEY_SERVICE, plus ENGINE_REPO (the engine's main checkout). Needs HERE, FROM_TREE and PROJECT
# (parse_install_args). The main checkout is used even from a worktree.
# With --from-working-tree the project's own factory.yaml is read from its working tree, else origin/main's.
install_config() {
  local common top cfgtop
  if [ "$IS_RELEASE" = 1 ]; then
    ENGINE_REPO="$(cd "$HERE/.." && pwd)"; top="$ENGINE_REPO"
    if [ -z "${PROJECT:-}" ]; then
      echo "This is a release folder, not a project: say which project to install for with --project <path to its checkout>." >&2
      exit 2
    fi
  else
    common="$(git -C "$HERE" rev-parse --path-format=absolute --git-common-dir)"
    ENGINE_REPO="$(dirname "$common")"
    top="$(git -C "$HERE" rev-parse --show-toplevel)"
  fi
  if [ -n "${PROJECT:-}" ]; then
    # The project's main checkout, even when --project names one of its worktrees.
    MAIN_REPO="$(dirname "$(git -C "$PROJECT" rev-parse --path-format=absolute --git-common-dir)")"
    cfgtop="$PROJECT"
  else
    MAIN_REPO="$ENGINE_REPO"
    cfgtop="$top"
  fi
  PROJECT_STATE=""; REG_CONFIG=""
  [ "${ADOPT_SHARED_GATE:-0}" = 0 ] || adopt_shared_gate
  [ -z "${SHARED_DIR:-}" ] || registry_project
  if [ -n "$REG_CONFIG" ] && [ -z "${FACTORY_CONFIG:-}" ]; then FACTORY_CONFIG="$REG_CONFIG"; fi
  if [ "${FROM_TREE:-0}" = 1 ] && [ -z "${FACTORY_CONFIG:-}" ] && [ -f "$cfgtop/factory.yaml" ]; then FACTORY_CONFIG="$cfgtop/factory.yaml"; fi
  # shellcheck source=factory-config.sh
  . "$HERE/factory-config.sh"
  REPO="$MAIN_REPO" factory_bootstrap
  if [ -z "$BOOT_JSON" ]; then
    echo "No usable factory.yaml (needs yq: brew install yq). Fix it first; see docs/factory/config.schema.md." >&2
    exit 1
  fi
  SLUG="$BOOT_SLUG"
  ENV_PREFIX="${FACTORY_ENV_PREFIX:-$(printf '%s' "$SLUG" | tr '[:lower:]' '[:upper:]' | tr -c 'A-Z0-9' '_')}"
  LABEL_PREFIX="$(jq -r '.paths.launchd_prefix' <<< "$BOOT_JSON")"
  DEST="$BOOT_STATE_DIR"
  LOG_DIR="$BOOT_LOG_DIR"
  PATH_VALUE="$(jq -r '.paths.launchd_path' <<< "$BOOT_JSON" | sed -e "s|^~|$HOME|" -e "s|:~|:$HOME|g")"
  GATE_INTERVAL="$(jq -r '.limits.tick_seconds' <<< "$BOOT_JSON")"
  BOARD_INTERVAL="$(jq -r '.board.interval_seconds' <<< "$BOOT_JSON")"
  KEY_SERVICE="$(jq -r '.tracker.key_keychain_service' <<< "$BOOT_JSON")"
  [ -z "${SHARED_DIR:-}" ] || DEST="$SHARED_DIR"   # the shared scripts live in the factory dir
}

# adopt_shared_gate: for the sync installers (they set ADOPT_SHARED_GATE=1). Without --factory-dir, a project that the
# shared gate's registry lists still gets the registry's directories (shared scripts, the registry's state dir, the gate's
# status in the factory dir), whatever its factory.yaml says: a sync job on any other directory would not see the gate's
# change marker or its status. A project no gate lists is a single-project setup and is left alone.
adopt_shared_gate() {
  [ -z "${SHARED_DIR:-}" ] || return 0
  local p d
  for p in $(gate_jobs); do
    d=$(gate_dest "$p")
    [ -f "$d/projects.yaml" ] && registry_lists "$d/projects.yaml" "$MAIN_REPO" || continue
    SHARED_DIR="$(cd "$d" && pwd)"
    echo "This project is on the shared gate in $SHARED_DIR: using the registry's state dir and the shared scripts there (same as --factory-dir)." >&2
    return 0
  done
}

# registry_project (with --factory-dir): the project's entry in the shared registry decides where its state lives and
# which config file it uses. The scripts are installed in the shared dir (DEST) once for every project.
registry_project() {
  local entry slug st cfg
  entry=$(yq -o=json '.projects[]' "$SHARED_DIR/projects.yaml" 2>/dev/null | HOME="$HOME" jq -c --arg r "$MAIN_REPO" \
    'select(.repo | sub("^~"; env.HOME) | sub("/$"; "") == $r)' | head -n 1)
  if [ -z "$entry" ]; then
    echo "$MAIN_REPO is not listed in $SHARED_DIR/projects.yaml. Add it there first (see docs/factory/multi-project-rollout.md)." >&2
    exit 2
  fi
  slug=$(jq -r '.slug' <<< "$entry"); st=$(jq -r '.state_dir // empty' <<< "$entry"); cfg=$(jq -r '.config // empty' <<< "$entry")
  PROJECT_STATE="${st:-$SHARED_DIR/projects/$slug}"; PROJECT_STATE="${PROJECT_STATE/#\~/$HOME}"
  REG_CONFIG="${cfg/#\~/$HOME}"
}

# registry_log_dir <projects.yaml>: where a multi-project gate keeps its logs: global.log_dir, else the default.
# Keep the default in step with DEFAULT_GATE_LOG_DIR in factory-gate.sh.
registry_log_dir() {
  local v
  v=$(yq '.global.log_dir // ""' "$1" 2>/dev/null || true)
  v="${v/#\~/$HOME}"
  printf '%s' "${v:-$HOME/Library/Logs/bullet-farm-watcher}"
}

# label_guard <plist>: with --factory-dir, refuse to take over a launchd job that belongs to another project (two
# projects with the same launchd_prefix would otherwise replace each other's job).
label_guard() {
  [ -n "${SHARED_DIR:-}" ] && [ -f "$1" ] || return 0
  local other
  other=$(awk '/<key>FACTORY_REPO<\/key>/ { getline; gsub(/.*<string>|<\/string>.*/, ""); print; exit }' "$1")
  if [ -n "$other" ] && [ "$other" != "$MAIN_REPO" ]; then
    echo "$1 already belongs to $other. Give this project its own launchd_prefix in its factory.yaml (paths.launchd_prefix)." >&2
    exit 2
  fi
}

# render_plist <template under scripts/> <interval seconds> <label>: the template with its placeholders filled in.
render_plist() {
  local out left
  out=$(render_plist_raw "$@") || return 1
  left=$({ grep -oE '__[A-Z][A-Z_]*__' <<< "$out" || true; } | sort -u | tr '\n' ' ')   # grep exits 1 when nothing is left: the good case
  if [ -n "$left" ]; then
    echo "error: the launchd template $1 still has unfilled placeholders: $left" >&2
    echo "       Nothing was written. The installer is probably older than the template: update the clone (git pull --ff-only) and run it again." >&2
    return 1
  fi
  printf '%s\n' "$out"
}
render_plist_raw() {
  # __GATE_ENV__ (gate template only): FACTORY_REPO and FACTORY_ENV_PREFIX from GATE_ENV_REPO and GATE_ENV_PREFIX, each only
  # when set: a gate of the neutral factory dir belongs to no project and has neither.
  # __DEST__: where the installed scripts are. __STATE_DIR__: the project's state dir (DEST unless --factory-dir).
  # __GLOBAL_DIR__: where the gate keeps the Mac-wide files (its status). __CONFIG_ENV__: a FACTORY_CONFIG line, only when
  # the registry gives the project its own config file.
  src_cat "$1" | sed -e "s|__LABEL__|$3|g" -e "s|__INTERVAL__|$2|g" -e "s|__DEST__|$DEST|g" -e "s|__STATE_DIR__|${PROJECT_STATE:-$DEST}|g" \
    -e "s|__GLOBAL_DIR__|$DEST|g" -e "s|__LOG_DIR__|$LOG_DIR|g" \
    -e "s|__PORT__|${DASH_PORT:-}|g" -e "s|__REPO__|$MAIN_REPO|g" -e "s|__PATH__|$PATH_VALUE|g" -e "s|__ENV_PREFIX__|$ENV_PREFIX|g" \
  | awk -v cfg="${REG_CONFIG:-}" -v grepo="${GATE_ENV_REPO:-}" -v gpre="${GATE_ENV_PREFIX:-}" '
      /__CONFIG_ENV__/ { if (cfg != "") { print "    <key>FACTORY_CONFIG</key>"; print "    <string>" cfg "</string>" } next }
      /__GATE_ENV__/ {
        if (grepo != "") { print "    <key>FACTORY_REPO</key>"; print "    <string>" grepo "</string>" }
        if (gpre != "") { print "    <key>FACTORY_ENV_PREFIX</key>"; print "    <string>" gpre "</string>" }
        next }
      { print }'
}

# record_repos: tells the installed gate and sync jobs where the project (factory-repo) and, when it is a different
# repo, the engine clone (factory-engine) are. Without --project there is no factory-engine file: the engine is the project.
record_repos() {
  if [ "$IS_RELEASE" = 1 ] && [ -z "${SHARED_DIR:-}" ] && [ "${UPDATING_GATE:-0}" = 1 ]; then
    # A release is a new folder each time: updating the gate points it at this release (a clone never moves, so it is left alone).
    if [ "${NEUTRAL_GATE:-0}" = 1 ]; then printf '%s\n' "$ENGINE_REPO" > "$DEST/factory-repo"; rm -f "$DEST/factory-engine"
    else printf '%s\n' "$ENGINE_REPO" > "$DEST/factory-engine"; fi
    return 0
  fi
  [ -z "${SHARED_DIR:-}" ] && [ "${UPDATING_GATE:-0}" = 0 ] || return 0   # updating the shared gate keeps its files; the gate's install owns these files; a second project must not overwrite them
  if [ "${NEUTRAL_GATE:-0}" = 1 ]; then   # the neutral factory dir belongs to no project: factory-repo names the engine clone
    printf '%s\n' "$ENGINE_REPO" > "$DEST/factory-repo"; rm -f "$DEST/factory-engine"; return 0
  fi
  printf '%s\n' "$MAIN_REPO" > "$DEST/factory-repo"
  if [ "$ENGINE_REPO" != "$MAIN_REPO" ]; then printf '%s\n' "$ENGINE_REPO" > "$DEST/factory-engine"; else rm -f "$DEST/factory-engine"; fi
}

# ---- gate jobs: a Mac has one gate, the shared gate (BUL-28) ----
# The neutral home of the shared factory dir (BUL-41): a new install puts the gate here and every project's state in
# <factory dir>/projects/<slug>. The gate job has one fixed label, whichever project was installed first.
DEFAULT_FACTORY_DIR="$HOME/Library/Application Support/bullet-farm"
GATE_LABEL="com.bulletfarm.watcher-gate"
# Where the Mac records which factory folder owns the gate. A gate running from another folder starts nothing
# (factory-gate.sh and watcher-gate.sh check it). FACTORY_OWNER_FILE overrides it for tests.
OWNER_FILE="${FACTORY_OWNER_FILE:-$HOME/.factory/gate-owner}"

# gate_jobs: the launchd plists in ~/Library/LaunchAgents that run factory-gate.sh or watcher-gate.sh, one per line.
gate_jobs() {
  local p
  for p in "$HOME"/Library/LaunchAgents/*.plist; do
    [ -f "$p" ] || continue
    if grep -qE '<string>[^<]*/(factory|watcher)-gate\.sh</string>' "$p"; then printf '%s\n' "$p"; fi
  done
}
# gate_dest <plist>: the folder the job's gate scripts are installed in.
gate_dest() {
  { grep -oE '<string>[^<]*/(factory|watcher)-gate\.sh</string>' "$1" || true; } | head -n 1 | sed -e 's|<string>||' -e 's|</string>||' -e 's|/[^/]*$||'
}
# plist_value <plist> <key>: the value on the line after <key>KEY</key>.
plist_value() {
  awk -v k="<key>$2</key>" 'index($0, k) { getline; gsub(/^[^>]*>|<[^<]*$/, ""); print; exit }' "$1"
}
# registry_repos <projects.yaml>: the repo of every project, ~ expanded, no trailing slash.
registry_repos() {
  { yq '.projects[].repo' "$1" 2>/dev/null || true; } | sed -e "s|^~|$HOME|" -e 's|/$||'
}
# registry_lists <projects.yaml> <repo>: 0 when the registry lists the repo.
registry_lists() { registry_repos "$1" | grep -qxF "$2"; }
# gate_live_run <gate dir>: prints a description and returns 0 when a run holds the gate's lock.
gate_live_run() {
  local lock="$1/watcher.lock" pid
  [ -d "$lock" ] || return 1
  pid=$(cut -f1 "$lock/info" 2>/dev/null | head -n 1)
  { [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; } || return 1
  printf 'pid %s, log %s' "$pid" "$(cat "$lock/log" 2>/dev/null || echo unknown)"
}
# remove_gate_files <dir>: the installed gate scripts. State and logs are not touched.
remove_gate_files() {
  local f; for f in watcher-gate.sh factory-gate.sh run-summary.sh factory-config.sh lib-linear-token.sh render-prompt.sh render-prompt.jq factory-repo factory-engine; do rm -f "$1/$f"; done
}
# record_owner <dir>: this folder owns the gate on this Mac.
record_owner() { mkdir -p "$(dirname "$OWNER_FILE")"; printf '%s\n' "$1" > "$OWNER_FILE"; }

# ---- the dashboard: one job per Mac (BUL-23) ----
DASHBOARD_LABEL="com.bulletfarm.dashboard"
DASHBOARD_FILES="factory-dashboard.py dashboard/flow.py dashboard/configedit.py dashboard/setupflow.py"
# The page is built, not copied: dashboard_build runs npm over the front-end source (scripts/dashboard/web) and the
# installer puts the result in <factory dir>/dashboard/dist. dashboard/build-source records which source it was built from.
DASHBOARD_WEB="dashboard/web"
DASHBOARD_NODE_MAJOR=24
# dashboard_settings <factory dir>: sets DASH_ENABLED (true|false) and DASH_PORT. Both are Mac-wide: the registry's global:
# block when the factory dir has a registry, else the project's factory.yaml (BOOT_JSON, from install_config).
dashboard_settings() {
  local en="" port=""
  if [ -f "$1/projects.yaml" ]; then
    en=$(yq '.global.dashboard.enabled' "$1/projects.yaml" 2>/dev/null || true)
    port=$(yq '.global.dashboard.port' "$1/projects.yaml" 2>/dev/null || true)
  else
    en=$(jq -r '.dashboard.enabled' <<< "${BOOT_JSON:-null}" 2>/dev/null || true)
    port=$(jq -r '.dashboard.port' <<< "${BOOT_JSON:-null}" 2>/dev/null || true)
  fi
  case "$en" in false) DASH_ENABLED=false ;; *) DASH_ENABLED=true ;; esac
  case "$port" in ''|null) port=27272 ;; esac
  DASH_PORT="$port"
}
# port_in_use <port>: 0 when something accepts connections on 127.0.0.1:<port>.
port_in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

# dashboard_find_node: puts a Node 24 on PATH when there is one outside it (nvm, Homebrew). Returns 1 with NODE_PROBLEM set
# (what is wrong, and what to do) when there is no Node, or not Node 24.
dashboard_find_node() {
  local v c d major dirs=()
  NODE_PROBLEM=""
  d="${NVM_DIR:-$HOME/.nvm}"
  # Where a Node 24 may be that is not on PATH; FACTORY_DASHBOARD_NODE_DIRS (a space-separated list, may be empty) replaces them, for tests.
  for c in ${FACTORY_DASHBOARD_NODE_DIRS-"$d"/versions/node/v"$DASHBOARD_NODE_MAJOR".*/bin /opt/homebrew/opt/node@"$DASHBOARD_NODE_MAJOR"/bin /usr/local/opt/node@"$DASHBOARD_NODE_MAJOR"/bin}; do
    [ -x "$c/node" ] && dirs+=("$c")
  done
  major=""; command -v node >/dev/null 2>&1 && major="$(node --version 2>/dev/null | sed -e 's/^v//' -e 's/\..*//')"
  if [ "$major" != "$DASHBOARD_NODE_MAJOR" ] && [ ${#dirs[@]} -gt 0 ]; then PATH="${dirs[${#dirs[@]}-1]}:$PATH"; export PATH; fi
  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    NODE_PROBLEM="Node $DASHBOARD_NODE_MAJOR is not installed (the page is built with it; the running dashboard does not need Node). Install it with: brew install node@$DASHBOARD_NODE_MAJOR   (or: nvm install $DASHBOARD_NODE_MAJOR)"
    return 1
  fi
  v="$(node --version 2>/dev/null | sed 's/^v//')"
  if [ "${v%%.*}" != "$DASHBOARD_NODE_MAJOR" ]; then
    NODE_PROBLEM="Node $v is the wrong version: the page is built with Node $DASHBOARD_NODE_MAJOR. Install it with: brew install node@$DASHBOARD_NODE_MAJOR   (or: nvm install $DASHBOARD_NODE_MAJOR && nvm use $DASHBOARD_NODE_MAJOR)"
    return 1
  fi
  return 0
}

# dashboard_build <out dir>: builds the page from the chosen source (origin/main, or the working tree) in a temporary
# folder, with `npm ci --ignore-scripts`, and leaves the result in <out dir>/dist and the source id in <out dir>/source.
# Returns 1 with BUILD_PROBLEM set when it cannot; nothing outside the temporary folder and <out dir> is touched.
# The icons come from images/ (exported next to scripts/, where vite.config.ts reads them), so the build needs no copy of them
# in the web source. The id is the tree id of scripts/dashboard/web on origin/main ("tree" for a working tree), so `factory doctor` can
# compare it with what origin/main has now.
dashboard_build() {
  local out="$1" top tmp id log web="scripts/$DASHBOARD_WEB"
  BUILD_PROBLEM=""
  if [ "$IS_RELEASE" = 1 ]; then
    # A release carries the built page (scripts/dashboard/dist): no Node, no npm. The id is the release's version.
    if [ ! -f "$HERE/dashboard/dist/index.html" ]; then BUILD_PROBLEM="this release has no built page ($HERE/dashboard/dist/index.html). Download the release archive again."; return 1; fi
    rm -rf "$out"; mkdir -p "$out"
    cp -R "$HERE/dashboard/dist" "$out/dist"
    printf '%s release\n' "$(head -n 1 "$HERE/../VERSION")" > "$out/source"
    return 0
  fi
  top="$(git -C "$HERE" rev-parse --show-toplevel)"
  if ! dashboard_find_node; then BUILD_PROBLEM="$NODE_PROBLEM"; return 1; fi
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/dashboard-build.XXXXXX")"; log="$tmp/build.log"
  mkdir -p "$tmp/src/$web"
  if [ "$SRC_MODE" = origin ]; then
    if ! id="$(git -C "$HERE" rev-parse "origin/main:$web" 2>/dev/null)"; then
      rm -rf "$tmp"; BUILD_PROBLEM="origin/main has no $web. Run: git -C \"$top\" fetch origin"; return 1
    fi
    # Through a file, not a pipe: with `tar -cf - | tar -x` the reading tar can stop at the end of the archive while the writer
    # is still writing its padding, and the writer then fails ("tar: Write error"), now and then, more often on a busy machine.
    if ! { git -C "$top" archive -o "$tmp/web.tar" origin/main "$web" images && tar -x -C "$tmp/src" -f "$tmp/web.tar"; }; then rm -rf "$tmp"; BUILD_PROBLEM="could not export $web and images from origin/main"; return 1; fi
  else
    id=tree
    if ! { tar -C "$HERE/$DASHBOARD_WEB" --exclude node_modules -cf "$tmp/web.tar" . && tar -x -C "$tmp/src/$web" -f "$tmp/web.tar" && cp -R "$top/images" "$tmp/src/images"; }; then rm -rf "$tmp"; BUILD_PROBLEM="could not copy $web and images"; return 1; fi
  fi
  echo "Building the dashboard page with Node $(node --version) (npm ci --ignore-scripts, then npm run build)..."
  if ! ( cd "$tmp/src/$web" && npm ci --ignore-scripts --no-audit --no-fund >"$log" 2>&1 && npm run build >>"$log" 2>&1 ); then
    BUILD_PROBLEM="the page build failed. Last lines of its output:
$(tail -n 15 "$log" | sed 's/^/    /')
  Fix the cause and run this again. (If a dependency needs an install script, do not drop --ignore-scripts: report it on the issue.)"
    rm -rf "$tmp"; return 1
  fi
  if [ ! -f "$tmp/src/scripts/dashboard/dist/index.html" ]; then
    BUILD_PROBLEM="the build finished but made no index.html"; rm -rf "$tmp"; return 1
  fi
  rm -rf "$out"; mkdir -p "$out"
  cp -R "$tmp/src/scripts/dashboard/dist" "$out/dist"
  printf '%s %s\n' "$id" "$SRC_MODE" > "$out/source"
  rm -rf "$tmp"
  return 0
}
