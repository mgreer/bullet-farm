#!/bin/bash
# factory upgrade: after pulling a new version of Bullet Farm, brings this Mac and every registered project up to date.
# Safe to run again: a second run changes no config and reports everything as current.
#
#   factory upgrade [--pull] [--dry-run] [--yes] [--from-working-tree] [--factory-dir <dir>]
#
#   --pull                run `git pull --ff-only` on the clone first (without it, upgrade never pulls)
#   --dry-run             list the migrations, installs and project updates; change nothing (nothing is fetched either)
#   --yes                 create missing tracker statuses and labels without asking
#   --from-working-tree   install this checkout's files, not origin/main (as for the installers)
#   --factory-dir <dir>   the factory dir (the one with projects.yaml); default: the shared gate's, else the default dir
#
# The steps, in order:
#   1. Check the clone (not behind origin/main, installer code the same), the tools, the registry and that no run is live.
#   2. Run pending config migrations (migrations/README.md). A failed one is undone and its project's later steps are skipped.
#   3. Reinstall the gate (which also installs the dashboard), the board sync, and remove any installed notes sync job and script (the notes sync no longer exists).
#   4. Update each project: hooks, .claude/settings.json (shown, never changed), missing tracker statuses and labels.
#   5. Run the doctor for each project.
# It ends with one summary and exits non-zero if any step or doctor check failed. It never commits or pushes.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ENGINE="$(cd "$HERE/.." && pwd)"
# shellcheck source=lib-factory-cli.sh
. "$HERE/lib-factory-cli.sh"
# shellcheck source=lib-install-source.sh
. "$HERE/lib-install-source.sh"   # gate_jobs, gate_dest, gate_live_run, DEFAULT_FACTORY_DIR

ORIG_ARGS=("$@")
PULL=0; DRY=0; YES=0; FROM_TREE=0; FDIR=""
while [ $# -gt 0 ]; do
  case "$1" in
    --pull) PULL=1; shift ;;
    --dry-run) DRY=1; shift ;;
    --yes|-y) YES=1; shift ;;
    --from-working-tree) FROM_TREE=1; shift ;;
    --factory-dir) FDIR="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) echo "factory upgrade: unknown argument $1" >&2; exit 2 ;;
  esac
done
FACTORY_BIN="$(printf '%q' "$ENGINE/factory/bin/factory")"
say() { printf '%s\n' "$*"; }
hr() { printf '\n== %s\n' "$*"; }
indent() { sed 's/^/     /'; }

# ---- the summary ----
S_CHANGED=""; S_CURRENT=""; S_SKIPPED=""; S_FAILED=""; S_TODO=""
changed() { S_CHANGED="$S_CHANGED$*"$'\n'; }
current() { S_CURRENT="$S_CURRENT$*"$'\n'; }
skipped() { S_SKIPPED="$S_SKIPPED$*"$'\n'; }
failed() { S_FAILED="$S_FAILED$*"$'\n'; say "   FAILED: $*"; }
todo() { S_TODO="$S_TODO$*"$'\n'; }
finish() {
  hr "Summary$([ $DRY = 1 ] && echo ' (dry run: nothing was changed)')"
  [ -z "$S_CHANGED" ] || { say "Changed:"; printf '%s' "$S_CHANGED" | sed 's/^/  - /'; }
  [ -z "$S_CURRENT" ] || { say "Already current:"; printf '%s' "$S_CURRENT" | sed 's/^/  - /'; }
  [ -z "$S_SKIPPED" ] || { say "Skipped:"; printf '%s' "$S_SKIPPED" | sed 's/^/  - /'; }
  [ -z "$S_FAILED" ] || { say "Failed:"; printf '%s' "$S_FAILED" | sed 's/^/  - /'; }
  [ -z "$S_TODO" ] || { say "Left to do by hand:"; printf '%s' "$S_TODO" | sed 's/^/  - /'; }
  if [ -n "$S_FAILED" ]; then say "factory upgrade: something failed (see above)"; exit 1; fi
  say "factory upgrade: done"
  exit 0
}
stop() { say "$*" >&2; exit 1; }

