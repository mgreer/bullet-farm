#!/bin/bash
# factory doctor: thirteen read-only checks of a project's factory setup, one line each. Exit 0 only when every check passes.
# Design: "Portability checklist and `factory doctor`" in docs/factory/config.schema.md.
#
#   factory doctor [--config <factory.yaml>] [--project <slug>] [--factory-dir <dir>] [--json]
#
#   --config       the project's factory.yaml (default: $FACTORY_CONFIG, else ./factory.yaml of the current repo)
#   --project      a project in the registry (<factory dir>/projects.yaml); takes its repo and config from there
#   --factory-dir  the factory dir (where the gate is installed; default $FACTORY_GLOBAL_DIR, else the config's paths.state_dir)
#   --json         print one JSON array instead of lines: one object per check with number, name, result (ok|fail),
#                  message and fix (null when it passed; else {type: command|manual, text, docs}). Same exit status.
#   --check <n>    run only check <n> (1 to 13; repeat the option for several); the others are not run or printed. For tests
#                  that vary one thing. The exit status is that of the checks that ran.
# Each failed check is followed by a "fix" line (text mode): a command to copy (run) or a short manual step (manual).
# It changes nothing: no file is written, no tracker write is made. It never prints a secret.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ENGINE="$(cd "$HERE/.." && pwd)"
# shellcheck source=lib-factory-cli.sh
. "$HERE/lib-factory-cli.sh"

CONFIG="${FACTORY_CONFIG:-}"; SLUG=""; FDIR="${FACTORY_GLOBAL_DIR:-}"; JSON=0; ONLY=" "
while [ $# -gt 0 ]; do
  case "$1" in
    --config) CONFIG="${2:-}"; shift 2 ;;
    --config=*) CONFIG="${1#--config=}"; shift ;;
    --project) SLUG="${2:-}"; shift 2 ;;
    --project=*) SLUG="${1#--project=}"; shift ;;
    --factory-dir) FDIR="${2:-}"; shift 2 ;;
    --factory-dir=*) FDIR="${1#--factory-dir=}"; shift ;;
    --json) JSON=1; shift ;;
    --check) case "${2:-}" in [1-9]|1[0-3]) ONLY="$ONLY$2 " ;; *) echo "factory doctor: --check needs a number from 1 to 13" >&2; exit 2 ;; esac; shift 2 ;;
    --check=*) case "${1#--check=}" in [1-9]|1[0-3]) ONLY="$ONLY${1#--check=} " ;; *) echo "factory doctor: --check needs a number from 1 to 13" >&2; exit 2 ;; esac; shift ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    *) echo "factory doctor: unknown argument $1" >&2; exit 2 ;;
  esac
done
FDIR="${FDIR/#\~/$HOME}"

FAILS=0
DOCS_FIX="docs/factory/setup.md#fixing-a-failed-check"
JSON_ITEMS=""
# redact: no secret reaches the output, even when a tool's error message carries one.
redact() {
  sed -E -e 's/(lin_api_|lin_oauth_|ghp_|gho_|ghs_|ghu_|github_pat_|sk-ant-|xox[a-z]-)[A-Za-z0-9_-]{8,}/[hidden]/g' \
    -e 's/([Bb]earer|[Tt]oken|[Ss]ecret|[Pp]assword|[Aa]pi[_-]?[Kk]ey|[Aa]uthorization)([ ]*[:=][ ]*)[^ "'"'"',;]{6,}/\1\2[hidden]/g'
}
# report <n> <name> <ok|FAIL> <detail> [fix]: fix is "run:<command to copy>" or "manual:<short step>". A failed check
# without one gets the generic manual step, so every failing path has a fix.
report() {
  local msg fix="${5:-}" ftype ftext
  msg=$(printf '%s' "$4" | redact)
  [ "$3" = ok ] || FAILS=$((FAILS + 1))
  if [ "$3" != ok ]; then
    [ -n "$fix" ] || fix="manual:Read the message, fix what it names, then run factory doctor again"
    fix=$(printf '%s' "$fix" | redact)
    case "$fix" in run:*) ftype=command; ftext="${fix#run:}" ;; *) ftype=manual; ftext="${fix#manual:}" ;; esac
  fi
  if [ "$JSON" = 1 ]; then
    if [ "$3" = ok ]; then
      JSON_ITEMS="$JSON_ITEMS$(jq -nc --argjson n "$1" --arg name "$2" --arg m "$msg" '{number:$n, name:$name, result:"ok", message:$m, fix:null}')"$'\n'
    else
      JSON_ITEMS="$JSON_ITEMS$(jq -nc --argjson n "$1" --arg name "$2" --arg m "$msg" --arg t "$ftype" --arg x "$ftext" --arg d "$DOCS_FIX" \
        '{number:$n, name:$name, result:"fail", message:$m, fix:{type:$t, text:$x, docs:$d}}')"$'\n'
    fi
    return
  fi
  printf '%-4s %2s %s: %s\n' "$3" "$1" "$2" "$msg"
  if [ "$3" != ok ]; then
    if [ "$ftype" = command ]; then printf '     fix (run): %s\n' "$ftext"
    else printf '     fix (manual): %s (docs: %s)\n' "$ftext" "$DOCS_FIX"; fi
  fi
}
q() { printf '%q' "$1"; }

# ---- find the config ----
REG_REPO=""; REG_STATE=""
if [ -n "$SLUG" ]; then
  [ -n "$FDIR" ] || { echo "factory doctor: --project needs the factory dir (--factory-dir <dir>, or FACTORY_GLOBAL_DIR)" >&2; exit 2; }
  ENTRY=$(yq -o=json '.projects[] | select(.slug == "'"$SLUG"'")' "$FDIR/projects.yaml" 2>/dev/null | jq -c . 2>/dev/null | head -n 1)
  [ -n "$ENTRY" ] || { echo "factory doctor: project '$SLUG' is not in $FDIR/projects.yaml" >&2; exit 2; }
  REG_REPO=$(jq -r '.repo' <<< "$ENTRY"); REG_REPO="${REG_REPO/#\~/$HOME}"
  REG_STATE=$(jq -r '.state_dir // empty' <<< "$ENTRY"); REG_STATE="${REG_STATE/#\~/$HOME}"
  [ -n "$REG_STATE" ] || REG_STATE="$FDIR/projects/$SLUG"
  [ -n "$CONFIG" ] || CONFIG=$(jq -r '.config // empty' <<< "$ENTRY")
  CONFIG="${CONFIG/#\~/$HOME}"
  [ -n "$CONFIG" ] || CONFIG="$REG_REPO/factory.yaml"
fi
if [ -z "$CONFIG" ]; then
  TOP=$(git rev-parse --show-toplevel 2>/dev/null) || TOP="$ENGINE"
  CONFIG="$TOP/factory.yaml"
