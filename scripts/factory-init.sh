#!/bin/bash
# factory init: sets a project up for Bullet Farm on this Mac. Safe to run again: a second run changes nothing.
# Design: "Portability checklist and `factory doctor`" in docs/factory/config.schema.md.
#
#   factory init [--project <repo path>] [--config <factory.yaml>] [--factory-dir <dir>] [--yes] [--from-working-tree]
#                [--name N] [--slug S] [--github owner/repo] [--team-key KEY] [--branch-prefix P] [--owner "Full Name"]
#                [--default-branch B] [--install-cmd C] [--test-cmd C] [--lint-cmd C] [--print-config]
#
# What it does, in this order (each step says what it did, or that it was already done):
#   1. A starter factory.yaml with the required keys, when the project has none. In a terminal with no value flags it asks
#      for each value with a detected default (scripts/factory-detect.sh), shows the config and asks before writing it.
#      With flags, or with no terminal, flags fill it in; unfilled values say CHANGE-ME and init stops so you can edit the file.
#   2. The state dir, log dir.
#   3. The registry entry in <factory dir>/projects.yaml.
#   4. The hook scripts in <repo>/.claude/hooks and the hook entries in <repo>/.claude/settings.json. An existing
#      settings.json is never changed: init prints the diff it would make.
#   5. Missing tracker statuses and labels: it lists them and asks first (--yes answers for you; with no terminal and no
#      --yes it only lists them).
#   6. The launchd jobs: the gate (first project only), and the board sync.
# With no gate on this Mac the first project creates the factory dir ~/Library/Application Support/bullet-farm and its state
# goes to <factory dir>/projects/<slug>, like every other project's.
# --factory-dir <dir>: add this project to a factory that is already installed there (a second project): the gate is
# not installed again; the project's board sync uses the shared scripts in that dir.
# --from-working-tree: install the engine files of this checkout, not origin/main (to try a change first).
# --print-config prints the config init would write (or the project's existing one) and changes nothing: the dashboard's setup
# page shows it before it runs init (BUL-75). The --*-cmd flags set the commands the starter config saves.
# Needs Linear credentials in the Keychain before it installs anything: the app's client ID and secret
# (<tracker.app_keychain_service>-client), or an older install's personal key (tracker.key_keychain_service).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ENGINE="$(cd "$HERE/.." && pwd)"
# shellcheck source=lib-factory-cli.sh
. "$HERE/lib-factory-cli.sh"
# shellcheck source=lib-install-source.sh
. "$HERE/lib-install-source.sh"   # gate_jobs, gate_dest: finding the shared gate

REPO_ARG=""; CONFIG="${FACTORY_CONFIG:-}"; FDIR=""; YES=0; FROM_TREE=0; PRINT=0
S_NAME=""; S_SLUG=""; S_GITHUB=""; S_TEAM=""; S_PREFIX=""; S_OWNER=""; S_BRANCH=""; C_INSTALL=""; C_TEST=""; C_LINT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --project) REPO_ARG="${2:-}"; shift 2 ;;
    --config) CONFIG="${2:-}"; shift 2 ;;
    --factory-dir) FDIR="${2:-}"; shift 2 ;;
    --yes|-y) YES=1; shift ;;
    --from-working-tree) FROM_TREE=1; shift ;;
    --name) S_NAME="${2:-}"; shift 2 ;;
    --slug) S_SLUG="${2:-}"; shift 2 ;;
    --github) S_GITHUB="${2:-}"; shift 2 ;;
    --team-key) S_TEAM="${2:-}"; shift 2 ;;
    --branch-prefix) S_PREFIX="${2:-}"; shift 2 ;;
    --owner) S_OWNER="${2:-}"; shift 2 ;;
    --default-branch) S_BRANCH="${2:-}"; shift 2 ;;
    --install-cmd) C_INSTALL="${2:-}"; shift 2 ;;
    --test-cmd) C_TEST="${2:-}"; shift 2 ;;
    --lint-cmd) C_LINT="${2:-}"; shift 2 ;;
    --print-config) PRINT=1; shift ;;
    -h|--help) sed -n '2,27p' "$0"; exit 0 ;;
    *) echo "factory init: unknown argument $1" >&2; exit 2 ;;
  esac
