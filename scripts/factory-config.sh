#!/bin/bash
# Factory config loader. Source it; it only defines functions.
#   factory_config_load  reads factory.yaml, validates it, sets FACTORY_CONFIG_JSON (a file) and returns 0,
#                        or logs why there is no usable config and returns 1.
# Needs: yq (mikefarah v4), jq. Uses from the caller: REPO, STATE_DIR, DRY_RUN, log().
# Source: $FACTORY_CONFIG if set, else origin/main:factory.yaml, else $REPO/factory.yaml (bootstrap fallback).
# An invalid file keeps $STATE_DIR/config.lastgood.json; each distinct problem is logged once.
# Design: docs/factory/config.schema.md. Unknown keys are ignored (kept as they are); model choice is not in this file: see factory-models.yaml (docs/factory/models.md).

# Table: [key, type, required, default]. Types: ne (non-empty string), str, int, bool, list (of strings), map,
# nat (whole number, 0 or more), sizes (list of S, M, L), enum:a|b (one of those words).
# A string default may use <slug>, <name>, <owner>; a null default means "optional, left unset".
read -r -d '' FACTORY_CONFIG_JQ <<'JQ' || true   # read returns 1 at the end of the heredoc; the loader may be sourced under set -e
def tname: if . == null then "null" elif type == "string" and length == 0 then "an empty string" else type end;
def okt($t):
  if $t == "ne" then type == "string" and length > 0
  elif $t == "str" then type == "string"
  elif $t == "int" then type == "number" and . == floor
  elif $t == "bool" then type == "boolean"
  elif $t == "list" then type == "array" and all(.[]; type == "string")
  elif $t == "map" then type == "object"
  elif $t == "sizes" then type == "array" and all(.[]; IN("S", "M", "L"))
  elif ($t | startswith("enum:")) then . as $v | type == "string" and any($t | ltrimstr("enum:") | split("|")[]; . == $v)
  elif $t == "nat" then type == "number" and . == floor and . >= 0
  else true end;