# ---- 1. the clone, the tools, the registry ----
hr "1. Checking the clone, the tools and the registry"
[ "$(uname -s)" = Darwin ] || stop "factory upgrade: this needs macOS (launchd and the Keychain). Linux is not supported."
for t in git jq yq; do command -v "$t" >/dev/null 2>&1 || stop "factory upgrade: $t not found (brew install $t)"; done
yq --version 2>&1 | grep -qi mikefarah || stop "factory upgrade: yq is not mikefarah's v4 (brew install yq)"
if [ $IS_RELEASE = 1 ]; then
  # An unpacked release: the files in this folder are what gets installed. Nothing is fetched or pulled.
  say "   release $(head -n 1 "$ENGINE/VERSION" 2>/dev/null) in $ENGINE (no git clone: installing the files in this folder)"
  [ $PULL = 0 ] || say "   --pull does nothing for a release: download the newer release, unpack it, and run its factory upgrade"
elif ! git -C "$ENGINE" rev-parse --git-dir >/dev/null 2>&1; then stop "factory upgrade: $ENGINE is not a git clone and has no RELEASE file (not an unpacked release)"
elif [ $FROM_TREE = 0 ]; then
  if [ $DRY = 0 ]; then
    git -C "$ENGINE" fetch -q origin || stop "factory upgrade: git fetch origin failed. Nothing was changed. Fix the network or the remote, or use --from-working-tree."
  else say "   dry run: not fetching; comparing with origin/main as last fetched"; fi
  git -C "$ENGINE" rev-parse --verify -q origin/main >/dev/null || stop "factory upgrade: no origin/main in $ENGINE. Nothing was changed."
  behind=$(git -C "$ENGINE" rev-list --count HEAD..origin/main 2>/dev/null || echo 0)
  git -C "$ENGINE" diff --quiet origin/main -- scripts migrations factory .claude/hooks 2>/dev/null; differs=$?
  if [ "$behind" -gt 0 ] || [ $differs -ne 0 ]; then
    if [ $PULL = 0 ]; then
      [ "$behind" -eq 0 ] || say "The clone $ENGINE is $behind commit(s) behind origin/main."
      [ $differs -eq 0 ] || say "The installer code in $ENGINE (scripts, migrations, factory, .claude/hooks) differs from origin/main."
      say "Nothing was changed. Update the clone, then run this again:"
      say "  git -C $(printf '%q' "$ENGINE") pull --ff-only"
      say "  (or run: $FACTORY_BIN upgrade --pull   to pull first; --from-working-tree to install this checkout's files)"
      exit 1
    fi
    if [ $DRY = 1 ]; then say "   dry run: would run git pull --ff-only in $ENGINE, then continue"
    else
      say "   git pull --ff-only in $ENGINE"
      git -C "$ENGINE" pull --ff-only || stop "factory upgrade: git pull --ff-only failed. Nothing else was changed."
      # the pull may have changed this very script: run the new one, without --pull
      NEWARGS=(); for a in ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}; do [ "$a" = --pull ] || NEWARGS+=("$a"); done
      exec /bin/bash "$ENGINE/scripts/factory-upgrade.sh" ${NEWARGS[@]+"${NEWARGS[@]}"}
    fi
  else say "   the clone is current with origin/main"; fi
else say "   --from-working-tree: installing this checkout's files, not origin/main"; fi

# the factory dir and its registry
[ -z "$FDIR" ] || FDIR="${FDIR/#\~/$HOME}"
if [ -z "$FDIR" ]; then
  for gp in $(gate_jobs); do
    gd=$(gate_dest "$gp")
    [ -f "$gd/projects.yaml" ] && { FDIR="$gd"; break; }
  done