done
die() { echo "factory init: $*" >&2; exit 1; }
say() { printf '%s\n' "$*"; }
# Commands printed in messages use this script's own place, so they run from any folder (not BF_HOME, not PATH),
# and every path is escaped (%q) so it can be pasted.
FACTORY_BIN="$(printf '%q' "$ENGINE/factory/bin/factory")"
init_again() { printf '%s init --project %q --config %q' "$FACTORY_BIN" "$REPO" "$CONFIG"; }
doctor_cmd() { printf '%s doctor --config %q' "$FACTORY_BIN" "$CONFIG"; }

[ "$(uname -s)" = Darwin ] || die "this needs macOS (launchd and the Keychain). Linux is not supported."
command -v yq >/dev/null 2>&1 || die "yq not found (brew install yq)"
command -v jq >/dev/null 2>&1 || die "jq not found (brew install jq)"

[ -n "$REPO_ARG" ] || REPO_ARG=$(git rev-parse --show-toplevel 2>/dev/null) || REPO_ARG="$ENGINE"
REPO=$(cd "$REPO_ARG" 2>/dev/null && git rev-parse --show-toplevel 2>/dev/null) || die "$REPO_ARG is not a git repository. Give the project's checkout with --project."
# the main checkout, even when given one of its worktrees
REPO=$(dirname "$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir)")
[ -n "$CONFIG" ] || CONFIG="$REPO/factory.yaml"
CONFIG="${CONFIG/#\~/$HOME}"
[ -z "$FDIR" ] || FDIR="${FDIR/#\~/$HOME}"