def fill($d; $doc): if ($d | type) == "string" then
    $d | gsub("<slug>"; $doc.project.slug) | gsub("<name>"; $doc.project.name) | gsub("<owner>"; (($doc.people.owner.name // "") | split(" ")[0]))
  else $d end;
[
 ["project","map",true,null],
 ["project.name","ne",true,null], ["project.slug","ne",true,null], ["project.repo_path","ne",true,null],
 ["project.github","ne",true,null], ["project.default_branch","ne",false,"main"], ["project.branch_prefix","ne",true,null],
 ["project.rules_file","ne",false,"CLAUDE.md"], ["project.context_docs","list",false,[]],
 ["project.pr_template","ne",false,".github/pull_request_template.md"], ["project.issue_template","ne",false,"docs/issue-template.md"],
 ["tracker","map",true,null],
 ["tracker.kind","ne",false,"linear"], ["tracker.api_url","ne",false,"https://api.linear.app/graphql"],
 ["tracker.workspace_name","ne",false,"<name>"], ["tracker.workspace_url","str",false,null],
 ["tracker.team_key","ne",true,null],
 ["tracker.key_keychain_service","ne",false,"<slug>-linear"], ["tracker.app_keychain_service","ne",false,"<slug>-linear-app"],
 ["tracker.app_name","ne",false,"<name> Factory"], ["tracker.bot_prefix","ne",false,"🤖"], ["tracker.claim_text","ne",false,"Claimed"],
 ["tracker.projects","list",false,[]],
 ["tracker.statuses","map",false,{}],
 ["tracker.statuses.spec","ne",false,"Spec"], ["tracker.statuses.ready_to_implement","ne",false,"Ready to implement"],
 ["tracker.statuses.in_progress","ne",false,"In Progress"], ["tracker.statuses.in_review","ne",false,"In Review"],
 ["tracker.statuses.ready","ne",false,"Ready"], ["tracker.statuses.needs_action","ne",false,"Needs action"],
 ["tracker.statuses.done","ne",false,"Done"],
 ["tracker.labels","map",false,{}],
 ["tracker.labels.watcher","ne",false,"watcher"], ["tracker.labels.queued","ne",false,"queued"],
 ["tracker.labels.needs_human","ne",false,"needs-human"], ["tracker.labels.agent_question","ne",false,"agent-question"],
 ["tracker.labels.parallel_safe","ne",false,"parallel-safe"], ["tracker.labels.agent_prefix","ne",false,"agent:"],
 ["tracker.labels.agent_roles","list",false,["implementer","reviewer","verifier","upkeep"]],
 ["tracker.labels.area_group","ne",false,"area"], ["tracker.labels.size_group","ne",false,"size"],
 ["tracker.labels.auto_pickup","ne",false,"auto-pickup"], ["tracker.labels.no_auto_pickup","ne",false,"no-auto-pickup"],
 ["tracker.labels.auto_merge","ne",false,"auto-merge"], ["tracker.labels.no_auto_merge","ne",false,"no-auto-merge"],
 ["people","map",true,null], ["people.owner","map",true,null], ["people.owner.name","ne",true,null],
 ["people.owner.short_name","ne",false,"<owner>"],
 ["workspace","map",false,{}], ["workspace.root","ne",false,".claude/worktrees"],
 ["commands","map",false,{}], ["commands.env","str",false,null], ["commands.install","list",false,[]],
 ["areas","list",false,[]],
 ["sizes","map",false,{}], ["sizes.caps_minutes","map",false,{"S":45,"M":90,"L":150}],
 ["sizes.default_cap_minutes","int",false,150], ["sizes.max_run_cap_minutes","int",false,240],
 ["limits","map",false,{}],
 ["limits.tick_seconds","int",false,120], ["limits.max_issues_per_run","int",false,3], ["limits.stale_claim_seconds","int",false,10800],
 ["limits.relaunch_same_seconds","int",false,3600], ["limits.idle_kill_seconds","int",false,1200], ["limits.kill_grace_seconds","int",false,5],
 ["limits.upkeep_cap_minutes","int",false,150], ["limits.new_lock_grace_seconds","int",false,600], ["limits.orphan_grace_seconds","int",false,600],
 ["limits.backoff_default_seconds","int",false,1800], ["limits.backoff_max_reset_seconds","int",false,21600],
 ["limits.usage_limit_pattern","ne",false,"spend limit|usage limit|rate limit"],
 ["limits.max_finish_attempts","int",false,2], ["limits.max_upkeep_attempts","int",false,2], ["limits.max_upkeep_prs","int",false,3],
 ["limits.write_error_log_seconds","int",false,3600], ["limits.park_max_attempts","int",false,3], ["limits.park_pause_seconds","int",false,3600], ["limits.state_file_max_records","int",false,200],
 ["limits.gate_log_max_lines","int",false,4000], ["limits.gate_log_keep_lines","int",false,2000],
 ["limits.run_log_retention_days","int",false,14], ["limits.run_log_keep_count","int",false,50],
 ["limits.build_minutes","int",false,60], ["limits.review_fix_minutes","int",false,45], ["limits.review_rounds","int",false,2],
 ["limits.ci_wait_minutes","int",false,10], ["limits.tracker_read_timeout_seconds","int",false,20],
 ["limits.tracker_write_timeout_seconds","int",false,30], ["limits.git_net_low_speed_seconds","int",false,30],
 ["limits.tracker_page_size","int",false,50],
 ["limits.net_call_timeout_seconds","int",false,30], ["limits.sleep_gap_seconds","int",false,600], ["limits.keep_awake_during_run","bool",false,true],
 ["ci","map",false,{}], ["ci.required_check","ne",false,"CI OK"],
 ["ci.ready_red_conclusions","list",false,["FAILURE","TIMED_OUT","CANCELLED","STARTUP_FAILURE","ACTION_REQUIRED"]],
 ["ci.upkeep_failed_conclusions","list",false,["FAILURE","TIMED_OUT","STARTUP_FAILURE"]],
 ["automation","map",false,{}],
 ["automation.pickup","map",false,{}], ["automation.pickup.enabled","bool",false,false], ["automation.pickup.sizes","sizes",false,["S","M"]],
 ["automation.pickup.require_sections","list",false,["Spec","Acceptance criteria"]], ["automation.pickup.quiet_minutes","nat",false,30],
 ["automation.pickup.max_per_day","nat",false,3],
 ["automation.merge","map",false,{}], ["automation.merge.enabled","bool",false,false], ["automation.merge.sizes","sizes",false,["S","M"]],
 ["automation.merge.wait_minutes","nat",false,30], ["automation.merge.max_changed_lines","nat",false,400],
 ["automation.merge.protected_paths","list",false,[]], ["automation.merge.skip_patterns","list",false,[]], ["automation.merge.method","enum:squash|merge|rebase",false,"squash"],
 ["paths","map",false,{}],
 ["paths.state_dir","ne",false,"~/Library/Application Support/<slug>"], ["paths.log_dir","ne",false,"~/Library/Logs/<slug>-watcher"],
 ["paths.claude_bin","ne",false,"~/.local/bin/claude"], ["paths.launchd_prefix","ne",false,"com.<slug>"],
 ["paths.launchd_path","ne",false,"~/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"],
 ["board","map",false,{}],
 ["board.interval_seconds","int",false,60], ["board.done_days","int",false,7], ["board.stale_gate_seconds","int",false,300],
 ["dashboard","map",false,{}],
 ["dashboard.enabled","bool",false,true], ["dashboard.port","int",false,27272],
 ["dashboard.tailscale_host","ne",false,null], ["dashboard.tailscale_login","ne",false,null],
 ["notify","map",false,{}],
 ["notify.enabled","bool",false,true], ["notify.title","ne",false,"<name> watcher"], ["notify.command","str",false,null],
 ["ui_review","map",false,{}],
 ["ui_review.enabled","bool",false,false], ["ui_review.max_screenshots","int",false,4], ["ui_review.max_image_width","int",false,1280],
 ["ui_review.max_findings","int",false,6], ["ui_review.design_docs","list",false,[]], ["ui_review.blocking","bool",false,false],
 ["prompts","map",false,{}],
 ["prompts.dir","ne",false,"factory/prompts"], ["prompts.sweep","ne",false,"sweep-task.md"],
 ["prompts.finish","ne",false,"finish-task.md"], ["prompts.upkeep","ne",false,"upkeep-task.md"]
] as $rows
| if ($in | type) != "object" then {ok: false, problems: ["factory.yaml: the top level must be a mapping, got \($in | tname)"], config: null}
  else
    reduce $rows[] as $r ({doc: $in, probs: []};
      ($r[0] | split(".")) as $p
      | (.doc | try getpath($p) catch null) as $v
      | if $v == null then
          if $r[2] then .probs += ["\($r[0]): required key is missing"]
          elif $r[3] == null then .
          else .doc = (.doc | try setpath($p; fill($r[3]; .)) catch .) end
        elif ($v | okt($r[1])) then .
        else .probs += ["\($r[0]): expected \(if $r[1] == "ne" then "a non-empty string" elif $r[1] == "list" then "a list of strings" elif $r[1] == "sizes" then "a list of S, M or L" elif $r[1] == "nat" then "a whole number, 0 or more" elif ($r[1] | startswith("enum:")) then "one of \($r[1] | ltrimstr("enum:") | split("|") | join(", "))" else $r[1] end), got \($v | tname)"] end)
    | {ok: (.probs | length == 0), problems: .probs, config: .doc}
  end
JQ

# _factory_config_source: prints the YAML file to read (a temp file when taken from git), or nothing.
_factory_config_source() {
  local tmp
  if [ -n "${FACTORY_CONFIG:-}" ]; then [ -f "$FACTORY_CONFIG" ] && printf '%s\n' "$FACTORY_CONFIG"; return 0; fi
  tmp=$(mktemp "${TMPDIR:-/tmp}/factory-yaml.XXXXXX")
  if git -C "$REPO" show "origin/main:factory.yaml" > "$tmp" 2>/dev/null && [ -s "$tmp" ]; then printf '%s\n' "$tmp"; return 0; fi
  rm -f "$tmp"
  [ -f "$REPO/factory.yaml" ] && printf '%s\n' "$REPO/factory.yaml"
  return 0
}

# The dashboard's config editor (scripts/dashboard/configedit.py) runs this on a candidate file before it writes anything; keep the name and the output.
# _factory_config_check <yaml file>: prints "ok" and the config JSON, or "bad" and one problem per line.
_factory_config_check() {
  local json res
  command -v yq >/dev/null 2>&1 || { printf 'bad\nyq not found (brew install yq)\n'; return; }
  if ! json=$(yq -o=json '.' "$1" 2>&1); then
    printf 'bad\nfactory.yaml: not valid YAML (%s)\n' "$(printf '%s' "$json" | head -n 1 | cut -c1-160)"; return
  fi
  if ! res=$(jq -nc --argjson in "$json" "$FACTORY_CONFIG_JQ" 2>&1); then
    printf 'bad\nfactory.yaml: could not be checked (%s)\n' "$(printf '%s' "$res" | head -n 1 | cut -c1-160)"; return
  fi
  if [ "$(jq -r .ok <<< "$res")" = true ]; then
    # skip_patterns are extended regular expressions: one that grep cannot compile is a config error, never a condition left off
    local pat bad=""
    while IFS= read -r pat; do
      [ -n "$pat" ] || continue
      printf '' | LC_ALL=C grep -E -e "$pat" >/dev/null 2>&1; [ $? -le 1 ] || bad="${bad}automation.merge.skip_patterns: not a valid extended regular expression: $pat"$'\n'
    done < <(jq -r '.config.automation.merge.skip_patterns[]?' <<< "$res")
    if jq -e '.config.automation.merge.skip_patterns | any(.[]?; . == "" or contains("\n"))' >/dev/null <<< "$res"; then
      bad="${bad}automation.merge.skip_patterns: a pattern must not be empty or span lines"$'\n'
    fi
    if [ -n "$bad" ]; then printf 'bad\n%s' "$bad"; return; fi
    printf 'ok\n%s\n' "$(jq -c .config <<< "$res")"
  else printf 'bad\n'; jq -r '.problems[]' <<< "$res"; fi
}

FACTORY_CONFIG_JSON=""   # file holding the config for this tick
factory_config_load() {
  local src out first seen_file good cur problems p had_seen=0
  seen_file="$STATE_DIR/config-problems-seen"; good="$STATE_DIR/config.lastgood.json"; cur="$STATE_DIR/config.json"
  FACTORY_CONFIG_JSON=""
  src=$(_factory_config_source)
  if [ -z "$src" ]; then out=$(printf 'bad\nfactory.yaml: not found on origin/main or in %s\n' "$REPO")
  else out=$(_factory_config_check "$src"); fi
  case "$src" in "${TMPDIR:-/tmp}"/factory-yaml.*) rm -f "$src" ;; esac
  first=$(printf '%s\n' "$out" | head -n 1)
  [ -s "$seen_file" ] && had_seen=1
  if [ "$first" = ok ]; then
    out=$(printf '%s\n' "$out" | sed -n 2p)
    if [ "${DRY_RUN:-0}" = 1 ]; then
      # A dry run keeps nothing: the config goes to one temp file, reused by later loads in this process.
      [ -n "${_FACTORY_DRY_TMP:-}" ] || { _FACTORY_DRY_TMP=$(mktemp "${TMPDIR:-/tmp}/factory-config.XXXXXX"); trap 'rm -f "$_FACTORY_DRY_TMP"' EXIT; }
      FACTORY_CONFIG_JSON=$_FACTORY_DRY_TMP; printf '%s\n' "$out" > "$FACTORY_CONFIG_JSON"
    else
      printf '%s\n' "$out" > "$good.tmp" && mv "$good.tmp" "$good"
      printf '%s\n' "$out" > "$cur.tmp" && mv "$cur.tmp" "$cur"
      FACTORY_CONFIG_JSON=$cur
      rm -f "$seen_file"
    fi
    [ $had_seen = 1 ] && log "config ok again"
    return 0
  fi
  problems=$(printf '%s\n' "$out" | tail -n +2)
  if [ -s "$good" ]; then FACTORY_CONFIG_JSON=$good; problems=$(printf '%s\nkeeping the last good config' "$problems")
  else problems=$(printf '%s\nno last good config; no run started' "$problems"); fi
  # One log line per distinct problem. A dry run logs them all and remembers nothing.
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if [ "${DRY_RUN:-0}" = 1 ] || ! grep -qxF -- "$p" "$seen_file" 2>/dev/null; then log "config: $p"; fi
  done <<< "$problems"
  [ "${DRY_RUN:-0}" = 1 ] || printf '%s\n' "$problems" > "$seen_file"
  [ -n "$FACTORY_CONFIG_JSON" ]
}

# ---- P2 helpers: env overrides, paths and a quiet bootstrap ----
# factory_expand <path>: a leading ~ becomes $HOME.
factory_expand() { case "$1" in "~") printf '%s' "$HOME";; "~/"*) printf '%s/%s' "$HOME" "${1#\~/}";; *) printf '%s' "$1";; esac; }