fi
CONFIG="${CONFIG/#\~/$HOME}"


# ---- load the config once; the checks below use FC_JSON ----
fc_load "$CONFIG" "${REG_REPO:-$ENGINE}" && CFG_OK=1 || CFG_OK=0
REPO_PATH=""; STATE=""; CFG_STATE=""; LOGD=""; NOTES=""; GLOBAL=""
if [ $CFG_OK = 1 ]; then
  REPO_PATH=$(fc_get .project.repo_path); REPO_PATH="${REPO_PATH/#\~/$HOME}"
  [ -z "$REG_REPO" ] || REPO_PATH="$REG_REPO"
  # The registry decides where a project's state is (the config's paths.state_dir is ignored once it is listed). Without
  # --project, find the project in the registry of the --factory-dir, else of the gate job that lists it.
  if [ -z "$REG_STATE" ]; then
    for gp in ${FDIR:+"$FDIR"} $(grep -lF "factory-gate.sh" "$HOME"/Library/LaunchAgents/*.plist 2>/dev/null); do
      if [ -d "$gp" ]; then gd="$gp"; else gd=$(grep -oE '<string>[^<]*/factory-gate\.sh</string>' "$gp" | head -n 1 | sed -e 's|<string>||' -e 's|</string>||'); gd="${gd%/factory-gate.sh}"; fi
      [ -f "$gd/projects.yaml" ] || continue
      ent=$(yq -o=json '.projects[]' "$gd/projects.yaml" 2>/dev/null | HOME="$HOME" jq -c --arg r "${REPO_PATH%/}" 'select((.repo | sub("^~"; env.HOME) | sub("/$"; "")) == $r)' 2>/dev/null | head -n 1)
      [ -n "$ent" ] || continue
      REG_STATE=$(jq -r '.state_dir // empty' <<< "$ent"); REG_STATE="${REG_STATE/#\~/$HOME}"
      [ -n "$REG_STATE" ] || REG_STATE="$gd/projects/$(jq -r '.slug' <<< "$ent")"
      [ -n "$FDIR" ] || FDIR="$gd"
      break
    done
  fi
  STATE=$(fc_get .paths.state_dir); STATE="${STATE/#\~/$HOME}"; CFG_STATE="$STATE"
  [ -z "$REG_STATE" ] || STATE="$REG_STATE"
  LOGD=$(fc_get .paths.log_dir); LOGD="${LOGD/#\~/$HOME}"
  GLOBAL="${FDIR:-$STATE}"
fi
not_checked() { report "$1" "$2" FAIL "not checked: the config is invalid" "manual:Fix the config first (check 3 says what is wrong), then run factory doctor again"; }
vers() { "$@" 2>&1 | head -n 1 | grep -oE '[0-9]+(\.[0-9]+)+' | head -n 1; }

# 1. tools
check_tools() {
  local out="" bad="" t v cb cmds fixc=""
  for t in git jq yq gh curl rsync; do
    if ! command -v "$t" >/dev/null 2>&1; then bad="$bad $t"; fixc="$fixc; brew install $t"; continue; fi
    case "$t" in
      yq) v=$(vers yq --version); yq --version 2>&1 | grep -qi mikefarah || { bad="$bad yq(not mikefarah v4)"; fixc="$fixc; brew install yq"; } ;;
      rsync) v=$(vers rsync --version) ;;
      *) v=$(vers "$t" --version) ;;
    esac
    out="$out $t ${v:-?},"
  done
  v=$(vers git --version)
  if [ -n "$v" ] && [ "$(printf '%s\n2.40\n' "$v" | sort -V | head -n 1)" != 2.40 ]; then bad="$bad git>=2.40(have $v)"; fixc="$fixc; brew install git"; fi
  cmds=""
  if [ $CFG_OK = 1 ]; then
    cb=$(fc_get .paths.claude_bin); cb="${cb/#\~/$HOME}"
    cmds=$(fc_get '.commands | tostring')
  else
    cb="$HOME/.local/bin/claude"
  fi
  if [ -x "$cb" ]; then
    out="$out claude $(vers "$cb" --version),"
    # Signed in? An expired login makes every run fail at once (BUL-58). With CLAUDE_CODE_OAUTH_TOKEN set the login
    # status says nothing about the token, so it is not asked.
    if [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ]; then out="$out claude login: CLAUDE_CODE_OAUTH_TOKEN is set (not checked),"
    elif [ "$(jq -r '.loggedIn | tostring' <<< "$("$cb" auth status 2>/dev/null </dev/null)" 2>/dev/null)" = false ]; then
      bad="$bad claude(not logged in: run 'claude auth login')"; fixc="$fixc; claude auth login"
    fi
  else bad="$bad claude(not at $cb)"; fixc="$fixc; curl -fsSL https://claude.ai/install.sh | bash"; fi
  # uv runs every Python entry point (the hooks, the dashboard, the tests) and supplies the pinned Python.
  if uv --version >/dev/null 2>&1; then
    out="$out uv $(vers uv --version),"
    py=$(head -n 1 "$ENGINE/.python-version" 2>/dev/null)
    if [ -n "$py" ] && ! uv python find --offline "$py" >/dev/null 2>&1; then bad="$bad python$py(not installed: run 'uv python install $py')"; fixc="$fixc; uv python install $py"; fi
  else
    bad="$bad uv(install it: brew install uv, or curl -LsSf https://astral.sh/uv/install.sh | sh)"; fixc="$fixc; brew install uv"
  fi
  if grep -qE '(^|[^a-z])(node|npm|pnpm|nvm)( |"|$)' <<< "$cmds"; then
    command -v node >/dev/null 2>&1 || grep -q 'nvm' <<< "$cmds" || { bad="$bad node"; fixc="$fixc; brew install node@24"; }
  fi
  if [ -n "$bad" ]; then report 1 tools FAIL "missing or too old:$bad" "run:${fixc#; }"; else report 1 tools ok "${out%,}"; fi
}

# 2. gh auth and the repo
check_github() {
  [ $CFG_OK = 1 ] || { not_checked 2 github; return; }
  local gh; gh=$(fc_get .project.github)
  if ! command -v gh >/dev/null 2>&1; then report 2 github FAIL "gh not installed" "run:brew install gh"
  elif ! gh auth status >/dev/null 2>&1; then report 2 github FAIL "gh is not logged in (gh auth login)" "run:gh auth login"
  elif ! gh api "repos/$gh" --jq .full_name >/dev/null 2>&1; then report 2 github FAIL "gh cannot reach $gh" "run:gh repo view $(q "$gh")"
  elif [ "$(fc_get '.automation.merge.enabled // false')" = true ] \
       && [ "$(gh api "repos/$gh" --jq '(.permissions.push // false) or (.permissions.maintain // false) or (.permissions.admin // false)' 2>/dev/null)" != true ]; then
    report 2 github FAIL "automation.merge.enabled is true but gh may not merge in $gh (it needs write access: check the account gh is logged in as)" "run:gh auth login"
  else report 2 github ok "gh is logged in; $gh is reachable$([ "$(fc_get '.automation.merge.enabled // false')" = true ] && printf '; it may merge (automation.merge)')"; fi
}