# ---- 1. starter factory.yaml ----
# Asks for each value (a detected default on Enter) when there is a terminal and no value flag was given; with flags, or
# with no terminal, it fills in what it can and leaves CHANGE-ME for the rest, as before. FACTORY_INIT_ASK=1 asks
# without a terminal (tests). The guesses come from factory-detect.sh.
ASK=0
if [ $PRINT = 0 ] && [ ! -f "$CONFIG" ] && [ -z "$S_NAME$S_SLUG$S_GITHUB$S_TEAM$S_PREFIX$S_OWNER" ] && { [ -t 0 ] || [ "${FACTORY_INIT_ASK:-}" = 1 ]; }; then ASK=1; fi
# ask <label> <default> [help]: prints the answer; an empty default makes the answer required.
ask() {
  local ans
  while :; do
    if [ -n "$2" ]; then printf '  %s [%s]: ' "$1" "$2" >&2; else printf '  %s: ' "$1" >&2; fi
    IFS= read -r ans || die "no answer to '$1' (input ended)"
    ans="${ans:-$2}"
    [ -n "$ans" ] && { printf '%s' "$ans"; return 0; }
    printf '    %s\n' "${3:-A value is needed.}" >&2
  done
}
# ask_cmd <label> <detected>: offered when it was detected, asked for when it was not (Enter leaves it out); never invented.
ask_cmd() {
  local ans
  if [ -n "$2" ]; then printf '  %s command [%s]: ' "$1" "$2" >&2; else printf '  %s command (could not be guessed; Enter to leave it out): ' "$1" >&2; fi
  IFS= read -r ans || die "no answer to '$1 command' (input ended)"
  printf '%s' "${ans:-$2}"
}
ask_values() {
  local det lin app_svc pick n ntm
  det=$("$HERE/factory-detect.sh" --project "$REPO") || die "could not look at $REPO"
  say "Setting up $REPO. Press Enter to accept the value in [brackets]."
  S_NAME=$(ask "Project name" "$(jq -r .name <<< "$det")") || exit 1
  S_SLUG=$(ask "Slug (short, lower case; names the Keychain items and state)" "$(jq -r .slug <<< "$det")") || exit 1
  S_GITHUB=$(ask "GitHub repo (owner/name)" "$(jq -r '.github // empty' <<< "$det")" "No 'origin' remote was found. Give owner/name.") || exit 1
  S_BRANCH=$(ask "Default branch" "$(jq -r '.default_branch // empty' <<< "$det")") || exit 1
  lin=$("$HERE/factory-detect.sh" --project "$REPO" --slug "$S_SLUG" --linear | jq -c .linear)
  app_svc=$(jq -r .app_service <<< "$lin")
  ntm=$(jq '.teams | length' <<< "$lin")
  if [ "$ntm" -gt 0 ]; then
    say "  Linear teams in your workspace:"
    jq -r '.teams | to_entries[] | "    \(.key + 1). \(.value.key)  \(.value.name)"' <<< "$lin"
    while :; do
      pick=$(ask "Team (number or key)" "$([ "$ntm" = 1 ] && echo 1)") || exit 1
      n=$(jq -r --arg p "$pick" '(.teams | to_entries | map(select((.key + 1 | tostring) == $p or (.value.key | ascii_downcase) == ($p | ascii_downcase))) | .[0].value.key) // empty' <<< "$lin")
      [ -n "$n" ] && break
      say "    No such team. Give a number from the list or a team key."
    done
    S_TEAM="$n"
  else
    say "  No working Linear credentials are in the Keychain, so the teams cannot be listed. To store the app's <client id>:<client secret>:"
    say "    security add-generic-password -s $app_svc-client -a \"\$USER\" -w"
    S_TEAM=$(ask "Linear team key (for example ENG)" "" "The team key is the prefix of your issue numbers.") || exit 1
  fi
  S_OWNER=$(ask "Owner name" "$(jq -r '.owner // empty' <<< "$lin")" "The owner's full name, as in Linear.") || exit 1
  say "  Commands the agents run in this repo (detected: $(jq -r .commands.kind <<< "$det")):"
  C_INSTALL=$(ask_cmd "Install" "$(jq -r '.commands.install // empty' <<< "$det")") || exit 1
  C_TEST=$(ask_cmd "Test" "$(jq -r '.commands.test // empty' <<< "$det")") || exit 1
  C_LINT=$(ask_cmd "Lint" "$(jq -r '.commands.lint // empty' <<< "$det")") || exit 1
}
# starter_yaml: the config text, from the S_* and C_* variables
yq_str() { jq -nc --arg v "$1" '$v'; }   # a double-quoted, escaped YAML scalar
starter_yaml() {
  local br="" cmds=""
  { [ -z "$S_BRANCH" ] || [ "$S_BRANCH" = main ]; } || br=$(printf '\n  default_branch: %s' "$(yq_str "$S_BRANCH")")
  if [ -n "$C_INSTALL$C_TEST$C_LINT" ]; then
    cmds=$(printf '\ncommands:')
    [ -z "$C_INSTALL" ] || cmds+=$(printf '\n  install: [%s]' "$(jq -nc --arg c "$C_INSTALL" '$c')")
    if [ -n "$C_TEST$C_LINT" ]; then
      cmds+=$(printf '\n  packages:\n    - name: app\n      match: ".*"')
      [ -z "$C_TEST" ] || cmds+=$(printf '\n      test: %s' "$(jq -nc --arg c "$C_TEST" '$c')")
      [ -z "$C_LINT" ] || cmds+=$(printf '\n      lint: %s' "$(jq -nc --arg c "$C_LINT" '$c')")
    fi
  fi
  cat <<YAML
# factory.yaml for $S_NAME, written by \`factory init\`. Every key: docs/factory/config.schema.md in the Bullet Farm repo.
# Only the required keys are here; everything else has a default. See factory.example.yaml for the rest.
project:
  name: $(yq_str "$S_NAME")
  slug: $(yq_str "$S_SLUG")
  repo_path: $REPO
  github: $(yq_str "$S_GITHUB")
  branch_prefix: $(yq_str "$S_PREFIX")$br

tracker:
  team_key: $S_TEAM

people:
  owner:
    name: $(yq_str "$S_OWNER")
$cmds
YAML
}
if [ $PRINT = 1 ] && [ -f "$CONFIG" ]; then cat "$CONFIG"; exit 0; fi
if [ ! -f "$CONFIG" ]; then
  [ $ASK = 0 ] || ask_values
  base=$(basename "$REPO" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9\n' '-' | sed 's/^-*//; s/-*$//')
  : "${S_SLUG:=$base}"; : "${S_NAME:=$S_SLUG}"
  if [ -z "$S_GITHUB" ]; then
    S_GITHUB=$(git -C "$REPO" remote get-url origin 2>/dev/null | sed -E 's#^(git@[^:]+:|(https?|ssh)://([^@/]+@)?[^/]+/)##; s#\.git$##')
  fi
  S_GITHUB="${S_GITHUB:-CHANGE-ME}"; S_TEAM="${S_TEAM:-CHANGE-ME}"; S_OWNER="${S_OWNER:-CHANGE-ME}"
  : "${S_PREFIX:=$S_SLUG/$(printf '%s' "$S_TEAM" | tr '[:upper:]' '[:lower:]')-}"
  if [ $PRINT = 1 ]; then starter_yaml; exit 0; fi
  if [ $ASK = 1 ]; then
    say ""; say "This is the config ($CONFIG):"; starter_yaml | sed 's/^/    /'
    printf 'Write it? [Y/n] '; ans=""; IFS= read -r ans || ans=n
    case "$ans" in ""|y|Y|yes) ;; *) say "Nothing written."; exit 1 ;; esac
  fi
  mkdir -p "$(dirname "$CONFIG")"
  starter_yaml > "$CONFIG"
  say "1. wrote a starter $CONFIG"
  if grep -qi CHANGE-ME "$CONFIG"; then
    say "   Edit it (look for CHANGE-ME), then run:  $(init_again)"
    exit 1
  fi