fi
[ -n "$FDIR" ] || { [ -f "$DEFAULT_FACTORY_DIR/projects.yaml" ] && FDIR="$DEFAULT_FACTORY_DIR"; }
REG=""
P_SLUG=(); P_REPO=(); P_CFG=(); P_BAD=()
add_project() { P_SLUG+=("$1"); P_REPO+=("$2"); P_CFG+=("$3"); P_BAD+=(""); }
if [ -n "$FDIR" ]; then
  [ -f "$FDIR/projects.yaml" ] || stop "factory upgrade: no projects.yaml in $FDIR. --factory-dir is the dir of an installed factory."
  FDIR="$(cd "$FDIR" && pwd)"; REG="$FDIR/projects.yaml"
  while IFS=$'\t' read -r s r c; do
    [ -n "$s" ] || continue
    r="${r/#\~/$HOME}"; c="${c/#\~/$HOME}"; [ -n "$c" ] || c="$r/factory.yaml"
    add_project "$s" "$r" "$c"
  done < <(yq -o=json '.projects[]' "$REG" 2>/dev/null | jq -r '[.slug, .repo, (.config // "")] | @tsv')
  [ ${#P_SLUG[@]} -gt 0 ] || stop "factory upgrade: $REG lists no projects. Add one with: $FACTORY_BIN init"
  say "   registry $REG: ${P_SLUG[*]}"
else
  stop "factory upgrade: no projects.yaml found (no gate is installed, or none has a registry). Set up the first project with: $FACTORY_BIN init --project <repo>"
fi
if [ -z "$(gate_jobs)" ]; then
  failed "no gate is installed on this Mac. Set up the first project with: $FACTORY_BIN init --project <repo>"
  finish
fi
if live=$(gate_live_run "$FDIR"); then
  if [ $DRY = 1 ]; then say "   note: a run is live ($live); a real upgrade would wait"
  else
    say "A run is live in $FDIR ($live)." >&2
    say "Nothing was changed. Wait for it to finish, then run this again." >&2
    exit 1
  fi
fi
export FACTORY_ENGINE="${FACTORY_ENGINE:-$ENGINE}"

# ---- helpers ----
tracked_in() { git -C "$1" ls-files --error-unmatch -- "$2" >/dev/null 2>&1; }   # tracked_in <repo> <path relative to it>
# snap: a hash of each file an install leaves behind (scripts, plists, the page; not installed-from, which the installers reorder), to tell "updated" from "current"
snap() {
  { find "$FDIR" -maxdepth 1 -type f \( -name '*.sh' -o -name '*.jq' -o -name '*.py' \) -print0 2>/dev/null
    [ ! -d "$FDIR/dashboard" ] || find "$FDIR/dashboard" -type f -print0 2>/dev/null
    find "$HOME/Library/LaunchAgents" -maxdepth 1 -name '*.plist' -print0 2>/dev/null; } | LC_ALL=C sort -z | xargs -0 shasum -a 256 2>/dev/null
}
# run_install <label> <command...>: runs an installer, shows its output indented, says updated or current.
run_install() {
  local label="$1" before after out rc files; shift
  if [ $DRY = 1 ]; then say "   would run: $*"; skipped "$label: dry run, not installed"; return 0; fi
  before=$(snap)
  out=$("$@" 2>&1); rc=$?
  printf '%s\n' "$out" | indent
  LAST_INSTALL_OUT="$out"
  if [ $rc -ne 0 ]; then failed "$label (exit $rc)"; return 1; fi
  after=$(snap)
  if [ "$before" = "$after" ]; then current "$label"
  else
    files=$(diff <(printf '%s\n' "$before") <(printf '%s\n' "$after") | sed -n 's/^[<>] [0-9a-f]*  //p' | sort -u | sed "s|^$HOME/|~/|")
    say "   files that changed: $(printf '%s' "$files" | tr '\n' ' ')"
    changed "$label"
  fi
  return 0
}

# ---- 2. migrations ----
hr "2. Config migrations"
backup_files() {  # backup_files <scope> <config> <dir>: copies the files a migration may change into <dir>/files, one name per line in <dir>/list
  local scope="$1" cfg="$2" d="$3" f
  mkdir -p "$d/files"; : > "$d/list"
  case "$scope" in
    project-config) printf '%s\n' "$cfg" > "$d/list" ;;
    registry) printf '%s\n' "$REG" > "$d/list" ;;
    factory-dir) find "$FDIR" -maxdepth 1 -type f > "$d/list" ;;
  esac
  local n=0
  while IFS= read -r f; do
    n=$((n + 1)); [ -f "$f" ] && cp -p "$f" "$d/files/$n"
    printf '%s\n' "$f" >> "$d/map"
  done < "$d/list"
}
restore_files() {  # restore_files <dir> <scope> <cfg>: puts the files back; removes ones a factory-dir migration created
  local d="$1" n=0 f
  while IFS= read -r f; do
    n=$((n + 1))
    if [ -f "$d/files/$n" ]; then cp -p "$d/files/$n" "$f"; else rm -f "$f"; fi
  done < "$d/list"
  if [ "$2" = factory-dir ]; then
    while IFS= read -r f; do grep -qxF -- "$f" "$d/list" || rm -f "$f"; done < <(find "$FDIR" -maxdepth 1 -type f -newer "$d/list" 2>/dev/null)
  fi
}
show_diffs() {  # show_diffs <dir> <scope>: the diff of every file the migration changed; returns 1 when nothing changed
  local d="$1" n=0 f any=1 lost
  while IFS= read -r f; do
    n=$((n + 1))
    if [ -f "$d/files/$n" ] && [ -f "$f" ]; then
      if ! cmp -s "$d/files/$n" "$f"; then
        any=0; say "   changed $f (backup of the old file: $d/files/$n). Diff:"; diff -u -L "$f (before)" -L "$f (after)" "$d/files/$n" "$f" | indent
        case "$f" in *.yaml|*.yml)
          lost=$(grep -E '^[[:space:]]*#' "$d/files/$n" | grep -vxFf "$f" || true)
          [ -z "$lost" ] || say "   note: these comment lines are no longer in $f (a migration keeps comments; check the diff above):" ;;
        esac
        [ -z "${lost:-}" ] || printf '%s\n' "$lost" | indent
      fi
    elif [ -f "$f" ]; then any=0; say "   created $f"
    fi
  done < "$d/list"
  return $any
}
# run_migration <file> <slug or @mac> <config> <repo>: returns 0 when it ran (or was already done), 1 when it failed
run_migration() {
  local f="$1" subj="$2" cfg="$3" repo="$4" id scope bk out rc rel
  id=$(mig_id "$f"); scope=$(mig_scope "$f")
  if mig_done "$FDIR" "$id" "$subj"; then return 0; fi
  if [ $DRY = 1 ]; then say "   would run $id for $subj (changes: $scope)"; skipped "migration $id for $subj: dry run"; return 0; fi
  say "   running $id for $subj (changes: $scope)"
  bk=$(mktemp -d "${TMPDIR:-/tmp}/factory-migrate.XXXXXX")
  backup_files "$scope" "$cfg" "$bk"
  out=$(MIGRATE_ID="$id" MIGRATE_SLUG="$subj" MIGRATE_CONFIG="$cfg" MIGRATE_REPO="$repo" MIGRATE_FACTORY_DIR="$FDIR" MIGRATE_REGISTRY="$REG" /bin/bash "$f" 2>&1); rc=$?
  [ -z "$out" ] || printf '%s\n' "$out" | indent
  if [ $rc -ne 0 ]; then
    restore_files "$bk" "$scope"
    failed "migration $id for $subj failed (exit $rc); its file was restored and it stays pending"
    rm -rf "$bk"; return 1
  fi
  if show_diffs "$bk" "$scope"; then changed "migration $id for $subj"; else current "migration $id for $subj (nothing to change)"; fi
  mig_record "$FDIR" "$id" "$subj"
  if [ "$scope" = project-config ] && [ -n "$repo" ]; then
    case "$cfg" in "$repo"/*) rel="${cfg#"$repo"/}"
      if tracked_in "$repo" "$rel"; then
        todo "$cfg is tracked in $repo: migration $id changed the working tree only. Commit and merge the change before the gate reads it (the gate reads the config from origin/main). Nothing was committed or pushed."
        say "   $cfg is tracked in $repo: the change is in the working tree only. Commit it and get it merged before the gate reads it."
      fi ;;
    esac
  fi
  rm -rf "$bk"; return 0
}
MAC_FAILED=0
MIGS=$(mig_files "$ENGINE")
if [ -z "$MIGS" ]; then say "   no migrations in $ENGINE/migrations"
else
  npend=0
  while IFS= read -r mf; do
    [ -n "$mf" ] || continue
    if [ "$(mig_scope "$mf")" = project-config ]; then
      i=0
      while [ $i -lt ${#P_SLUG[@]} ]; do
        if [ -z "${P_BAD[$i]}" ] && ! mig_done "$FDIR" "$(mig_id "$mf")" "${P_SLUG[$i]}"; then
          npend=$((npend + 1))
          if [ ! -f "${P_CFG[$i]}" ]; then failed "${P_SLUG[$i]}: no factory.yaml at ${P_CFG[$i]}"; P_BAD[$i]=1
          elif ! run_migration "$mf" "${P_SLUG[$i]}" "${P_CFG[$i]}" "${P_REPO[$i]}"; then P_BAD[$i]=1; fi
        fi
        i=$((i + 1))
      done
    elif [ $MAC_FAILED = 0 ] && ! mig_done "$FDIR" "$(mig_id "$mf")" @mac; then
      npend=$((npend + 1))
      run_migration "$mf" @mac "" "" || MAC_FAILED=1
    fi
  done <<< "$MIGS"
  [ $npend -gt 0 ] || { say "   no migrations pending"; current "config migrations (none pending)"; }
fi
if [ $MAC_FAILED = 1 ]; then
  skipped "installs, project updates and doctor: a migration of the registry or factory dir failed"
  finish
fi
i=0; while [ $i -lt ${#P_SLUG[@]} ]; do
  [ -z "${P_BAD[$i]}" ] || skipped "${P_SLUG[$i]}: install, update and doctor steps (a step before them failed)"
  i=$((i + 1))
done

# remove_notes_sync <slug> <launchd prefix>: the notes sync no longer exists: unload and delete an installed job and its script.
remove_notes_sync() {
  local slug="$1" prefix="$2" plist script
  plist="$HOME/Library/LaunchAgents/$prefix.notes-sync.plist"
  if [ ! -f "$plist" ]; then say "   $slug: no notes sync job installed"; return 0; fi
  if [ $DRY = 1 ]; then say "   would unload and delete $plist and its script"; skipped "$slug notes sync removal: dry run"; return 0; fi
  script=$(grep -oE '<string>[^<]*/sync-notes\.sh</string>' "$plist" | head -n 1 | sed -e 's|<string>||' -e 's|</string>||')
  launchctl bootout "gui/$(id -u)/$prefix.notes-sync" 2>/dev/null || true
  rm -f "$plist"
  if [ -n "$script" ]; then rm -f "$script"; fi
  say "   $slug: removed the notes sync job ($prefix.notes-sync) and its script"
  changed "$slug notes sync job removed"
}

