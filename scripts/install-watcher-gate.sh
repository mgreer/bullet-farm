#!/bin/bash
# Install, update or remove the shared gate. A Mac has one gate: it serves every project in its projects.yaml and starts
# at most one run at a time. Names, paths and the interval come from factory.yaml, only for the first install.
#   scripts/install-watcher-gate.sh            install / update the shared gate
#   scripts/install-watcher-gate.sh --uninstall   remove it (refused while it serves other projects; see below)
#   scripts/install-watcher-gate.sh --uninstall --remove-shared-gate   remove it for every project
#   scripts/install-watcher-gate.sh --project <path>   use another repo's factory.yaml and checkout (this clone is its engine)
#   scripts/install-watcher-gate.sh --from-working-tree   install the checkout's files, not origin/main
# By default it fetches origin and installs the files as on origin/main.
# (the last is for testing a gate change before it is merged)
#
# The factory dir: a Mac with no gate gets ~/Library/Application Support/bullet-farm, the gate job com.bulletfarm.watcher-gate and
# every project's state in <factory dir>/projects/<slug>; no project owns the shared files.
#
# Gate jobs are found from the launchd plists that run factory-gate.sh or watcher-gate.sh:
#   - none: installs the shared gate in registry mode, creating projects.yaml with this project.
#   - a shared gate that lists this project: updates that gate in place (its label, folder, log folder and first-project
#     settings stay as they are), whichever project the installer runs from.
#   - a shared gate that does not list this project: changes nothing and says how to add it.
#   - any other gate job: removed with its installed scripts (state and logs are kept); refused while it has a live run.
# The folder that owns the gate is recorded in ~/.factory/gate-owner; a gate running from any other folder does nothing.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
FACTORY_BIN="$(printf '%q' "$(cd "$HERE/.." && pwd)/factory/bin/factory")"   # full path for the commands printed below
DOMAIN="gui/$(id -u)"
. "$HERE/lib-install-source.sh"
parse_install_args "$@"
if [ -n "$SHARED_DIR" ]; then
  echo "--factory-dir is for the board sync installer. The gate lives in the factory dir: add the project to its projects.yaml instead." >&2
  exit 2
fi
install_config
UPDATING_GATE=0; MAIN_PROJECT_REPO="$MAIN_REPO"; NEUTRAL_GATE=0; GATE_ENV_REPO=""; GATE_ENV_PREFIX=""

JOBS=$(gate_jobs)

if [ "$ACTION" = "--uninstall" ]; then
  # A gate with a live run is never removed, with or without --remove-shared-gate: nothing changes until the run ends.
  DIRS="$DEST"
  while IFS= read -r p; do [ -z "$p" ] || DIRS="$DIRS"$'\n'"$(gate_dest "$p")"; done <<< "$JOBS"
  while IFS= read -r d; do
    if live=$(gate_live_run "$d"); then
      echo "The gate in $d has a live run ($live). Nothing was removed." >&2
      echo "Wait for that run to finish, then run this again." >&2
      exit 1
    fi
  done <<< "$DIRS"
  if [ -z "$JOBS" ]; then
    remove_gate_files "$DEST"
    echo "No gate job found. Removed any gate scripts left in $DEST. (State and logs kept.)"
    exit 0
  fi
  if [ "$REMOVE_SHARED" = 0 ]; then
    while IFS= read -r p; do
      d=$(gate_dest "$p")
      others=""
      [ ! -f "$d/projects.yaml" ] || others=$(registry_repos "$d/projects.yaml" | grep -vxF "$MAIN_REPO" || true)
      if [ -n "$others" ]; then
        echo "The gate $(plist_value "$p" Label) in $d also serves other projects:" >&2
        printf '  %s\n' $others >&2
        echo "Nothing was removed. To stop only this project, delete its entry from $d/projects.yaml and uninstall its board sync job." >&2
        echo "To remove the gate for every project, run:  $0 --uninstall --remove-shared-gate" >&2
        exit 1
      fi
    done <<< "$JOBS"
  fi
  while IFS= read -r p; do
    d=$(gate_dest "$p"); label=$(plist_value "$p" Label)
    launchctl bootout "$DOMAIN/$label" 2>/dev/null || true
    rm -f "$p"
    remove_gate_files "$d"
    [ "$(cat "$OWNER_FILE" 2>/dev/null)" != "$d" ] || rm -f "$OWNER_FILE"
    echo "Removed the gate job $label. (State and logs kept in $d and $(registry_log_dir "$d/projects.yaml").)"
  done <<< "$JOBS"
  # With the last gate gone the dashboard has nothing to show: remove its job too (its logs stay).
  "$HERE/install-dashboard.sh" --uninstall ${PROJECT:+--project "$PROJECT"} || true
  exit 0