else
  say "1. $CONFIG exists"
fi

# ---- load and check the config ----
if ! fc_load "$CONFIG" "$REPO"; then printf '%s\n' "$FC_PROBLEMS" | sed 's/^/   /' >&2; die "$CONFIG is not valid (docs/factory/config.schema.md)"; fi
if grep -qi CHANGE-ME "$CONFIG"; then die "$CONFIG still has CHANGE-ME values. Edit them first."; fi
SLUG=$(fc_get .project.slug)
STATE=$(fc_get .paths.state_dir); STATE="${STATE/#\~/$HOME}"
LOGD=$(fc_get .paths.log_dir); LOGD="${LOGD/#\~/$HOME}"
KEY_SVC=$(fc_get .tracker.key_keychain_service); APP_SVC=$(fc_get .tracker.app_keychain_service)
# A Mac has one gate (the shared gate). When one is installed in another folder, this project joins it, with or without
# --factory-dir. When it is installed in this project's own state dir, the gate installer updates it in place.
if [ -z "$FDIR" ]; then
  for gp in $(gate_jobs); do
    gd=$(gate_dest "$gp")
    [ -f "$gd/projects.yaml" ] || continue
    if [ "$gd" != "$STATE" ]; then FDIR="$gd"; say "   a shared gate is installed in $gd: adding this project to it, not installing another gate"; fi
    break
  done
fi
# No gate anywhere on this Mac: this is the first project. The factory dir gets its own neutral home, and the project's
# state goes to <factory dir>/projects/<slug> like every other project's (BUL-41).
GATE_NEEDED=0
if [ -z "$FDIR" ] && [ -z "$(gate_jobs)" ]; then
  FDIR="$DEFAULT_FACTORY_DIR"; GATE_NEEDED=1
  say "   no gate is installed on this Mac: this project is the first. The factory dir will be $FDIR"
fi
if [ -n "$FDIR" ]; then
  [ $GATE_NEEDED = 1 ] || [ -f "$FDIR/projects.yaml" ] || die "no projects.yaml in $FDIR. --factory-dir is the dir of an installed factory (the folder with its projects.yaml)."
  FD="$FDIR"; PROJ_STATE="$FD/projects/$SLUG"
  reg_st=$(yq '.projects[] | select(.slug == "'"$SLUG"'") | .state_dir // ""' "$FDIR/projects.yaml" 2>/dev/null | head -n 1)
  [ -z "$reg_st" ] || PROJ_STATE="${reg_st/#\~/$HOME}"
else
  FD="$STATE"; PROJ_STATE="$STATE"
fi

if ! lt_read_mode "$KEY_SVC" "$APP_SVC" >/dev/null; then
  say "No Linear credentials are in the Keychain. Store the app's client ID and secret as <client id>:<client secret>:"
  say "  security add-generic-password -s $APP_SVC-client -a \"\$USER\" -w"
  say "(docs/factory/setup.md, step 2). Then run:  $(init_again)"
  exit 1
fi
security find-generic-password -s "$APP_SVC" >/dev/null 2>&1 || security find-generic-password -s "$APP_SVC-client" >/dev/null 2>&1 \
  || say "   note: the Linear app token '$APP_SVC' is not in the Keychain yet; the agents cannot write to Linear without it (this checks it: $(doctor_cmd))."

