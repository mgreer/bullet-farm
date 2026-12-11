#!/bin/bash
# The multi-project gate driver. launchd runs this; it runs watcher-gate.sh (the per-project worker) once per project.
#
#   factory-gate.sh [--dry-run]
#
# It needs a registry (projects.yaml next to this script, or $FACTORY_REGISTRY); without a valid one it starts nothing
# and logs why once. The registry:
#
#   projects:
#     - slug: acme                       # [a-z0-9-]+, unique
#       repo: ~/git/acme                 # the project's checkout
#       config: /path/to/factory.yaml    # optional: default is the one the worker finds in the repo
#       state_dir: ~/somewhere           # optional: default <factory dir>/projects/<slug>
#
# Each tick it runs the worker for every project, starting at the one in next-project (a round-robin cursor). The
# run lock, the usage-limit back-off and the status file are shared (the factory dir, i.e. FACTORY_GLOBAL_DIR or this
# script's directory), so at most one run starts on the Mac: the first project with work takes the lock and the others
# see it held. When a worker starts a run it leaves a `launched` marker; the cursor then moves to the next project.
#
# Logs: the shared gate's logs (gate.log and every run log) go to global.log_dir, default
# ~/Library/Logs/bullet-farm-watcher. They belong to the Mac, not to the project the gate was first installed for, so the
# environment's FACTORY_LOG_DIR (which the installer derives from one project's config) is not used.
#
#   global:
#     log_dir: ~/Library/Logs/somewhere-else
#
# A missing or broken registry is logged once and the gate starts nothing; fix the file and the next tick runs again.
# Per-project state lives in <state_dir>; the first time a registry gives the project that held today's single
# state dir a default state_dir, today's per-project files are moved there once (see migrate_state).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WORKER="$HERE/watcher-gate.sh"
REGISTRY="${FACTORY_REGISTRY:-$HERE/projects.yaml}"
GLOBAL_DIR="${FACTORY_GLOBAL_DIR:-$HERE}"
OLD_STATE_DIR="${FACTORY_STATE_DIR:-$HERE}"      # where today's single state dir is (launchd sets it)
DEFAULT_GATE_LOG_DIR="$HOME/Library/Logs/bullet-farm-watcher"   # keep in step with lib-install-source.sh
LOG_DIR="$DEFAULT_GATE_LOG_DIR"   # until the registry says otherwise; see "Logs" above
DRY_RUN=0; [ "${1:-}" = "--dry-run" ] && DRY_RUN=1
# A gate job that records no project repo (FACTORY_REPO unset when launchd starts it) is a neutral gate: its factory-repo
# file names the engine clone. The worker is told, because the loop below sets FACTORY_REPO for each project (BUL-45).
NEUTRAL_GATE=0; [ -n "${FACTORY_REPO:-}" ] || NEUTRAL_GATE=1
ARGS=("$@")   # the script's own arguments, for use inside functions (an empty array is unset-safe in bash 3.2 only as below)

log() { mkdir -p "$LOG_DIR" 2>/dev/null; printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_DIR/gate.log"; [ $DRY_RUN = 1 ] && echo "$*"; return 0; }
expand() { case "$1" in "~") printf '%s' "$HOME";; "~/"*) printf '%s' "$HOME/${1#\~/}";; *) printf '%s' "$1";; esac; }
# Log a registry problem once per distinct message, then start nothing.
registry_problem() {
  mkdir -p "$GLOBAL_DIR" 2>/dev/null
  if [ "$(cat "$GLOBAL_DIR/registry-problem-seen" 2>/dev/null)" != "$1" ]; then
    log "registry: $1; starting nothing"
    [ $DRY_RUN = 0 ] && printf '%s\n' "$1" > "$GLOBAL_DIR/registry-problem-seen"
  fi
  exit 0
}