# factory_env_prefix: the prefix of this project's override variables (<PREFIX>_REPO, <PREFIX>_STATE_DIR, ...).
# FACTORY_ENV_PREFIX if set, else guessed from an override already in the environment, else empty
# (factory_set_env_prefix then derives it from the slug once the config is known).
factory_env_prefix() {
  if [ -n "${FACTORY_ENV_PREFIX:-}" ]; then printf '%s' "$FACTORY_ENV_PREFIX"; return; fi
  env | sed -En 's/^([A-Z][A-Z0-9_]*)_(REPO|STATE_DIR|LOG_DIR)=.*/\1/p' | grep -vx FACTORY | head -n 1 || true
}
# factory_set_env_prefix <slug>: sets ENVP from the slug when the environment gave none.
factory_set_env_prefix() {
  [ -n "${ENVP:-}" ] || ENVP=$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]' | tr -c 'A-Z0-9' '_')
}
# ov <NAME>: the value of the override variable <PREFIX>_<NAME>, or empty.
ov() { [ -n "${ENVP:-}" ] || return 0; local n="${ENVP}_$1"; printf '%s' "${!n:-}"; }

# factory_bootstrap: before STATE_DIR is known, reads the config quietly and sets BOOT_JSON (the whole config), BOOT_SLUG, BOOT_STATE_DIR,
# BOOT_LOG_DIR (paths expanded). Leaves them empty when there is no valid config. Needs REPO.
BOOT_SLUG=""; BOOT_STATE_DIR=""; BOOT_LOG_DIR=""; BOOT_JSON=""
factory_bootstrap() {
  local src out json
  src=$(_factory_config_source)
  [ -n "$src" ] || return 0
  out=$(_factory_config_check "$src")
  case "$src" in "${TMPDIR:-/tmp}"/factory-yaml.*) rm -f "$src" ;; esac
  [ "$(printf '%s\n' "$out" | head -n 1)" = ok ] || return 0
  json=$(printf '%s\n' "$out" | sed -n 2p)
  BOOT_JSON=$json
  BOOT_SLUG=$(jq -r '.project.slug' <<< "$json")
  BOOT_STATE_DIR=$(factory_expand "$(jq -r '.paths.state_dir' <<< "$json")")
  BOOT_LOG_DIR=$(factory_expand "$(jq -r '.paths.log_dir' <<< "$json")")
}