# ---- 2. directories ----
for d in "$FD" "$PROJ_STATE" "$LOGD"; do
  if [ -d "$d" ]; then :; else mkdir -p "$d" || die "cannot create $d"; say "2. created $d"; fi
done
say "2. state dir $PROJ_STATE, log dir $LOGD ready"

# ---- 3. registry entry ----
REG="$FD/projects.yaml"
if [ -f "$REG" ] && [ "$(yq '.projects[] | select(.slug == "'"$SLUG"'") | .slug' "$REG" 2>/dev/null)" = "$SLUG" ]; then
  say "3. $SLUG is already in $REG"
else
  [ -f "$REG" ] || echo "projects: []" > "$REG"
  # A project in a shared factory dir takes the default <factory dir>/projects/<slug>. Only a project whose gate is installed
  # in its own state dir (an install from before BUL-41) keeps that state dir.
  ENTRY=$(jq -nc --arg s "$SLUG" --arg r "$REPO" '{slug: $s, repo: $r}')
  [ -n "$FDIR" ] || ENTRY=$(jq -c --arg st "$STATE" '. + {state_dir: $st}' <<< "$ENTRY")
  # A config that is not on the repo's origin/main (git-ignored, say) must be named, or the gate would not find it.
  if ! git -C "$REPO" cat-file -e origin/main:factory.yaml 2>/dev/null || [ "$CONFIG" != "$REPO/factory.yaml" ]; then
    ENTRY=$(jq -c --arg c "$CONFIG" '. + {config: $c}' <<< "$ENTRY")
  fi
  FIRST_PROJECT=0; [ "$(yq '.projects | length' "$REG" 2>/dev/null)" = 0 ] && FIRST_PROJECT=1
  yq -i ".projects += [$ENTRY]" "$REG" || die "could not update $REG"
  say "3. added $SLUG to $REG"
  # A new project has nothing to migrate (migrations/README.md); the first project of a Mac has no Mac migrations pending either.
  mig_record_all "$ENGINE" "$FD" "$SLUG" "$FIRST_PROJECT"
fi

# ---- 4. hooks and settings.json ----
hook_src() {  # hook_src <name>: the engine's hook script, from the working tree or origin/main
  if [ $IS_RELEASE = 1 ] || [ $FROM_TREE = 1 ] || ! git -C "$ENGINE" cat-file -e "origin/main:.claude/hooks/$1" 2>/dev/null; then cat "$ENGINE/.claude/hooks/$1"
  else git -C "$ENGINE" show "origin/main:.claude/hooks/$1"; fi
}
HOOKS="block-main-push.sh block-main-push.py post-edit-format.sh stop-run-tests.sh"
mkdir -p "$REPO/.claude/hooks"
for h in $HOOKS; do
  dest="$REPO/.claude/hooks/$h"
  tmp=$(mktemp "${TMPDIR:-/tmp}/factory-hook.XXXXXX"); hook_src "$h" > "$tmp" 2>/dev/null || { rm -f "$tmp"; say "4. hook $h: not found in the engine; skipped"; continue; }
  if [ ! -e "$dest" ]; then install -m 755 "$tmp" "$dest"; say "4. installed hook .claude/hooks/$h"
  elif cmp -s "$tmp" "$dest"; then say "4. hook .claude/hooks/$h is up to date"
  else say "4. hook .claude/hooks/$h differs from the engine's; left alone. Diff (yours, engine's):"; diff -u "$dest" "$tmp" | sed 's/^/     /'; fi
  rm -f "$tmp"
done
WANT=$(fc_settings_want)
SET="$REPO/.claude/settings.json"
if [ ! -f "$SET" ]; then
  jq . <<< "$WANT" > "$SET"; say "4. wrote $SET with the factory hooks and the push deny rules"
else
  MERGED=$(fc_settings_merged "$SET" "$WANT") \
    || { say "4. $SET is not valid JSON; not touched. The hooks to add: $WANT"; MERGED=""; }
  if [ -n "$MERGED" ]; then
    if [ "$(jq -S . "$SET")" = "$(jq -S . <<< "$MERGED")" ]; then say "4. $SET already has the factory hooks"
    else
      say "4. $SET exists and is not changed. To add the factory hooks, apply this diff by hand:"
      diff -u "$SET" <(jq . <<< "$MERGED") | sed 's/^/     /'
    fi
  fi
fi