# One gate per Mac: the installer records the folder that owns it. A gate from any other folder starts no run and writes
# nothing to the tracker or to project state; it logs why once. --dry-run still works.
OWNER_FILE="${FACTORY_OWNER_FILE:-$HOME/.factory/gate-owner}"
OWNER=$(head -n 1 "$OWNER_FILE" 2>/dev/null || true)
[ -d "$OWNER" ] || OWNER=""   # a recorded folder that no longer exists owns nothing: this gate runs
if [ -n "$OWNER" ] && [ "$OWNER" != "$HERE" ] && [ "$(cd "$OWNER" 2>/dev/null && pwd -P)" != "$(cd "$HERE" && pwd -P)" ]; then
  MSG="not the gate for this Mac: $OWNER owns it (recorded in $OWNER_FILE) and this one runs from $HERE; starting nothing. Reinstall from the owning folder, or remove this gate job."
  if [ $DRY_RUN = 1 ]; then echo "$MSG (dry run continues)"
  else
    # the message goes to the shared log folder (the owner's registry global.log_dir, else the default), not to a project's
    SHARED_LOG=$(yq '.global.log_dir // ""' "$OWNER/projects.yaml" 2>/dev/null || true)
    LOG_DIR=$(expand "${SHARED_LOG:-$DEFAULT_GATE_LOG_DIR}")
    SEEN="$LOG_DIR/not-owner-seen"
    if ! grep -qxF "$HERE" "$SEEN" 2>/dev/null; then log "$MSG"; printf '%s\n' "$HERE" >> "$SEEN"; fi
    exit 0
  fi
fi