fi

# ---- decide, before anything changes: which gate is the shared one, and can the others go ----
PRIMARY=""; EXTRAS=""
if [ -n "$JOBS" ]; then
  best=0
  while IFS= read -r p; do
    d=$(gate_dest "$p"); score=1
    if [ -f "$d/projects.yaml" ]; then score=3
      [ "$(cat "$OWNER_FILE" 2>/dev/null)" != "$d" ] || score=4
    elif [ "$(plist_value "$p" FACTORY_REPO)" = "$MAIN_REPO" ]; then score=2; fi
    if [ "$score" -gt "$best" ]; then best=$score; PRIMARY="$p"; fi
  done <<< "$JOBS"
  while IFS= read -r p; do [ "$p" = "$PRIMARY" ] || EXTRAS="$EXTRAS$p"$'\n'; done <<< "$JOBS"
  EXTRAS="${EXTRAS%$'\n'}"
  PDEST=$(gate_dest "$PRIMARY")
  if [ -f "$PDEST/projects.yaml" ]; then
    if ! registry_lists "$PDEST/projects.yaml" "$MAIN_REPO"; then
      echo "The shared gate $(plist_value "$PRIMARY" Label) in $PDEST does not list this project ($MAIN_REPO). Nothing was changed." >&2
      echo "A Mac has one gate. Add the project to it:  $FACTORY_BIN init --project $(printf '%q' "$MAIN_REPO") --factory-dir $(printf '%q' "$PDEST")" >&2
      echo "(or add an entry with slug and repo to $PDEST/projects.yaml), then run this again." >&2
      exit 2
    fi
  elif [ -n "$(plist_value "$PRIMARY" FACTORY_REPO)" ] && [ "$(plist_value "$PRIMARY" FACTORY_REPO)" != "$MAIN_REPO" ]; then
    echo "The gate $(plist_value "$PRIMARY" Label) in $PDEST serves another project ($(plist_value "$PRIMARY" FACTORY_REPO)) and has no projects.yaml. Nothing was changed." >&2
    echo "A Mac has one gate. Create $PDEST/projects.yaml listing both projects (slug, repo, state_dir), then run this again." >&2
    exit 2
  fi
  if [ -n "$EXTRAS" ]; then
    while IFS= read -r p; do
      ed=$(gate_dest "$p")
      if live=$(gate_live_run "$ed"); then
        echo "Another gate job $(plist_value "$p" Label) (in $ed) has a live run ($live). Nothing was changed." >&2
        echo "Wait for that run to finish, then run this again: the extra gate will be removed." >&2
        exit 1
      fi
    done <<< "$EXTRAS"
  fi
  # Updating the shared gate: it keeps its own label, folder, log folder and first-project settings.
  UPDATING_GATE=1
  DEST="$PDEST"; PLIST="$PRIMARY"; LABEL="$(plist_value "$PRIMARY" Label)"
  # A gate of the neutral factory dir has no FACTORY_REPO and no FACTORY_ENV_PREFIX: it belongs to no project.
  GATE_ENV_REPO="$(plist_value "$PRIMARY" FACTORY_REPO)"; GATE_ENV_PREFIX="$(plist_value "$PRIMARY" FACTORY_ENV_PREFIX)"
  if [ -n "$GATE_ENV_REPO" ]; then MAIN_REPO="$GATE_ENV_REPO"; else NEUTRAL_GATE=1; fi
  PROJECT_STATE="$(plist_value "$PRIMARY" FACTORY_STATE_DIR)"; REG_CONFIG=""
  ENV_PREFIX="$GATE_ENV_PREFIX"
  PATH_VALUE="$(plist_value "$PRIMARY" PATH)"
  GATE_INTERVAL="$(plist_value "$PRIMARY" StartInterval)"
  LOG_DIR="$(plist_value "$PRIMARY" FACTORY_LOG_DIR)"
  if [ -f "$DEST/projects.yaml" ]; then LOG_DIR="$(registry_log_dir "$DEST/projects.yaml")"; fi
  # A gate whose state folder is apart from its scripts is updated as it is: the scripts go to $DEST, and when the gate has
  # no registry yet, the registry created below records the project with that state folder (its state stays where it is).
  echo "A gate is already installed: updating the shared gate $LABEL in $DEST (installed from project $MAIN_PROJECT_REPO)."