# ---- 5. tracker statuses and labels ----
tracker_step() {
  local ms="" ml="" k v ty ans ERRF; ERRF=$(mktemp "${TMPDIR:-/tmp}/factory-init-err.XXXXXX")
  if ! fc_tracker_load 2>"$ERRF"; then
    say "5. could not read the tracker ($(head -n 1 "$ERRF")); statuses and labels not checked. $(doctor_cmd) will say what is missing."
    rm -f "$ERRF"; return 0
  fi
  rm -f "$ERRF"
  ms=$(fc_missing_statuses); ml=$(fc_missing_labels)
  if [ -z "$ms$ml" ]; then say "5. every tracker status and label in the config exists"; return 0; fi
  say "5. missing in the tracker (team $(fc_get .tracker.team_key)):"
  [ -z "$ms" ] || printf '%s\n' "$ms" | sed 's/^/     status: /'
  [ -z "$ml" ] || printf '%s\n' "$ml" | sed 's/^/     label:  /'
  if ! fc_can_create; then fc_create_by_hand_hint; return 0; fi
  if [ $YES = 1 ]; then ans=y
  elif [ -t 0 ]; then printf '   Create them? [y/N] '; read -r ans
  else say "   Not creating them (no terminal). Run:  $(init_again) --yes"; return 0; fi
  case "$ans" in y|Y|yes) ;; *) say "   Not created."; return 0 ;; esac
  fc_create_missing "$ms" "$ml" || true
}
tracker_step

# ---- 6. launchd jobs ----
[ $FROM_TREE = 1 ] || [ $IS_RELEASE = 1 ] || git -C "$ENGINE" fetch -q origin 2>/dev/null || true
if [ $IS_RELEASE = 1 ]; then
  SRC_HASH="release $(head -n 1 "$ENGINE/VERSION" 2>/dev/null)"   # a release is files, not a ref: its version names it
elif [ $FROM_TREE = 1 ]; then
  SRC_HASH=$(cat "$ENGINE"/scripts/*.sh "$ENGINE"/scripts/*.plist "$ENGINE"/scripts/*.jq 2>/dev/null | shasum -a 256 | cut -c1-16)
else
  SRC_HASH=$(git -C "$ENGINE" rev-parse "origin/main:scripts" 2>/dev/null || echo unknown)
fi
HASH=$({ printf '%s\n%s\n%s\n' "$SRC_HASH" "$REPO" "${FDIR:-gate}"; printf '%s\n' "$FC_JSON"; } | shasum -a 256 | cut -c1-16)
MARK="$FD/.init-$SLUG"
LA="$HOME/Library/LaunchAgents"; PREFIX=$(fc_get .paths.launchd_prefix)
HAVE_PLISTS=1
{ [ -n "$FDIR" ] || [ -f "$LA/$PREFIX.watcher-gate.plist" ]; } || HAVE_PLISTS=0
[ -f "$LA/$PREFIX.board-sync.plist" ] || HAVE_PLISTS=0
if [ "$(cat "$MARK" 2>/dev/null)" = "$HASH" ] && [ $HAVE_PLISTS = 1 ]; then
  say "6. launchd jobs are already installed for this config and engine version"
else
  ARGS=(--project "$REPO"); [ $FROM_TREE = 0 ] || ARGS+=(--from-working-tree)
  export FACTORY_CONFIG="$CONFIG"
  if [ -z "$FDIR" ]; then
    "$HERE/install-watcher-gate.sh" ${ARGS[@]+"${ARGS[@]}"} || die "the gate installer failed"
    SYNC_ARGS=(${ARGS[@]+"${ARGS[@]}"})
  elif [ $GATE_NEEDED = 1 ]; then
    "$HERE/install-watcher-gate.sh" ${ARGS[@]+"${ARGS[@]}"} || die "the gate installer failed"
    SYNC_ARGS=(${ARGS[@]+"${ARGS[@]}"} --factory-dir "$FDIR")
  else
    SYNC_ARGS=(${ARGS[@]+"${ARGS[@]}"} --factory-dir "$FDIR")
  fi
  "$HERE/install-board-sync.sh" ${SYNC_ARGS[@]+"${SYNC_ARGS[@]}"} || die "the board sync installer failed"
  printf '%s\n' "$HASH" > "$MARK"
  say "6. launchd jobs installed"
fi
say "Done. Check the setup with:  $(doctor_cmd)"