# 3. config
check_config() {
  if [ $CFG_OK = 0 ]; then report 3 config FAIL "$(printf '%s' "$FC_PROBLEMS" | head -n 3 | tr '\n' ';')" "manual:Edit $CONFIG to fix the problems listed (every key is in docs/factory/config.schema.md)"; return; fi
  # Unknown keys (two levels deep): listed, not an error. `models` is reserved and ignored.
  local known unknown="" p
  known=$(printf '%s\n' "$FACTORY_CONFIG_JQ" | grep -oE '\["[a-z_.]+","(ne|str|int|bool|list|map|nat|sizes|enum:[a-z|]+)"' | sed -E 's/^\["([^"]+)".*/\1/')
  known=$(printf '%s\ncommands.packages\ncommands.dev\ncommands.formatters\nworkspace.hooks\n' "$known")
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    case "$p" in models|models.*) continue ;; esac
    printf '%s\n' "$known" | grep -qxF -- "$p" || printf '%s\n' "$known" | grep -q "^$p\." || unknown="$unknown $p"
  done < <(yq -o=json '.' "$CONFIG" | jq -r 'paths | select(length <= 2) | map(tostring) | join(".")')
  # A config migration that has not run for this project (or for the Mac) means the config may be in an older format.
  local pend
  pend=$(mig_pending "$ENGINE" "$GLOBAL" "$(fc_get .project.slug)" | tr '\n' ' ' | sed 's/ $//')
  if [ -n "$pend" ]; then
    report 3 config FAIL "pending migration(s): $pend. Run: $(printf '%q' "$ENGINE/factory/bin/factory") upgrade" "run:$(q "$ENGINE/factory/bin/factory") upgrade"; return
  fi
  if [ -n "$unknown" ]; then report 3 config ok "valid; unknown keys (ignored):$unknown"; else report 3 config ok "$CONFIG is valid"; fi
}