else
  # A new install: the factory dir has its own home, and no project owns the gate (BUL-41).
  LABEL="$GATE_LABEL"
  PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
  NEUTRAL_GATE=1; GATE_ENV_REPO=""; GATE_ENV_PREFIX=""
  DEST="$DEFAULT_FACTORY_DIR"; PROJECT_STATE="$DEST"
fi

if ! security find-generic-password -s "$KEY_SERVICE" >/dev/null 2>&1; then
  echo "Linear API key not found in the Keychain. Add it first:"
  echo "  security add-generic-password -s $KEY_SERVICE -a \"\$USER\" -w"
  exit 1
fi

if ! command -v yq >/dev/null 2>&1; then
  echo "yq not found. The gate reads factory.yaml with it. Install it first:  brew install yq"
  exit 1
fi

src_prepare "$FROM_TREE" watcher-gate.sh factory-gate.sh run-summary.sh factory-config.sh lib-linear-token.sh render-prompt.sh render-prompt.jq launchd-watcher-gate.plist

# Extra gate jobs go: the job and its installed scripts. State and logs stay.
if [ -n "$EXTRAS" ]; then
  while IFS= read -r p; do
    ed=$(gate_dest "$p"); elabel=$(plist_value "$p" Label); erepo=$(plist_value "$p" FACTORY_REPO)
    launchctl bootout "$DOMAIN/$elabel" 2>/dev/null || true
    rm -f "$p"
    [ "$ed" = "$DEST" ] || remove_gate_files "$ed"
    echo "Removed the extra gate job $elabel and its scripts in $ed. (State and logs kept.)"
    if [ -n "$erepo" ] && [ -f "$DEST/projects.yaml" ] && ! registry_lists "$DEST/projects.yaml" "$erepo"; then
      echo "Note: that gate served $erepo, which the shared gate does not list. Add it: $FACTORY_BIN init --project $(printf '%q' "$erepo") --factory-dir $(printf '%q' "$DEST")"
    fi
  done <<< "$EXTRAS"
fi

mkdir -p "$DEST" "$HOME/Library/LaunchAgents"
# No gate yet: it starts in registry mode, with this project and its current state dir.
if [ "$UPDATING_GATE" = 0 ] || [ ! -f "$DEST/projects.yaml" ]; then
  REG="$DEST/projects.yaml"
  [ -f "$REG" ] || echo "projects: []" > "$REG"
  if ! registry_lists "$REG" "$MAIN_PROJECT_REPO"; then
    # Neutral factory dir: no state_dir, so the project's state is <factory dir>/projects/<slug>. A gate that was installed
    # for one project keeps that project's state folder.
    ENTRY=$(jq -nc --arg s "$SLUG" --arg r "$MAIN_PROJECT_REPO" '{slug: $s, repo: $r}')
    if [ "$NEUTRAL_GATE" = 0 ]; then ENTRY=$(jq -c --arg st "$([ "$UPDATING_GATE" = 1 ] && [ -n "$PROJECT_STATE" ] && echo "$PROJECT_STATE" || echo "$DEST")" '. + {state_dir: $st}' <<< "$ENTRY"); fi
    if [ -n "${FACTORY_CONFIG:-}" ] && [ "$FACTORY_CONFIG" != "$MAIN_PROJECT_REPO/factory.yaml" ]; then ENTRY=$(jq -c --arg c "$FACTORY_CONFIG" '. + {config: $c}' <<< "$ENTRY"); fi
    yq -i ".projects += [$ENTRY]" "$REG"
    echo "Created the registry $REG with project $SLUG."
  fi
  LOG_DIR="$(registry_log_dir "$REG")"   # the gate's logs belong to the Mac, not to the project it was installed for