# ---- 3. launchd jobs ----
hr "3. Reinstalling the jobs"
ARGS=(); [ $FROM_TREE = 0 ] || ARGS+=(--from-working-tree)
first=-1; i=0; while [ $i -lt ${#P_SLUG[@]} ]; do [ -n "${P_BAD[$i]}" ] || { first=$i; break; }; i=$((i + 1)); done
if [ $first -lt 0 ]; then say "   no project is ready: nothing installed"
else
  say "-- the gate and the dashboard (shared, once)"
  LAST_INSTALL_OUT=""
  if FACTORY_CONFIG="${P_CFG[$first]}" run_install "the gate" "$HERE/install-watcher-gate.sh" --project "${P_REPO[$first]}" ${ARGS[@]+"${ARGS[@]}"}; then
    case "$LAST_INSTALL_OUT" in
      *"Dashboard: not installed"*) skipped "the dashboard: dashboard.enabled is false" ;;
      *"the dashboard was not installed or updated"*) failed "the dashboard page could not be built; the installed dashboard keeps running (see the output above)" ;;
      *"The dashboard was not installed"*) failed "the dashboard was not installed (see the output above)" ;;
      "") ;;
      *) say "   the dashboard job was installed with the gate" ;;
    esac
  fi
  i=0; while [ $i -lt ${#P_SLUG[@]} ]; do
    if [ -z "${P_BAD[$i]}" ]; then
      say "-- ${P_SLUG[$i]}: board sync"
      SYNC_ARGS=(--project "${P_REPO[$i]}"); SYNC_ARGS+=(--factory-dir "$FDIR"); SYNC_ARGS+=(${ARGS[@]+"${ARGS[@]}"})
      if ! fc_load "${P_CFG[$i]}" "${P_REPO[$i]}"; then
        failed "${P_SLUG[$i]}: ${P_CFG[$i]} is not valid ($(printf '%s' "$FC_PROBLEMS" | head -n 1)); no sync jobs installed for it"; P_BAD[$i]=1
      else
        FACTORY_CONFIG="${P_CFG[$i]}" run_install "${P_SLUG[$i]} board sync" "$HERE/install-board-sync.sh" ${SYNC_ARGS[@]+"${SYNC_ARGS[@]}"}
        remove_notes_sync "${P_SLUG[$i]}" "$(fc_get .paths.launchd_prefix)"
      fi
    fi
    i=$((i + 1))
  done
fi

# ---- 4. projects ----
hr "4. Updating the projects"
hook_src() {  # hook_src <name>: the engine's hook script, from the working tree or origin/main
  if [ $IS_RELEASE = 1 ] || [ $FROM_TREE = 1 ] || ! git -C "$ENGINE" cat-file -e "origin/main:.claude/hooks/$1" 2>/dev/null; then cat "$ENGINE/.claude/hooks/$1"
  else git -C "$ENGINE" show "origin/main:.claude/hooks/$1"; fi
}
# older_engine_hook <name> <file>: 0 when the file is exactly an earlier version of the engine's hook
older_engine_hook() {
  local c ref=origin/main
  [ $IS_RELEASE = 0 ] || return 1   # no history in a release: a hook that differs is left alone as customised
  [ $FROM_TREE = 0 ] && git -C "$ENGINE" rev-parse --verify -q origin/main >/dev/null || ref=HEAD
  for c in $(git -C "$ENGINE" log --format=%H "$ref" -- ".claude/hooks/$1" 2>/dev/null); do
    git -C "$ENGINE" show "$c:.claude/hooks/$1" 2>/dev/null | cmp -s - "$2" && return 0
  done
  return 1
}
update_hooks() {  # update_hooks <slug> <repo>
  local slug="$1" repo="$2" h dest tmp rel
  for h in block-main-push.sh block-main-push.py post-edit-format.sh stop-run-tests.sh; do
    dest="$repo/.claude/hooks/$h"; rel=".claude/hooks/$h"
    tmp=$(mktemp "${TMPDIR:-/tmp}/factory-hook.XXXXXX"); hook_src "$h" > "$tmp" 2>/dev/null || { rm -f "$tmp"; skipped "$slug hook $h: not found in the engine"; continue; }
    if [ ! -e "$dest" ]; then
      if [ $DRY = 1 ]; then say "   would install hook $rel"; else
        mkdir -p "$repo/.claude/hooks"; install -m 755 "$tmp" "$dest"; say "   installed hook $rel"; changed "$slug hook $h installed"
      fi
    elif cmp -s "$tmp" "$dest"; then say "   hook $rel is up to date"; current "$slug hook $h"
    elif older_engine_hook "$h" "$dest"; then
      if [ $DRY = 1 ]; then say "   would update hook $rel (it is an earlier engine version)"; else
        say "   hook $rel is an earlier engine version: updated. Diff:"; diff -u -L "$dest (yours)" -L "$rel (engine)" "$dest" "$tmp" | indent
        cat "$tmp" > "$dest"; changed "$slug hook $h updated"
      fi
    else
      say "   hook $rel differs from every engine version (customised): left alone. Diff (yours, engine's):"; diff -u -L "$dest (yours)" -L "$rel (engine)" "$dest" "$tmp" | indent
      skipped "$slug hook $h: customised, left alone"; todo "$repo: $rel is customised; merge the engine's changes by hand (diff above)"
    fi
    rm -f "$tmp"
  done
}
update_settings() {  # update_settings <slug> <repo>
  local slug="$1" set="$2/.claude/settings.json" want merged
  want=$(fc_settings_want)
  if [ ! -f "$set" ]; then
    if [ $DRY = 1 ]; then say "   would write $set"; else
      mkdir -p "$2/.claude"; jq . <<< "$want" > "$set"; say "   wrote $set with the factory hooks and the push deny rules"; changed "$slug .claude/settings.json written"
    fi
    return
  fi
  merged=$(fc_settings_merged "$set" "$want") || { say "   $set is not valid JSON; not touched"; skipped "$slug settings.json: not valid JSON"; todo "$set is not valid JSON: fix it, then add the factory hooks (see $FACTORY_BIN init)"; return; }
  if [ "$(jq -S . "$set")" = "$(jq -S . <<< "$merged")" ]; then say "   $set already has the factory hooks"; current "$slug settings.json"
  else
    say "   $set exists and is never overwritten. To add the factory hooks, apply this diff by hand:"
    diff -u "$set" <(jq . <<< "$merged") | indent
    skipped "$slug settings.json: needs entries (never overwritten)"; todo "$set: apply the diff shown above by hand"
  fi
}
# uncommitted_todo <repo>: every engine hook file and .claude/settings.json that is not ignored by git and is untracked or
# differs from HEAD (staged or not) goes on the to-do list once, whether or not this run changed it.
uncommitted_todo() {
  local repo="$1" rel st
  git -C "$repo" rev-parse --git-dir >/dev/null 2>&1 || return 0
  for rel in .claude/hooks/block-main-push.sh .claude/hooks/block-main-push.py .claude/hooks/post-edit-format.sh .claude/hooks/stop-run-tests.sh .claude/settings.json; do
    [ -e "$repo/$rel" ] || continue
    git -C "$repo" check-ignore -q -- "$rel" 2>/dev/null && continue
    grep -qF -- "$repo: $rel " <<< "$S_TODO" && continue   # already named (a customised hook): once is enough
    if ! tracked_in "$repo" "$rel"; then todo "$repo: new file $rel; add and commit it"; continue; fi
    git -C "$repo" cat-file -e "HEAD:$rel" 2>/dev/null || { todo "$repo: new file $rel (staged, not committed); commit it"; continue; }
    git -C "$repo" diff --quiet HEAD -- "$rel" 2>/dev/null || todo "$repo: $rel is changed; commit it"
  done
}
update_tracker() {  # update_tracker <slug>
  local slug="$1" ms ml ans errf
  errf=$(mktemp "${TMPDIR:-/tmp}/factory-upgrade-err.XXXXXX")
  if ! fc_tracker_load 2>"$errf"; then failed "$slug: could not read the tracker ($(head -n 1 "$errf")); statuses and labels not checked"; rm -f "$errf"; return; fi
  rm -f "$errf"
  ms=$(fc_missing_statuses); ml=$(fc_missing_labels)
  if [ -z "$ms$ml" ]; then say "   every tracker status and label in the config exists"; current "$slug tracker statuses and labels"; return; fi
  say "   missing in the tracker (team $(fc_get .tracker.team_key)):"
  [ -z "$ms" ] || printf '%s\n' "$ms" | sed 's/^/     status: /'
  [ -z "$ml" ] || printf '%s\n' "$ml" | sed 's/^/     label:  /'
  if [ $DRY = 1 ]; then skipped "$slug tracker: missing items listed, dry run"; return; fi
  if ! fc_can_create; then fc_create_by_hand_hint; todo "$slug: create the missing tracker statuses and labels in Linear by hand (the app token cannot)"; return; fi
  if [ $YES = 1 ]; then ans=y
  elif [ -t 0 ]; then printf '   Create them? [y/N] '; read -r ans
  else ans=n; fi
  case "$ans" in
    y|Y|yes) if fc_create_missing "$ms" "$ml"; then changed "$slug tracker statuses and labels created"; else failed "$slug: some tracker statuses or labels could not be created"; fi ;;
    *) say "   Not created."; skipped "$slug tracker: missing statuses or labels not created"; todo "$slug: create the missing tracker statuses and labels: $FACTORY_BIN upgrade --yes" ;;
  esac
}
i=0; while [ $i -lt ${#P_SLUG[@]} ]; do
  if [ -z "${P_BAD[$i]}" ]; then
    s="${P_SLUG[$i]}"; r="${P_REPO[$i]}"
    say "-- $s"
    if ! fc_load "${P_CFG[$i]}" "$r"; then failed "$s: ${P_CFG[$i]} is not valid ($(printf '%s' "$FC_PROBLEMS" | head -n 1))"; P_BAD[$i]=1
    elif [ ! -d "$r" ]; then failed "$s: $r does not exist"; P_BAD[$i]=1
    else
      update_hooks "$s" "$r"; update_settings "$s" "$r"; uncommitted_todo "$r"; update_tracker "$s"
    fi
  fi
  i=$((i + 1))
done

# ---- 5. doctor ----
hr "5. The doctor"
i=0; while [ $i -lt ${#P_SLUG[@]} ]; do
  if [ -z "${P_BAD[$i]}" ]; then
    s="${P_SLUG[$i]}"; say "-- $s"
    if [ $DRY = 1 ]; then say "   would run: $FACTORY_BIN doctor --config ${P_CFG[$i]} --factory-dir $FDIR"; skipped "$s doctor: dry run"
    else
      out=$("$ENGINE/factory/bin/factory" doctor --config "${P_CFG[$i]}" --factory-dir "$FDIR" 2>&1); rc=$?
      printf '%s\n' "$out" | indent
      if [ $rc -eq 0 ]; then current "$s doctor: all checks passed"; else failed "$s: the doctor found problems ($(grep -c '^FAIL' <<< "$out") check(s) failed)"; fi
    fi
  fi
  i=$((i + 1))
done
finish