# 4. templates render, strict, with a dummy run
# Copies only the *.md template files (never a whole directory) into a temp dir that is always removed.
# Refuses to copy anything when ENGINE, REPO_PATH or the templates dir is empty or unsafe: an empty value must
# never resolve to "/" and walk the disk.
_copy_templates() {  # _copy_templates <root> <dir> <dest>: copy the *.md files under <root>/<dir>, keeping subdirs
  local root="$1" dir="$2" dest="$3" src real rr f rel n=0
  src="$root/$dir"
  [ -d "$src" ] || return 0
  real=$(cd "$src" 2>/dev/null && pwd -P) || return 0
  rr=$(cd "$root" 2>/dev/null && pwd -P) || return 1
  case "$real" in "$rr"/*) ;; *) echo "templates dir $dir resolves outside $root" >&2; return 1 ;; esac
  while IFS= read -r f; do
    rel="${f#"$real"/}"
    mkdir -p "$dest/$(dirname "$rel")" && cp "$f" "$dest/$rel" || return 1
    n=$((n + 1)); [ "$n" -le 500 ] || { echo "too many templates under $src" >&2; return 1; }
  done < <(find "$real" -type f -name '*.md' 2>/dev/null)
  return 0
}
TPL_TMP=""
trap '[ -z "$TPL_TMP" ] || rm -rf "$TPL_TMP"' EXIT
check_templates() {
  [ $CFG_OK = 1 ] || { not_checked 4 templates; return; }
  local dir out cfgfile root
  dir=$(fc_get '.prompts.dir // empty')
  if [ -z "$ENGINE" ] || [ -z "$REPO_PATH" ] || [ -z "$dir" ]; then
    report 4 templates FAIL "refusing to copy templates: engine dir, repo path or prompts.dir is empty" "manual:Set project.repo_path and prompts.dir in $CONFIG"; return
  fi
  case "$dir" in
    /*|..|../*|*/..|*/../*|.|./|"~"*) report 4 templates FAIL "prompts.dir '$dir' must be a relative path inside the repo" "manual:Set prompts.dir in $CONFIG to a relative folder inside the repo (the default is factory/prompts)"; return ;;
  esac
  TPL_TMP=$(mktemp -d "${TMPDIR:-/tmp}/doctor-templates.XXXXXX") || { report 4 templates FAIL "no temp dir" "manual:Free some space or fix the permissions of the temp folder ($TMPDIR or /tmp), then run factory doctor again"; return; }
  local tmp="$TPL_TMP"
  mkdir -p "$tmp/t/$dir"
  # the engine's templates, then the project's own on top (same order as the gate)
  for root in "$ENGINE" "$REPO_PATH"; do
    out=$(_copy_templates "$root" "$dir" "$tmp/t/$dir" 2>&1) || { report 4 templates FAIL "$(printf '%s' "$out" | head -n 1 | cut -c1-200)" "manual:Fix the template folder it names (prompts.dir in $CONFIG), then run factory doctor again"; rm -rf "$tmp"; return; }
  done
  if [ -z "$(find "$tmp/t/$dir" -type f -name '*.md' | head -n 1)" ]; then
    report 4 templates FAIL "no templates in $dir (engine or project)" "manual:Put the *.md templates under $dir in the engine folder or the project, or set prompts.dir to where they are"; rm -rf "$tmp"; return
  fi
  cfgfile="$tmp/config.json"; printf '%s\n' "$FC_JSON" > "$cfgfile"
  # the gate that serves the project keeps its last template error here; the gate removes it when templates render again
  local live=""
  [ -z "$STATE" ] || live=$(head -n 2 "$STATE/render-error-seen" 2>/dev/null | tr '\n' ';' | cut -c1-200)
  if out=$("$HERE/render-prompt.sh" --config "$cfgfile" --dir "$tmp/t/$dir" --out "$tmp/out" --dummy --engine-dir "$ENGINE" --engine-ref origin/main 2>&1); then
    if [ -n "$live" ]; then report 4 templates FAIL "the gate has a live template error ($STATE/render-error-seen): $live (the checkout's scripts render them fine; see check 11 for outdated installed scripts)" "run:$(q "$ENGINE/scripts/install-watcher-gate.sh") --project $(q "$REPO_PATH")"
    else report 4 templates ok "$(find "$tmp/out" -type f | wc -l | tr -d ' ') templates render"; fi
  else
    report 4 templates FAIL "$(printf '%s' "$out" | head -n 2 | tr '\n' ';' | cut -c1-200)${live:+; the gate has a live template error: $live}" "manual:Fix the template error shown (a project template under $dir or a placeholder it uses), then run factory doctor again"
  fi
  rm -rf "$tmp"
}

# 5. secrets, 6. statuses and labels (one tracker read serves both)
TRACKER_ERR=""
tracker_once() {
  [ -z "${TRACKER_DONE:-}" ] || return 0
  TRACKER_DONE=1
  # not in a command substitution: it sets FC_STATES and FC_LABELS, which checks 5 and 6 read
  local errf; errf=$(mktemp "${TMPDIR:-/tmp}/doctor-tracker.XXXXXX") || { TRACKER_ERR="no temp file"; return 0; }
  if fc_tracker_load >/dev/null 2>"$errf"; then TRACKER_ERR=""
  else TRACKER_ERR=$(head -n 1 "$errf"); TRACKER_ERR="${TRACKER_ERR:-the tracker could not be read}"; fi
  rm -f "$errf"
}
check_secrets() {
  [ $CFG_OK = 1 ] || { not_checked 5 secrets; return; }
  local rs as owner d n mode how fixcmd
  rs=$(fc_get .tracker.key_keychain_service); as=$(fc_get .tracker.app_keychain_service); owner=$(fc_get .people.owner.name)
  fixcmd="run:security add-generic-password -U -s $(q "$as-client") -a \"\$USER\" -w"
  # BUL-74: the app's credentials ("<app service>-client") read and write; an older install's personal key reads
  mode=$(lt_read_mode "$rs" "$as") || { report 5 secrets FAIL "no Linear credentials: no Keychain item '$as-client' (the app's <client id>:<client secret>) and no item '$rs' (a personal key)" "$fixcmd"; return; }
  if security find-generic-password -s "$as-client" >/dev/null 2>&1; then how="the app credentials '$as-client' (the token '$as' is fetched and renewed from them)"
  elif [ "$mode" = key ]; then how="the personal key '$rs' for reads and the app token '$as' (renewed by hand) for writes"
  else how="the app token '$as' (renewed by hand: there is no '$as-client')"; fi
  { security find-generic-password -s "$as" >/dev/null 2>&1 || security find-generic-password -s "$as-client" >/dev/null 2>&1; } \
    || { report 5 secrets FAIL "no Keychain item '$as-client' or '$as' (the Linear app: agents write with it)" "$fixcmd"; return; }
  tracker_once
  [ -z "$TRACKER_ERR" ] || { report 5 secrets FAIL "using $how: reading team $(fc_get .tracker.team_key) failed: $TRACKER_ERR" "$fixcmd"; return; }
  d=$(fc_gql "$as" bearer 'query($v: String!) { users(filter: {or: [{email: {eq: $v}}, {name: {eqIgnoreCase: $v}}, {displayName: {eqIgnoreCase: $v}}]}) { nodes { id } } }' \
    "$(jq -nc --arg v "$owner" '{v:$v}')" 2>&1) || { report 5 secrets FAIL "using $how: the app token cannot query users: $(printf '%s' "$d" | head -n 1 | cut -c1-100)" "$fixcmd"; return; }
  n=$(jq -r '.users.nodes | length' <<< "$d" 2>/dev/null)
  [ "$n" = 1 ] || { report 5 secrets FAIL "using $how: the app token finds $n users named '$owner' (need exactly 1)" "manual:Set people.owner.name in $CONFIG to the name or email of one Linear user the app can see"; return; }
  report 5 secrets ok "using $how; reads team $(fc_get .tracker.team_key) and resolves '$owner'"
}
check_tracker() {
  [ $CFG_OK = 1 ] || { not_checked 6 tracker; return; }
  tracker_once
  [ -z "$TRACKER_ERR" ] || { report 6 tracker FAIL "the tracker could not be read: $TRACKER_ERR" "manual:Check tracker.team_key in $CONFIG and the Linear read key in the Keychain, then run factory doctor again"; return; }
  local ms ml
  ms=$(fc_missing_statuses | tr '\n' ',' | sed 's/,$//'); ml=$(fc_missing_labels | tr '\n' ',' | sed 's/,$//')
  if [ -n "$ms$ml" ]; then report 6 tracker FAIL "missing${ms:+ statuses: $ms}${ml:+ labels: $ml} (this creates them: $(printf '%q' "$ENGINE/factory/bin/factory") init --project $(printf '%q' "$REPO_PATH") --config $(printf '%q' "$CONFIG"))" "run:$(q "$ENGINE/factory/bin/factory") init --project $(q "$REPO_PATH") --config $(q "$CONFIG")"
  else report 6 tracker ok "every status and label in the config exists"; fi
}

# 7. repo
check_repo() {
  [ $CFG_OK = 1 ] || { not_checked 7 repo; return; }
  local br root
  br=$(fc_get .project.default_branch); root=$(fc_get .workspace.root)
  git -C "$REPO_PATH" rev-parse --git-dir >/dev/null 2>&1 || { report 7 repo FAIL "$REPO_PATH is not a git checkout" "manual:Set project.repo_path in $CONFIG to your clone of the project, or clone it there (git clone <url> $(q "$REPO_PATH"))"; return; }
  git -C "$REPO_PATH" remote get-url origin >/dev/null 2>&1 || { report 7 repo FAIL "$REPO_PATH has no origin remote" "manual:Add your GitHub repo as origin: git -C $(q "$REPO_PATH") remote add origin URL (URL is the repo's clone URL)"; return; }
  git -C "$REPO_PATH" rev-parse --verify -q "origin/$br" >/dev/null || git -C "$REPO_PATH" rev-parse --verify -q "refs/heads/$br" >/dev/null \
    || { report 7 repo FAIL "branch $br not found in $REPO_PATH" "run:git -C $(q "$REPO_PATH") fetch origin"; return; }
  case "$root" in
    /*|"~"*) root="${root/#\~/$HOME}"
      case "$root" in "$REPO_PATH"/*) root="${root#"$REPO_PATH"/}" ;; *) report 7 repo ok "$REPO_PATH, origin, $br; workspace.root is outside the repo"; return ;; esac ;;
  esac
  git -C "$REPO_PATH" check-ignore -q -- "$root/probe" || { report 7 repo FAIL "workspace.root '$root' is inside the repo and not git-ignored" "run:printf '%s\\n' '$root/' >> $(q "$REPO_PATH/.gitignore")"; return; }
  report 7 repo ok "$REPO_PATH has origin and $br; workspace.root $root is git-ignored"
}

# 8. dirs
check_dirs() {
  [ $CFG_OK = 1 ] || { not_checked 8 dirs; return; }
  local d bad="" fixc=""
  for d in "$STATE" "$LOGD"; do
    { [ -d "$d" ] && [ -w "$d" ]; } || { bad="$bad $d"; fixc="$fixc; mkdir -p $(q "$d")"; }
  done
  local warn=""
  if [ -n "$REG_STATE" ] && [ "$(canon_path "$CFG_STATE")" != "$(canon_path "$REG_STATE")" ]; then
    warn="; warning: paths.state_dir in factory.yaml is $CFG_STATE but the registry's state dir is $REG_STATE (the registry wins; set paths.state_dir to $REG_STATE to match)"
  fi
  if [ -n "$bad" ]; then report 8 dirs FAIL "missing or not writable:$bad$warn" "run:${fixc#; }"; else report 8 dirs ok "state and log dirs exist and are writable$warn"; fi
}

# 9. launchd jobs, status file, lock
# canon_path <dir>: the physical path (symlinks resolved), without a trailing slash; the argument minus a trailing slash when it is not a folder.
canon_path() {
  local p="${1%/}"
  [ -n "$p" ] || { printf '%s' "$1"; return; }
  (cd "$p" 2>/dev/null && pwd -P) || printf '%s' "$p"
}
# A loaded sync job must also have run lately: it touches <state dir>/board-sync-last-run on every run (a quiet run writes no log line, so the
# log's age says nothing), so that file's age is the time since the last run. Limit: 5 x the job's interval, at least 300 seconds (docs/factory/config.schema.md).
sync_stale() {  # sync_stale <last-run file> <interval seconds> [<log file, used until the first run>]: prints a problem when the job has not run lately
  local f="$1" iv="$2" lim m age
  case "$iv" in ''|*[!0-9]*) iv=60 ;; esac
  lim=$((iv * 5)); [ "$lim" -ge 300 ] || lim=300
  # A job that has not run yet has no last-run file; launchd creates its log when it loads the job, so until the first run that log's age
  # says how long the job has been loaded.
  [ -f "$f" ] || f="${3:-}"
  [ -f "$f" ] || { printf 'no last-run file at %s' "$1"; return; }
  m=$(stat -f %m "$f" 2>/dev/null || stat -c %Y "$f" 2>/dev/null || echo 0); age=$(( $(date +%s) - m ))
  [ "$age" -le "$lim" ] || printf '%ss since its last run, limit %ss' "$age" "$lim"
}
check_launchd() {
  [ $CFG_OK = 1 ] || { not_checked 9 launchd; return; }
  local prefix la plist label bad="" age now m pid st board_stale fixg=0 fixb=0 fixl=0 fixs=""
  prefix=$(fc_get .paths.launchd_prefix); la="$HOME/Library/LaunchAgents"
  # the gate is the job whose plist runs <factory dir>/factory-gate.sh (one job serves every project)
  plist=$(grep -lF "$GLOBAL/factory-gate.sh" "$la"/*.plist 2>/dev/null | head -n 1)
  if [ -z "$plist" ]; then
    # not this project's own gate: a project can be served by another project's gate that lists it in its registry
    local gp gd e er
    for gp in $(grep -lF "factory-gate.sh" "$la"/*.plist 2>/dev/null); do
      gd=$(grep -o '[^<>]*/factory-gate\.sh' "$gp" 2>/dev/null | head -n 1); gd="${gd%/factory-gate.sh}"
      [ -f "$gd/projects.yaml" ] || continue
      while IFS= read -r e; do
        er="${e/#\~/$HOME}"
        if [ "$(canon_path "$er")" = "$(canon_path "$REPO_PATH")" ] || { [ -n "$SLUG" ] && [ "$e" = "$SLUG" ]; }; then plist="$gp"; GLOBAL="$gd"; break 2; fi
      done < <(yq '.projects[] | (.repo, .slug)' "$gd/projects.yaml" 2>/dev/null)
    done
  fi
  # a Mac has one gate: more than one gate job means two gates with separate run locks
  local jobs njobs names=""
  jobs=$(grep -lE '<string>[^<]*/(factory|watcher)-gate\.sh</string>' "$la"/*.plist 2>/dev/null || true)
  njobs=$(printf '%s' "$jobs" | grep -c . || true)
  if [ "${njobs:-0}" -gt 1 ]; then
    for gp in $jobs; do names="$names $(basename "$gp" .plist)"; done
    fixg=1; bad="$bad gate-jobs(more than one: $names; a Mac has one gate, rerun $(printf '%q' "$ENGINE/scripts/install-watcher-gate.sh") --project $(printf '%q' "$REPO_PATH") to remove the extras)"
  fi
  # the per-project projects/<slug>/watcher-status.json is not checked: the gate writes the shared one in the factory dir on every tick
  if [ -z "$plist" ]; then fixg=1; bad="$bad gate(no plist runs $GLOBAL/factory-gate.sh, and no loaded gate lists this project in its registry)"
  else label=$(basename "$plist" .plist); launchctl list "$label" >/dev/null 2>&1 || { fixg=1; bad="$bad $label(not loaded)"; }; fi
  local why jstate
  for label in "$prefix.board-sync"; do
    if ! launchctl list "$label" >/dev/null 2>&1; then fixb=1; bad="$bad $label(not loaded)"; continue; fi
    # the file lives in the state dir the job itself runs with (a wrong one is reported below)
    jstate=$(job_value "$la/$label.plist" FACTORY_STATE_DIR); jstate="${jstate:-$STATE}"
    why=$(sync_stale "$jstate/board-sync-last-run" "$(fc_get .board.interval_seconds)" "$LOGD/board-sync.log")
    [ -z "$why" ] || { fixb=1; bad="$bad $label(not running: $why)"; }
  done
  # the board job must read the same state dir and the same factory dir (the gate's status) as the gate does
  local bp="$la/$prefix.board-sync.plist" jv
  if [ -f "$bp" ]; then
    jv=$(job_value "$bp" FACTORY_STATE_DIR)
    # on a shared gate the state dir the gate uses is the registry's; when it was not found, STATE is only the config's guess
    { [ -z "$REG_STATE" ] && [ -f "$GLOBAL/projects.yaml" ]; } || [ -z "$jv" ] || [ "$(canon_path "$jv")" = "$(canon_path "$STATE")" ] || { fixb=1; bad="$bad $prefix.board-sync(state dir is $jv, the gate's is $STATE; run $(sync_cmd board))"; }
    jv=$(job_value "$bp" FACTORY_GLOBAL_DIR)
    [ -z "$jv" ] || [ "$(canon_path "$jv")" = "$(canon_path "$GLOBAL")" ] || { fixb=1; bad="$bad $prefix.board-sync(shared dir is $jv, the gate's is $GLOBAL; run $(sync_cmd board))"; }
  fi
  st="$GLOBAL/watcher-status.json"; board_stale=$(fc_get .board.stale_gate_seconds)
  if [ ! -f "$st" ]; then fixg=1; bad="$bad watcher-status.json(missing)"
  else
    m=$(stat -f %m "$st" 2>/dev/null || stat -c %Y "$st" 2>/dev/null || echo 0); now=$(date +%s); age=$((now - m))
    [ "$age" -le "$board_stale" ] || { fixg=1; bad="$bad watcher-status.json(${age}s old, limit ${board_stale}s)"; }
  fi
  if [ -d "$GLOBAL/watcher.lock" ]; then
    pid=$(cut -f1 "$GLOBAL/watcher.lock/info" 2>/dev/null | head -n 1)
    { [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; } || { fixl=1; bad="$bad watcher.lock(stale: no live process)"; }
  fi
  if [ -n "$bad" ]; then
    [ $fixl = 0 ] || fixs="rmdir $(q "$GLOBAL/watcher.lock") || rm -rf $(q "$GLOBAL/watcher.lock")"
    [ $fixg = 0 ] || fixs="${fixs:+$fixs; }$(q "$ENGINE/scripts/install-watcher-gate.sh") --project $(q "$REPO_PATH")"
    [ $fixb = 0 ] || fixs="${fixs:+$fixs; }$(sync_cmd board)"
    report 9 launchd FAIL "$bad" "run:$fixs"
  else report 9 launchd ok "jobs loaded and running, status fresh, no stale lock"; fi
}

# 10. dev ports
check_ports() {
  [ $CFG_OK = 1 ] || { not_checked 10 ports; return; }
  local ports p pids pid cwd bad="" root fixp=""
  ports=$(fc_get '(.commands.dev.parallel_ports // [])[]')
  [ -n "$ports" ] || { report 10 ports ok "no parallel_ports configured"; return; }
  root=$(fc_get .workspace.root); root="${root/#\~/$HOME}"
  case "$root" in /*) ;; *) root="$REPO_PATH/$root" ;; esac
  for p in $ports; do
    pids=$(lsof -nP -iTCP:"$p" -sTCP:LISTEN -t 2>/dev/null || true)
    [ -n "$pids" ] || continue
    for pid in $pids; do
      # held by a live verifier = a process running inside one of this project's worktrees
      cwd=$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -n 1)
      case "$cwd" in "$root"/*|"$REPO_PATH") ;; *) bad="$bad $p(pid $pid)"; [ -n "$fixp" ] || fixp="$p" ;; esac
    done
  done
  if [ -n "$bad" ]; then report 10 ports FAIL "held by something else:$bad" "manual:See what holds port $fixp with: lsof -nP -iTCP:$fixp -sTCP:LISTEN. Stop that process, or change commands.dev.parallel_ports in $CONFIG"; else report 10 ports ok "parallel_ports are free or held by a verifier"; fi
}

# 11. installed scripts match the engine's origin/main
# The gate and the sync jobs run from copies of the scripts; merging a change does not update them. Compares each copy
# that an installed job runs with the engine clone's origin/main as last fetched (nothing is fetched: the doctor changes
# nothing). A copy no job runs (for example old files left in a project's state dir after the shared factory dir was
# introduced) is not compared: it is named, and can be removed.
engine_clone() {  # sets ENG: the engine clone the installers run from
  ENG="${FACTORY_ENGINE:-}"
  [ -n "$ENG" ] || { [ -s "$GLOBAL/factory-engine" ] && ENG=$(head -n 1 "$GLOBAL/factory-engine"); }
  [ -n "$ENG" ] || { [ -s "$GLOBAL/factory-repo" ] && ENG=$(head -n 1 "$GLOBAL/factory-repo"); }
  [ -n "$ENG" ] || ENG="$ENGINE"
}
# sync_cmd board: the installer command that puts a sync job (script and directories) right. On a shared gate it
# always has --factory-dir, so the job gets the registry's state dir and the factory dir; without it the installer would
# take the directories from factory.yaml.
sync_cmd() {
  local proj="" fd=""
  engine_clone
  [ "$ENG" = "$REPO_PATH" ] || proj=" --project $(printf '%q' "$REPO_PATH")"
  [ ! -f "$GLOBAL/projects.yaml" ] || fd=" --factory-dir $(printf '%q' "$GLOBAL")"
  printf '%s%s%s' "$(printf '%q' "$ENG/scripts/install-$1-sync.sh")" "$proj" "$fd"
}
# job_value <plist> <key>: the value on the line after <key>KEY</key>.
job_value() { awk -v k="<key>$2</key>" 'index($0, k) { getline; gsub(/^[^>]*>|<[^<]*$/, ""); print; exit }' "$1" 2>/dev/null; }
# job_dir <plist> <script name>: the folder of the script a launchd job runs (empty when there is no such job).
job_dir() {
  local s
  s=$({ grep -oE "<string>[^<]*/$2</string>" "$1" 2>/dev/null || true; } | head -n 1 | sed -e 's|<string>||' -e 's|</string>||')
  [ -z "$s" ] || printf '%s' "${s%/*}"
}
check_scripts() {
  [ $CFG_OK = 1 ] || { not_checked 11 scripts; return; }
  local rel d f rec ref sha proj="" bad="" tree="" gate_cmd="" board_cmd="" tag eng la prefix bd used unused="" seen
  engine_clone; eng="$ENG"
  rel=0; [ ! -f "$eng/RELEASE" ] || rel=1
  if [ $rel = 1 ]; then ref="release $(head -n 1 "$eng/VERSION" 2>/dev/null)"; sha=""   # compared with the files in the release folder
  else
    ref=origin/main
    sha=$(git -C "$eng" rev-parse --short "$ref" 2>/dev/null) || { report 11 scripts FAIL "cannot compare: no $ref in the engine clone $eng" "run:git -C $(q "$eng") fetch origin"; return; }
  fi
  [ "$eng" = "$REPO_PATH" ] || proj=" --project $(printf '%q' "$REPO_PATH")"
  la="$HOME/Library/LaunchAgents"; prefix=$(fc_get .paths.launchd_prefix)
  bd=$(job_dir "$la/$prefix.board-sync.plist" sync-board.sh)
  # the copies a job runs: everything in the gate's folder, the board script and the config loader beside it
  used=" "
  for f in watcher-gate.sh factory-gate.sh run-summary.sh factory-config.sh lib-linear-token.sh render-prompt.sh render-prompt.jq; do used="$used$GLOBAL/$f "; done
  [ -z "$bd" ] || used="$used$bd/sync-board.sh $bd/factory-config.sh $bd/lib-linear-token.sh "
  local board_f="" gate_f=""
  seen=" "
  for d in "$GLOBAL" ${STATE:+"$STATE"} ${bd:+"$bd"}; do
    case "$seen" in *" $d "*) continue ;; esac
    seen="$seen$d "
    for f in watcher-gate.sh factory-gate.sh run-summary.sh factory-config.sh lib-linear-token.sh render-prompt.sh render-prompt.jq sync-board.sh; do
      [ -f "$d/$f" ] || continue
      case "$used" in *" $d/$f "*) ;; *) unused="$unused $d/$f"; continue ;; esac
      if [ $rel = 1 ]; then
        [ -f "$eng/scripts/$f" ] || continue
        cmp -s "$eng/scripts/$f" "$d/$f" && continue
      else
        git -C "$eng" cat-file -e "$ref:scripts/$f" 2>/dev/null || continue
        git -C "$eng" show "$ref:scripts/$f" 2>/dev/null | cmp -s - "$d/$f" && continue
      fi
      tag=$(grep "^$f " "$d/installed-from" 2>/dev/null | cut -d" " -f2 | tail -n 1)
      case "$f" in
        sync-board.sh) board_f="$board_f $f" ;;
        factory-config.sh|lib-linear-token.sh) if [ "$d" = "$GLOBAL" ]; then gate_f="$gate_f $f"; else board_f="$board_f $f"; fi ;;
        *) gate_f="$gate_f $f" ;;
      esac
      bad="$bad $d/$f"
      [ "$tag" != tree ] || tree="$tree $d/$f"
    done
  done
  unused=${unused# }
  local un=""; [ -z "$unused" ] || un=" Not run by any job, so not compared (can be removed): $unused."
  if [ -z "$bad" ]; then
    if [ $rel = 1 ]; then report 11 scripts ok "installed scripts match the $ref in $eng.$un"; else report 11 scripts ok "installed scripts match $ref $sha (as last fetched; not fetched now).$un"; fi
    return
  fi
  [ -z "$board_f" ] || board_cmd="; $(sync_cmd board)"
  [ -z "$gate_f" ] || gate_cmd="; $(printf '%q' "$eng/scripts/install-watcher-gate.sh")$proj"
  if [ $rel = 1 ]; then
    rec="installed scripts differ from the $ref in $eng:$bad.$un Update: $(printf '%q' "$eng/factory/bin/factory") upgrade"
  else
    rec="installed scripts differ from $ref $sha (as last fetched; not fetched now):$bad."
    [ -z "$tree" ] || rec="$rec Installed with --from-working-tree:$tree."
    rec="$rec$un Update: git -C $(printf '%q' "$eng") pull --ff-only"
    rec="$rec$gate_cmd$board_cmd"
  fi
  local fixs
  if [ $rel = 1 ]; then fixs="$(q "$eng/factory/bin/factory") upgrade"
  else fixs="git -C $(q "$eng") pull --ff-only$gate_cmd$board_cmd"; fi
  report 11 scripts FAIL "$rec" "run:$fixs"
}