[ -f "$REGISTRY" ] || { msg="no registry at $REGISTRY"; registry_problem "$msg"; }
command -v yq >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || { msg="yq or jq not found"; registry_problem "$msg"; }
REG=$(yq -o=json '.' "$REGISTRY" 2>/dev/null) || { msg="$REGISTRY is not valid YAML"; registry_problem "$msg"; }
BAD=$(jq -r '
  if (.projects | type) != "array" or (.projects | length) == 0 then "projects must be a non-empty list"
  elif (.projects | all(.slug | type == "string" and test("^[a-z0-9-]+$")) | not) then "every project needs a slug of [a-z0-9-]+"
  elif (.projects | all(.repo | type == "string" and length > 0) | not) then "every project needs a repo"
  elif ((.projects | map(.slug)) | (unique | length) != length) then "project slugs must be unique"
  else empty end' <<< "$REG" 2>/dev/null) || BAD="registry is not readable"
[ -z "$BAD" ] || registry_problem "$BAD"
REG_LOG_DIR=$(jq -r '.global.log_dir // empty | select(type == "string")' <<< "$REG" 2>/dev/null || true)
LOG_DIR=$(expand "${REG_LOG_DIR:-$DEFAULT_GATE_LOG_DIR}")
[ -f "$GLOBAL_DIR/registry-problem-seen" ] && [ $DRY_RUN = 0 ] && { rm -f "$GLOBAL_DIR/registry-problem-seen"; log "registry: ok again"; }

# One line per project: slug, repo, config, state_dir ("-" for none), all with ~ expanded.
LINES=$(jq -r '.projects[] | [.slug, .repo, (.config // "-"), (.state_dir // "-")] | @tsv' <<< "$REG")
SLUGS=(); REPOS=(); CONFIGS=(); STATES=(); EXPLICIT=()
while IFS=$'\t' read -r slug repo cfg st; do
  SLUGS+=("$slug"); REPOS+=("$(expand "$repo")")
  if [ "$cfg" = "-" ]; then CONFIGS+=(""); else CONFIGS+=("$(expand "$cfg")"); fi
  if [ "$st" = "-" ]; then STATES+=("$GLOBAL_DIR/projects/$slug"); EXPLICIT+=(0); else STATES+=("$(expand "$st")"); EXPLICIT+=(1); fi
done <<< "$LINES"
N=${#SLUGS[@]}

# migrate_state <index>: the per-project files of today's single state dir move to the project's own state dir, once.
# Only for the project whose repo today's gate was installed for (factory-repo), only with a default state_dir,
# never while a run holds the lock (a run writes into its state dir when it ends), and never over an existing file.
PER_PROJECT_FILES="last-launch finish-state finish-pending upkeep-state linear-changed board-all.json board-history.json board-issues.json config.json config.lastgood.json config-slug-logged config-problems-seen render render-error-seen scripts-outdated-seen models-last-good.json models-error-seen models.local.yaml runs.jsonl out write-errors park-stuck park-failures scripts-outdated-seen"
migrate_state() {
  local i=$1 dest=${STATES[$1]} recorded f moved=0 skipped=""
  [ "${EXPLICIT[$i]}" = 0 ] || return 0
  [ -e "$dest/.migrated" ] && return 0
  [ "$OLD_STATE_DIR" != "$dest" ] || return 0
  recorded=$(head -n 1 "$HERE/factory-repo" 2>/dev/null)
  [ -n "$recorded" ] && [ "$recorded" = "${REPOS[$i]}" ] || return 0
  [ ! -d "$GLOBAL_DIR/watcher.lock" ] || return 0
  [ $DRY_RUN = 0 ] || { log "migrate: would move today's per-project files from $OLD_STATE_DIR to $dest"; return 0; }
  mkdir -p "$dest"
  for f in $PER_PROJECT_FILES; do
    [ -e "$OLD_STATE_DIR/$f" ] || continue
    if [ -e "$dest/$f" ]; then skipped="$skipped $f"; continue; fi
    mv "$OLD_STATE_DIR/$f" "$dest/$f" && moved=$((moved + 1))
  done
  date -u +%Y-%m-%dT%H:%M:%SZ > "$dest/.migrated"
  log "migrate: moved $moved file(s) of ${SLUGS[$i]} from $OLD_STATE_DIR to $dest${skipped:+; left (already there):$skipped}"
}

START=0
CURSOR=$(cat "$GLOBAL_DIR/next-project" 2>/dev/null || true)
if [ -n "$CURSOR" ]; then for ((i = 0; i < N; i++)); do [ "${SLUGS[$i]}" = "$CURSOR" ] && START=$i; done; fi

for ((k = 0; k < N; k++)); do
  i=$(( (START + k) % N ))
  slug=${SLUGS[$i]}
  [ -d "${REPOS[$i]}" ] || { log "registry: $slug: repo ${REPOS[$i]} not found; skipped"; continue; }
  migrate_state "$i"
  [ $DRY_RUN = 1 ] && echo "== $slug =="
  rm -f "$GLOBAL_DIR/launched"
  (
    export FACTORY_REPO="${REPOS[$i]}" FACTORY_STATE_DIR="${STATES[$i]}" FACTORY_GLOBAL_DIR="$GLOBAL_DIR" FACTORY_LOG_DIR="$LOG_DIR"
    export FACTORY_ENV_PREFIX="$(printf '%s' "$slug" | tr '[:lower:]' '[:upper:]' | tr -c 'A-Z0-9\n' '_')"
    export FACTORY_LOG_TAG="$slug"
    if [ "$NEUTRAL_GATE" = 1 ]; then export FACTORY_NEUTRAL_GATE=1; else unset FACTORY_NEUTRAL_GATE; fi
    if [ -n "${CONFIGS[$i]}" ]; then export FACTORY_CONFIG="${CONFIGS[$i]}"; else unset FACTORY_CONFIG; fi
    /bin/bash "$WORKER" ${ARGS[@]+"${ARGS[@]}"}
  )
  if [ -s "$GLOBAL_DIR/launched" ]; then
    rm -f "$GLOBAL_DIR/launched"
    [ $DRY_RUN = 0 ] && printf '%s\n' "${SLUGS[$(( (i + 1) % N ))]}" > "$GLOBAL_DIR/next-project"
  fi
done
exit 0