fi
mkdir -p "$LOG_DIR"
# A copy, so the job never depends on which branch the checkout is on.
src_install watcher-gate.sh "$DEST/watcher-gate.sh"
# launchd runs the driver; it runs the gate above once per project in projects.yaml.
src_install factory-gate.sh "$DEST/factory-gate.sh"
# the gate calls this helper from its own directory after each run.
src_install run-summary.sh "$DEST/run-summary.sh"
# the gate sources the config loader from its own directory; and finds the checkout here.
src_install factory-config.sh "$DEST/factory-config.sh"
src_install lib-linear-token.sh "$DEST/lib-linear-token.sh"
# the gate renders the prompt templates with these two, from its own directory.
src_install render-prompt.sh "$DEST/render-prompt.sh"
src_install render-prompt.jq "$DEST/render-prompt.jq"
record_repos
record_owner "$DEST"
PLIST_BODY=$(render_plist launchd-watcher-gate.plist "$GATE_INTERVAL" "$LABEL")   # rendered and checked before anything is written
launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
printf '%s\n' "$PLIST_BODY" > "$PLIST"
# bootstrap right after bootout sometimes fails with "Input/output error"; retry.
for attempt in 1 2 3 4 5; do
  if launchctl bootstrap "$DOMAIN" "$PLIST" 2>/dev/null; then break; fi
  if [ $attempt = 5 ]; then echo "launchctl bootstrap failed; try again in a few seconds"; exit 1; fi
  sleep 2
done
if [ "$UPDATING_GATE" = 1 ]; then echo "Updated the shared gate $LABEL in $DEST. It serves every project in $DEST/projects.yaml."
else echo "Installed the shared gate $LABEL in $DEST."; fi
echo "The gate checks Linear every $GATE_INTERVAL seconds."
echo "Logs: $LOG_DIR/ (gate.log, run-*.log)"
echo "Dry run: $(printf %q "$DEST/factory-gate.sh") --dry-run"

# The dashboard: one job per Mac, installed with the gate unless dashboard.enabled is false (the registry's global: block).
dashboard_settings "$DEST"
if [ "$DASH_ENABLED" = false ]; then
  echo "Dashboard: not installed (dashboard.enabled is false)."
elif [ "${FACTORY_SKIP_DASHBOARD_INSTALL:-}" = 1 ]; then
  # The dashboard's setup page runs `factory init`; reinstalling the dashboard now would restart it under that run.
  echo "Dashboard: left as it is (FACTORY_SKIP_DASHBOARD_INSTALL=1). Update it later with: $(printf %q "$HERE/install-dashboard.sh") --factory-dir $(printf %q "$DEST")"
else
  DASH_ARGS=(--factory-dir "$DEST")
  [ "$FROM_TREE" = 0 ] || DASH_ARGS+=(--from-working-tree)
  [ -z "$PROJECT" ] || DASH_ARGS+=(--project "$PROJECT")
  # A taken port does not undo the gate: it is reported and the rest of the install stands.
  # Exit 3 is "the page could not be built": the installed dashboard is untouched, and the gate install still succeeds.
  DRC=0; "$HERE/install-dashboard.sh" "${DASH_ARGS[@]}" || DRC=$?
  if [ "$DRC" = 3 ]; then
    echo "Warning: the dashboard was not installed or updated (see above). The gate is installed. Fix it and run $HERE/install-dashboard.sh." >&2
  elif [ "$DRC" != 0 ]; then
    echo "The dashboard was not installed (see above). The gate is installed. Fix it and run $HERE/install-dashboard.sh." >&2; exit 1
  fi
fi