# 12. the dashboard: its launchd job is loaded and the page answers
# One dashboard per Mac. dashboard.enabled and dashboard.port are Mac-wide: the registry's global: block when there is one, else factory.yaml.
check_dashboard() {
  [ $CFG_OK = 1 ] || { not_checked 12 dashboard; return; }
  local en port label=com.bulletfarm.dashboard cmd
  if [ -f "$GLOBAL/projects.yaml" ]; then
    en=$(yq '.global.dashboard.enabled' "$GLOBAL/projects.yaml" 2>/dev/null); port=$(yq '.global.dashboard.port' "$GLOBAL/projects.yaml" 2>/dev/null)
  else
    en=$(fc_get .dashboard.enabled); port=$(fc_get .dashboard.port)
  fi
  case "$port" in ''|null) port=27272 ;; esac
  [ "$en" != false ] || { report 12 dashboard ok "disabled (dashboard.enabled is false)"; return; }
  if ! launchctl list "$label" >/dev/null 2>&1; then
    cmd="$(printf '%q' "$ENGINE/scripts/install-dashboard.sh")"
    [ "$ENGINE" = "$REPO_PATH" ] || cmd="$cmd --project $(printf '%q' "$REPO_PATH")"
    [ ! -f "$GLOBAL/projects.yaml" ] || cmd="$cmd --factory-dir $(printf '%q' "$GLOBAL")"
    report 12 dashboard FAIL "$label is not loaded. Install it: $cmd" "run:$cmd"
    return
  fi
  if ! curl -sf -o /dev/null --max-time 3 "http://127.0.0.1:$port/api/config"; then
    report 12 dashboard FAIL "$label is loaded but http://127.0.0.1:$port/ does not answer; see dashboard.log in the log folder" "run:tail -n 50 $(q "$LOGD/dashboard.log")"
    return
  fi
  # The page is built at install time from scripts/dashboard/web: it must come from the source origin/main has now.
  local eng="${FACTORY_ENGINE:-}" want have mode
  [ -n "$eng" ] || { [ -s "$GLOBAL/factory-engine" ] && eng=$(head -n 1 "$GLOBAL/factory-engine"); }
  [ -n "$eng" ] || { [ -s "$GLOBAL/factory-repo" ] && eng=$(head -n 1 "$GLOBAL/factory-repo"); }
  [ -n "$eng" ] || eng="$ENGINE"
  if [ -f "$eng/RELEASE" ]; then want=$(head -n 1 "$eng/VERSION" 2>/dev/null) || want=""   # a release's page is built into the archive; its id is the version
  else want=$(git -C "$eng" rev-parse origin/main:scripts/dashboard/web 2>/dev/null) || want=""; fi
  if [ -n "$want" ]; then
    have=$(cut -d' ' -f1 "$GLOBAL/dashboard/build-source" 2>/dev/null || true); mode=$(cut -d' ' -f2 "$GLOBAL/dashboard/build-source" 2>/dev/null || true)
    if [ "$have" != "$want" ]; then
      cmd="$(printf '%q' "$eng/scripts/install-dashboard.sh")"
      [ "$eng" = "$REPO_PATH" ] || cmd="$cmd --project $(printf '%q' "$REPO_PATH")"
      [ ! -f "$GLOBAL/projects.yaml" ] || cmd="$cmd --factory-dir $(printf '%q' "$GLOBAL")"
      if [ -f "$eng/RELEASE" ]; then
        report 12 dashboard FAIL "$label is loaded, but its page is from ${have:-no known release}, not the release $want in $eng. Update it: $(printf '%q' "$eng/factory/bin/factory") upgrade" "run:$(q "$eng/factory/bin/factory") upgrade"
        return
      fi
      report 12 dashboard FAIL "$label is loaded, but its page was built from $([ "$mode" = tree ] && echo "a working tree, not from the source origin/main has" || echo "older source than origin/main has") (as last fetched). It needs Node 24. Rebuild and install it: git -C $(printf '%q' "$eng") pull --ff-only; $cmd" "run:git -C $(q "$eng") pull --ff-only; $cmd"
      return
    fi
  fi
  local ts_host ts_login ts_note=""
  if [ -f "$GLOBAL/projects.yaml" ]; then
    ts_host=$(yq '.global.dashboard.tailscale_host' "$GLOBAL/projects.yaml" 2>/dev/null); ts_login=$(yq '.global.dashboard.tailscale_login' "$GLOBAL/projects.yaml" 2>/dev/null)
  else
    ts_host=$(fc_get .dashboard.tailscale_host); ts_login=$(fc_get .dashboard.tailscale_login)
  fi
  [ "$ts_host" != null ] || ts_host=""; [ "$ts_login" != null ] || ts_login=""
  if [ -n "$ts_host$ts_login" ]; then
    local ts_err
    if ts_err=$(tailscale_problem "$ts_host" "$ts_login" "$port"); then
      ts_note="; Tailscale serves it at https://$ts_host/ for $ts_login"
    else
      local tsfix; tsfix=$(sed -n 's/.*[Rr]un: //p' <<< "$ts_err" | head -n 1)
      if [ -n "$tsfix" ]; then report 12 dashboard FAIL "$ts_err" "run:$tsfix"
      else report 12 dashboard FAIL "$ts_err" "manual:Set both dashboard.tailscale_host and dashboard.tailscale_login (in the registry's global: block, or factory.yaml)"; fi
      return
    fi
  fi
  report 12 dashboard ok "$label loaded; http://bulletfarm.localhost:$port/ answers (also http://127.0.0.1:$port/); its page is built from the current source$ts_note"
}

# BUL-61: with dashboard.tailscale_host set, Tailscale must be serving the dashboard (HTTPS, tailnet only) and Funnel must not.
# Prints why and returns 1 on a problem. FACTORY_TAILSCALE names the tailscale command (tests stub it).
tailscale_problem() {
  local host login port ts want_cmd
  host=$(printf '%s' "$1" | tr 'A-Z' 'a-z'); login="$2"; port="$3"
  if [ -z "$host" ] || [ -z "$login" ]; then
    echo "dashboard.tailscale_host and dashboard.tailscale_login must both be set (host '${host:-unset}', login '${login:-unset}'); the dashboard accepts the Tailscale host only with both"
    return 1
  fi
  ts="${FACTORY_TAILSCALE:-}"
  [ -n "$ts" ] || ts=$(command -v tailscale 2>/dev/null || true)
  [ -n "$ts" ] || { [ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ] && ts=/Applications/Tailscale.app/Contents/MacOS/Tailscale; }
  want_cmd="tailscale serve --bg --https=443 http://127.0.0.1:$port"
  if [ -z "$ts" ]; then
    echo "dashboard.tailscale_host is set but the tailscale command was not found. Install Tailscale and sign in, then run: $want_cmd"
    return 1
  fi
  local js
  if ! js=$("$ts" serve status --json 2>/dev/null) || ! jq -e . >/dev/null 2>&1 <<< "$js"; then
    echo "dashboard.tailscale_host is set but 'tailscale serve status --json' failed. Is Tailscale running and signed in? Then run: $want_cmd"
    return 1
  fi
  local serving funnel
  serving=$(jq -r --arg k "$host:443" --arg p "$port" '
    [(.Web // {}) | to_entries[] | select((.key | ascii_downcase) == $k)
     | (.value.Handlers // {}) | to_entries[] | .value.Proxy // empty
     | select(test("^https?://(127\\.0\\.0\\.1|localhost|\\[::1\\]):" + $p + "/?$"))] | length' <<< "$js" 2>/dev/null || echo 0)
  if [ "${serving:-0}" -lt 1 ]; then
    echo "Tailscale is not serving the dashboard at https://$host/. Run: $want_cmd"
    return 1
  fi
  funnel=$(jq -r --arg p "$port" '
    (.AllowFunnel // {}) as $f
    | [(.Web // {}) | to_entries[]
       | select(($f[.key] // false) == true)
       | (.value.Handlers // {}) | to_entries[] | .value.Proxy // empty
       | select(test(":" + $p + "/?$"))] | length' <<< "$js" 2>/dev/null || echo 0)
  if [ "${funnel:-0}" -gt 0 ]; then
    echo "Tailscale Funnel exposes the dashboard to the public internet, which is not supported. Run: tailscale funnel --https=443 off"
    return 1
  fi
  return 0
}

# 13. the Linear connector is added in Claude Code
# Read without starting a run: `claude mcp list` health-checks every server (it starts them), and a connector added in
# claude.ai is not in any config file. What can be read is ~/.claude.json: a Linear server added with `claude mcp add`
# (top level or for this repo), the repo's .mcp.json, and claudeAiMcpEverConnected, the claude.ai connectors this login
# has connected. Limit: that last list says the connector was once connected, not that it is on now.
check_connector() {
  [ $CFG_OK = 1 ] || { not_checked 13 connector; return; }
  local cj="${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json" found=""
  if [ -f "$cj" ]; then
    found=$(jq -r --arg r "${REPO_PATH%/}" '
      [ (.mcpServers // {} | keys[]), ((.projects // {})[$r].mcpServers // {} | keys[]), (.claudeAiMcpEverConnected // [] | .[]) ]
      | map(select(type == "string" and test("linear"; "i"))) | first // empty' "$cj" 2>/dev/null || true)
  fi
  if [ -z "$found" ] && [ -f "$REPO_PATH/.mcp.json" ]; then
    found=$(jq -r '[(.mcpServers // {} | keys[]) | select(test("linear"; "i"))] | first // empty' "$REPO_PATH/.mcp.json" 2>/dev/null || true)
  fi
  if [ -n "$found" ]; then report 13 connector ok "Claude Code has a Linear connector configured ('$found', it was connected or added); whether it is signed in now is not checked"
  else report 13 connector FAIL "no Linear connector found in Claude Code (looked in $cj and $REPO_PATH/.mcp.json)" "manual:Run claude mcp add --transport http linear https://mcp.linear.app/mcp, then run /mcp in Claude Code to sign in"; fi
}

i=0
for c in check_tools check_github check_config check_templates check_secrets check_tracker check_repo check_dirs check_launchd check_ports check_scripts check_dashboard check_connector; do
  i=$((i + 1))
  [ "$ONLY" = " " ] || case "$ONLY" in *" $i "*) ;; *) continue ;; esac
  "$c"
done
if [ "$JSON" = 1 ]; then printf '%s' "$JSON_ITEMS" | jq -s .; fi
if [ $FAILS -gt 0 ]; then echo "factory doctor: $FAILS check(s) failed" >&2; exit 1; fi
[ "$JSON" = 1 ] || echo "factory doctor: all checks passed"
