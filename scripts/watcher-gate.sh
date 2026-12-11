#!/bin/bash
# Watcher gate.
#
# Run by launchd every tick. Asks the tracker's API (no Claude, no tokens)
# whether there's watcher work, and only then starts one headless Claude run of
# the watcher. With no sweep work it asks GitHub (gh, no Claude) whether an open
# PR on the project's branch prefix needs upkeep and starts a PR upkeep run instead (a finish run for an issue a dead run left In Review comes between). Never two runs at once; a run that goes quiet and idle or exceeds its size cap is killed.
#
#   watcher-gate.sh            normal run (launchd)
#   watcher-gate.sh --dry-run  print what it would do; never starts or kills anything
#
# Every project-specific value comes from factory.yaml (docs/factory/config.schema.md) through
# factory-config.sh, which sits next to this script. Env overrides win; their prefix is the upper-cased
# slug (<PREFIX>_REPO, <PREFIX>_STATE_DIR, ...) or FACTORY_ENV_PREFIX, and FACTORY_REPO / FACTORY_STATE_DIR /
# FACTORY_LOG_DIR are accepted as aliases. <PREFIX>_GLOBAL_DIR / FACTORY_GLOBAL_DIR moves the run lock, the back-off and the status file to a
# directory shared by several projects (default: the state dir). The tracker credentials live in the macOS Keychain
# (tracker.app_keychain_service + "-client" holds <client id>:<client secret>; lib-linear-token.sh fetches the token):  security add-generic-password -s <service> -a "$USER" -w
{ set +x; } 2>/dev/null   # never trace: the key passes through printf below
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

# One gate per Mac: the installer records the folder that owns it (same check as factory-gate.sh). A gate from any other
# folder starts no run and writes nothing to the tracker or project state; it logs why once. --dry-run still works.
OWNER_FILE="${FACTORY_OWNER_FILE:-$HOME/.factory/gate-owner}"
OWNER=$(head -n 1 "$OWNER_FILE" 2>/dev/null || true)
[ -d "$OWNER" ] || OWNER=""   # a recorded folder that no longer exists owns nothing: this gate runs
if [ -n "$OWNER" ] && [ "$OWNER" != "$HERE" ] && [ "$(cd "$OWNER" 2>/dev/null && pwd -P)" != "$(cd "$HERE" && pwd -P)" ]; then
  MSG="not the gate for this Mac: $OWNER owns it (recorded in $OWNER_FILE) and this one runs from $HERE; starting nothing."
  if [ $DRY_RUN = 1 ]; then echo "$MSG (dry run continues)"
  else
    # the message goes to the shared log folder (the owner's registry global.log_dir, else the default), not to a project's
    OLOG=$(yq '.global.log_dir // ""' "$OWNER/projects.yaml" 2>/dev/null || true)
    OLOG="${OLOG:-$HOME/Library/Logs/bullet-farm-watcher}"   # keep the default in step with factory-gate.sh
    case "$OLOG" in "~") OLOG="$HOME" ;; "~/"*) OLOG="$HOME/${OLOG#\~/}" ;; esac
    mkdir -p "$OLOG" 2>/dev/null
    if ! grep -qxF "$HERE" "$OLOG/not-owner-seen" 2>/dev/null; then
      printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$MSG" >> "$OLOG/gate.log"; printf '%s\n' "$HERE" >> "$OLOG/not-owner-seen"
    fi
    exit 0
  fi
fi

# The loader sits next to this script (the installer copies it along).
if [ ! -f "$HERE/factory-config.sh" ]; then echo "watcher-gate: factory-config.sh not found next to the gate; reinstall it" >&2; exit 0; fi
# shellcheck source=factory-config.sh
. "$HERE/factory-config.sh"
# The Linear token library sits next to it too (BUL-74): the app token and its renewal.
if [ ! -f "$HERE/lib-linear-token.sh" ]; then echo "watcher-gate: lib-linear-token.sh not found next to the gate; reinstall it" >&2; exit 0; fi
# shellcheck source=lib-linear-token.sh
. "$HERE/lib-linear-token.sh"

# Where things are, before the config is read: environment, then the repo the installer recorded, then this checkout.
ENVP=$(factory_env_prefix)
REPO="${FACTORY_REPO:-$(ov REPO)}"
[ -n "$REPO" ] || { [ -s "$HERE/factory-repo" ] && REPO=$(head -n 1 "$HERE/factory-repo"); }
[ -n "$REPO" ] || REPO="$(cd "$HERE/.." && pwd)"
# The engine (this gate's own repo: prompt templates, factory-models.yaml, scripts/*.sh the runs fetch) is the project's
# repo unless the installer recorded a separate Bullet Farm clone (--project install: factory-engine), FACTORY_ENGINE says so, or the gate is a neutral one (factory-repo).
ENGINE_REPO="${FACTORY_ENGINE:-$(ov ENGINE)}"
[ -n "$ENGINE_REPO" ] || { [ -s "$HERE/factory-engine" ] && ENGINE_REPO=$(head -n 1 "$HERE/factory-engine"); }
# A neutral factory dir (the driver sets FACTORY_NEUTRAL_GATE=1: the gate job records no project repo) belongs to no
# project, and its factory-repo file names the engine clone, not a project (BUL-45).
[ -n "$ENGINE_REPO" ] || { [ "${FACTORY_NEUTRAL_GATE:-}" = 1 ] && [ -s "$HERE/factory-repo" ] && ENGINE_REPO=$(head -n 1 "$HERE/factory-repo"); }
[ -n "$ENGINE_REPO" ] || ENGINE_REPO="$REPO"
# Release mode: the engine is an unpacked release folder (a RELEASE file, no .git). Its files are read as they are and
# never fetched; they change only when `factory upgrade` points this gate at a newer release.
ENGINE_RELEASE=0; [ ! -f "$ENGINE_REPO/RELEASE" ] || ENGINE_RELEASE=1
STATE_DIR="${FACTORY_STATE_DIR:-$(ov STATE_DIR)}"
LOG_DIR="${FACTORY_LOG_DIR:-$(ov LOG_DIR)}"
if [ -z "$STATE_DIR" ] || [ -z "$LOG_DIR" ]; then
  factory_bootstrap
  factory_set_env_prefix "${BOOT_SLUG:-factory}"
  [ -n "$STATE_DIR" ] || STATE_DIR="${BOOT_STATE_DIR:-$HOME/.factory/state}"
  [ -n "$LOG_DIR" ] || LOG_DIR="${BOOT_LOG_DIR:-$HOME/.factory/logs}"
fi
# Three things belong to the Mac, not to one project: the run lock, the usage-limit back-off and the status file.
# GLOBAL_DIR holds them. It defaults to the state dir (one project, exactly as before); several projects' gates
# can share one by setting <PREFIX>_GLOBAL_DIR or FACTORY_GLOBAL_DIR. Everything else stays per project in STATE_DIR.
GLOBAL_DIR="${FACTORY_GLOBAL_DIR:-$(ov GLOBAL_DIR)}"; GLOBAL_DIR="${GLOBAL_DIR:-$STATE_DIR}"
LOCK_DIR="$GLOBAL_DIR/watcher.lock"
FINGERPRINT_FILE="$STATE_DIR/last-launch"
BACKOFF_FILE="$GLOBAL_DIR/backoff-until"
FINISH_PENDING_FILE="$STATE_DIR/finish-pending"  # lines "<issue> <PR head sha>": left In Review by a dead run
FINISH_STATE_FILE="$STATE_DIR/finish-state"      # lines "<issue> <PR head sha> <attempts at this head>"
BACKOFF_SEEN_FILE="$GLOBAL_DIR/backoff-seen-log"
GH_BIN="${GH_BIN:-gh}"
RUN_SUMMARY_BIN="${RUN_SUMMARY_BIN:-$HERE/run-summary.sh}"   # installed next to the gate

mkdir -p "$STATE_DIR" "$GLOBAL_DIR" "$LOG_DIR"
GATE_LOG="$LOG_DIR/gate.log"
# Under factory-gate.sh several projects share one gate.log: the driver sets FACTORY_LOG_TAG and every line says whose it is.
LOG_TAG="${FACTORY_LOG_TAG:-}"
log() { printf '%s %s%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${LOG_TAG:+[$LOG_TAG] }" "$*" >> "$GATE_LOG"; [ $DRY_RUN = 1 ] && echo "$*"; }
# bounded <command...>: runs it with a hard time limit (net_call_timeout_seconds), so a call that hangs, say across a
# laptop sleep, fails and is retried on the next tick. perl's alarm stands in for timeout(1), which macOS lacks.
bounded() { perl -e 'alarm shift; exec @ARGV or exit 127' "${NET_TIMEOUT:-30}" "$@"; }
say() { [ $DRY_RUN = 1 ] && echo "$*"; return 0; }
NOW=$(date -u +%s)

# Factory config, once per tick. Nothing works without it, so with none valid and none remembered the gate stops
# here (the loader has logged why): no run starts and no stuck run is killed.
if ! factory_config_load; then exit 0; fi
CONFIG_OK=1
# The engine's branch: the project's default branch when they are one repo, else main (a Bullet Farm clone).
if [ "$ENGINE_REPO" = "$REPO" ]; then ENGINE_BRANCH=$(jq -r '.project.default_branch' "$FACTORY_CONFIG_JSON"); else ENGINE_BRANCH=main; fi
if [ $ENGINE_RELEASE = 1 ]; then ENGINE_BRANCH=release; fi
# engine_show <path in the engine>: the file's contents, from the release folder or from the engine clone's origin/<branch> (fails when there is none).
engine_show() {
  if [ $ENGINE_RELEASE = 1 ]; then cat "$ENGINE_REPO/$1" 2>/dev/null; else git -C "$ENGINE_REPO" show "origin/$ENGINE_BRANCH:$1" 2>/dev/null; fi
}
CFG_SLUG=$(jq -r '.project.slug' "$FACTORY_CONFIG_JSON")
factory_set_env_prefix "$CFG_SLUG"
# Logged when it changes, and straight to the log file (a dry run's output stays as it was).
if [ "$(cat "$STATE_DIR/config-slug-logged" 2>/dev/null)" != "$CFG_SLUG" ]; then
  printf '%s %s%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${LOG_TAG:+[$LOG_TAG] }" "config: loaded project $CFG_SLUG" >> "$GATE_LOG"
  [ $DRY_RUN = 0 ] && printf '%s\n' "$CFG_SLUG" > "$STATE_DIR/config-slug-logged"
fi

# Values from the config. IDLE_KILL_SECONDS, KILL_GRACE_SECONDS, CLAUDE_BIN and the API URL
# can be overridden from the environment.
_env_net="${NET_CALL_TIMEOUT_SECONDS:-}"; _env_idle="${IDLE_KILL_SECONDS:-}"; _env_grace="${KILL_GRACE_SECONDS:-}"; _env_claude="${CLAUDE_BIN:-}"; _env_api="${FACTORY_API_URL:-$(ov API_URL)}"
eval "$(jq -r '
  def v($n; $x): "\($n)=\($x | tostring | @sh)";
  . as $c | $c.tracker as $t | $t.statuses as $s | $t.labels as $l | $c.limits as $m | $c.sizes as $z | $c.prompts as $p | $c.ci as $ci | $c.notify as $n
  | v("PROJECT_NAME"; $c.project.name), v("DEFAULT_BRANCH"; $c.project.default_branch), v("BRANCH_PREFIX"; $c.project.branch_prefix),
    v("TEAM"; $t.team_key), v("BOT"; $t.bot_prefix), v("CLAIM_TEXT"; $t.claim_text), v("KEY_SERVICE"; $t.key_keychain_service), v("APP_SERVICE"; $t.app_keychain_service), v("OWNER_NAME"; $c.people.owner.name),
    v("API_URL"; $t.api_url), v("OWNER"; $c.people.owner.short_name),
    v("ST_RTI"; $s.ready_to_implement), v("ST_PROG"; $s.in_progress), v("ST_REVIEW"; $s.in_review), v("ST_READY"; $s.ready), v("ST_NEEDS"; $s.needs_action),
    v("L_WATCHER"; $l.watcher), v("L_QUEUED"; $l.queued), v("L_NEEDS_HUMAN"; $l.needs_human), v("L_AGENT"; $l.agent_prefix),
    v("CI_CHECK"; $ci.required_check), v("CI_RED"; $ci.ready_red_conclusions | tojson), v("CI_FAILED"; $ci.upkeep_failed_conclusions | tojson),
    v("TICK_SECONDS"; $m.tick_seconds), v("STALE_CLAIM_SECONDS"; $m.stale_claim_seconds), v("RELAUNCH_SAME_SECONDS"; $m.relaunch_same_seconds),
    v("IDLE_KILL_SECONDS"; $m.idle_kill_seconds), v("KILL_GRACE_SECONDS"; $m.kill_grace_seconds), v("UPKEEP_CAP_MINUTES"; $m.upkeep_cap_minutes),
    v("NEW_LOCK_GRACE_SECONDS"; $m.new_lock_grace_seconds), v("ORPHAN_GRACE_SECONDS"; $m.orphan_grace_seconds),
    v("BACKOFF_DEFAULT_SECONDS"; $m.backoff_default_seconds), v("BACKOFF_MAX_RESET_SECONDS"; $m.backoff_max_reset_seconds),
    v("LIMIT_RE"; $m.usage_limit_pattern), v("MAX_FINISH_ATTEMPTS"; $m.max_finish_attempts), v("MAX_UPKEEP_ATTEMPTS"; $m.max_upkeep_attempts),
    v("MAX_UPKEEP_PRS"; $m.max_upkeep_prs), v("WRITE_ERROR_LOG_SECONDS"; $m.write_error_log_seconds), v("PARK_MAX_ATTEMPTS"; $m.park_max_attempts), v("PARK_PAUSE_SECONDS"; $m.park_pause_seconds), v("STATE_MAX_RECORDS"; $m.state_file_max_records),
    v("GATE_LOG_MAX_LINES"; $m.gate_log_max_lines), v("GATE_LOG_KEEP_LINES"; $m.gate_log_keep_lines),
    v("RUN_LOG_RETENTION_DAYS"; $m.run_log_retention_days), v("RUN_LOG_KEEP_COUNT"; $m.run_log_keep_count),
    v("TRACKER_READ_TIMEOUT"; $m.tracker_read_timeout_seconds), v("TRACKER_WRITE_TIMEOUT"; $m.tracker_write_timeout_seconds),
    v("GIT_NET_LOW_SPEED_SECONDS"; $m.git_net_low_speed_seconds), v("PAGE_SIZE"; $m.tracker_page_size),
    v("NET_TIMEOUT"; $m.net_call_timeout_seconds), v("SLEEP_GAP_SECONDS"; $m.sleep_gap_seconds), v("KEEP_AWAKE"; $m.keep_awake_during_run),
    v("CAP_S"; $z.caps_minutes.S), v("CAP_M"; $z.caps_minutes.M), v("CAP_L"; $z.caps_minutes.L),
    v("DEFAULT_CAP_MINUTES"; $z.default_cap_minutes), v("MAX_CAP_MINUTES"; $z.max_run_cap_minutes),
    v("PROMPT_SWEEP"; "\($p.dir)/\($p.sweep)"), v("PROMPT_FINISH"; "\($p.dir)/\($p.finish)"), v("PROMPT_UPKEEP"; "\($p.dir)/\($p.upkeep)"),
    v("NOTIFY_ENABLED"; $n.enabled), v("NOTIFY_TITLE"; $n.title), v("NOTIFY_COMMAND"; $n.command // ""),
    v("CFG_CLAUDE_BIN"; $c.paths.claude_bin),
    v("ST_SPEC"; $s.spec), v("L_AQ"; $l.agent_question), v("L_AP"; $l.auto_pickup // "auto-pickup"), v("L_NAP"; $l.no_auto_pickup // "no-auto-pickup"), v("L_AM"; $l.auto_merge // "auto-merge"), v("L_NAM"; $l.no_auto_merge // "no-auto-merge"),
    v("AP_ON"; $c.automation.pickup.enabled // false), v("AP_SIZES"; ($c.automation.pickup.sizes // ["S","M"]) | tojson), v("AP_SECTIONS"; ($c.automation.pickup.require_sections // ["Spec","Acceptance criteria"]) | tojson),
    v("AP_QUIET"; $c.automation.pickup.quiet_minutes // 30), v("AP_MAX_DAY"; $c.automation.pickup.max_per_day // 3),
    v("AM_ON"; $c.automation.merge.enabled // false), v("AM_SIZES"; ($c.automation.merge.sizes // ["S","M"]) | tojson), v("AM_WAIT"; $c.automation.merge.wait_minutes // 30),
    v("AM_MAX_LINES"; $c.automation.merge.max_changed_lines // 400), v("AM_PROTECTED"; ($c.automation.merge.protected_paths // []) | tojson), v("AM_SKIP"; ($c.automation.merge.skip_patterns // []) | tojson), v("AM_METHOD"; $c.automation.merge.method // "squash"),
    v("PROMPTS_DIR"; $p.dir)' "$FACTORY_CONFIG_JSON")"
[ -n "$_env_net" ] && NET_TIMEOUT=$_env_net
[ -n "$_env_idle" ] && IDLE_KILL_SECONDS=$_env_idle
[ -n "$_env_grace" ] && KILL_GRACE_SECONDS=$_env_grace
[ -n "$_env_api" ] && API_URL=$_env_api
CLAUDE_BIN="${_env_claude:-$(factory_expand "$CFG_CLAUDE_BIN")}"
[ "$(ov NOTIFY)" = 0 ] && NOTIFY_ENABLED=false

FAKE_RESPONSE=$(ov FAKE_RESPONSE); FAKE_PRS=$(ov FAKE_PRS); FAKE_BASE_SHA=$(ov FAKE_BASE_SHA); RESCUE_SCRIPT_ENV=$(ov RESCUE_SCRIPT)
# J_* are the names as jq string literals, to splice into filters. One jq call quotes all nine (one per line; none of them contains a newline).
{ read -r J_RTI; read -r J_PROG; read -r J_REVIEW; read -r J_READY; read -r J_WATCHER; read -r J_QUEUED; read -r J_NH; read -r J_AGENT; read -r J_BOT; } < <(
  jq -nc '$ARGS.positional[]' --args "$ST_RTI" "$ST_PROG" "$ST_REVIEW" "$ST_READY" "$L_WATCHER" "$L_QUEUED" "$L_NEEDS_HUMAN" "$L_AGENT" "$BOT")
# gq <graphql text>: the JSON request body for it.
gq() { jq -nc --arg q "$1" '{query: $q}'; }

# Models per role. factory-models.yaml (origin/$DEFAULT_BRANCH) is the reviewed default; the optional local
# override (never in git) is merged over it on every tick. Ruby's stdlib YAML does the parsing and validation.
MODELS_OVERRIDE="${FACTORY_MODELS_OVERRIDE:-$(ov MODELS_OVERRIDE)}"; MODELS_OVERRIDE="${MODELS_OVERRIDE:-$STATE_DIR/models.local.yaml}"
MODELS_GOOD="$STATE_DIR/models-last-good.json"       # last config that validated
MODELS_KEY=""; MODELS_CFG=""                         # the files the config was last resolved from (see resolve_config)
MODELS_ERR_SEEN="$STATE_DIR/models-error-seen"     # the last error line logged, so each is logged once
IFS= read -r -d '' MODELS_RB <<'RUBY'
# Model resolution for the gate. Ruby's stdlib YAML; no gems.
#   config <default.yaml> [override.yaml]  -> effective config JSON on stdout, or one error line on stderr + exit 1
#   run <mode> [ID:SIZE ...]               -> (effective config JSON on stdin) per-run models JSON on stdout
ROLES = %w[orchestrator implementer reviewer ui_reviewer verifier planner upkeep finish]
SUBAGENTS = %w[implementer reviewer ui_reviewer verifier planner]   # roles the run passes to Agent calls
SIZES = %w[S M L]
KEYS = %w[model effort profile]
EFFORTS = %w[low medium high xhigh max]
FAMILIES = %w[opus sonnet haiku]
def bad(msg); STDERR.puts msg; exit 1; end
def read_yaml(path, label)
  d = YAML.safe_load(File.read(path))
  bad("#{label}: top level is not a mapping") unless d.is_a?(Hash)
  d
rescue StandardError, ScriptError => e
  bad("#{label}: #{e.message.lines.first.to_s.strip[0, 160]}")
end
def mapping(v, what, label)
  return {} if v.nil?
  bad("#{label}: #{what} is not a mapping") unless v.is_a?(Hash)
  v
end
def strkeys(h); h.map { |a, b| [a.to_s, b] }.to_h; end
def merge_cfg(sources)
  out = { "profiles" => {}, "roles" => {}, "by_size" => {} }
  sources.each do |label, s|
    mapping(s["profiles"], "profiles", label).each { |k, v| out["profiles"][k.to_s] = v }
    mapping(s["roles"], "roles", label).each do |k, v|
      bad("#{label}: role #{k} is not a mapping") unless v.is_a?(Hash)
      out["roles"][k.to_s] = (out["roles"][k.to_s] || {}).merge(strkeys(v))
    end
    mapping(s["by_size"], "by_size", label).each do |sz, roles|
      bad("#{label}: by_size key #{sz.inspect} is not S, M or L") unless SIZES.include?(sz.to_s)
      mapping(roles, "by_size #{sz}", label).each do |r, v|
        bad("#{label}: by_size #{sz} role #{r} is not a mapping") unless v.is_a?(Hash)
        cur = (out["by_size"][sz.to_s] ||= {})
        cur[r.to_s] = (cur[r.to_s] || {}).merge(strkeys(v))
      end
    end
  end
  out
end
def check_entry(e, where, cfg, full)
  extra = e.keys - KEYS
  bad("#{where}: unknown key #{extra.first}") unless extra.empty?
  if full || e.key?("model")
    bad("#{where}: model is empty") unless e["model"].is_a?(String) && !e["model"].strip.empty?
  end
  if !e["effort"].nil? && !EFFORTS.include?(e["effort"].to_s)
    bad("#{where}: effort #{e["effort"].inspect} is not one of #{EFFORTS.join("/")}")
  end
  if full || e.key?("profile")
    bad("#{where}: unknown profile #{e["profile"].inspect}") unless e["profile"].is_a?(String) && cfg["profiles"].key?(e["profile"])
  end
end
def validate(cfg)
  cfg["profiles"].each { |k, v| bad("profile #{k} is not a mapping") unless v.is_a?(Hash) }
  unknown = cfg["roles"].keys - ROLES
  bad("unknown role #{unknown.first}") unless unknown.empty?
  missing = ROLES - cfg["roles"].keys
  bad("role #{missing.first} is missing") unless missing.empty?
  cfg["roles"].each { |r, e| check_entry(e, "role #{r}", cfg, true) }
  cfg["by_size"].each do |sz, roles|
    roles.each do |r, e|
      bad("by_size #{sz}: unknown role #{r}") unless ROLES.include?(r)
      check_entry(e, "by_size #{sz} role #{r}", cfg, false)
    end
  end
end
def family(model)
  FAMILIES.find { |f| model =~ /(\A|[-_.\/])#{f}([-_.\/]|\z)/ }
end
def resolve_roles(cfg, size)
  ROLES.map do |r|
    e = cfg["roles"][r].merge((cfg["by_size"][size.to_s] || {})[r] || {})
    [r, e.reject { |_, v| v.nil? }]
  end.to_h
end

mode = ARGV.shift
if mode == "config"
  srcs = [["factory-models.yaml", read_yaml(ARGV[0], "factory-models.yaml")]]
  srcs << ["models.local.yaml", read_yaml(ARGV[1], "models.local.yaml")] if ARGV[1] && File.exist?(ARGV[1])
  cfg = merge_cfg(srcs)
  validate(cfg)
  puts JSON.generate(cfg)
elsif mode == "run"
  cfg = JSON.parse(STDIN.read)
  run_mode = ARGV.shift
  per = {}
  ARGV.each { |a| id, sz = a.split(":", 2); per[id] = { "size" => sz.to_s, "roles" => resolve_roles(cfg, sz) } }
  default = resolve_roles(cfg, "")
  env = {}
  claim = lambda do |role, e, where|
    f = family(e["model"].to_s)
    if f.nil?
      bad("#{where}: #{role} model #{e["model"]} is not an opus, sonnet or haiku model; subagents can only use those (a gateway arrives in Models 3/3)") if SUBAGENTS.include?(role)
      next
    end
    e["alias"] = f
    next unless SUBAGENTS.include?(role)
    key = "ANTHROPIC_DEFAULT_#{f.upcase}_MODEL"
    if env[key] && env[key] != e["model"]
      bad("#{where}: #{role} wants #{e["model"]} but another role in this run already maps #{f} to #{env[key]}; subagents can only name opus, sonnet or haiku, so one run can use one model per family")
    end
    env[key] = e["model"]
  end
  default.each { |r, e| claim.call(r, e, "default") } if per.empty?
  per.each { |id, v| v["roles"].each { |r, e| claim.call(r, e, id) } }
  puts JSON.generate("mode" => run_mode, "orchestrator" => default["orchestrator"], "default" => default, "issues" => per, "env" => env)
else
  bad("usage")
end
RUBY
models_rb() { ruby -ryaml -rjson -e "$MODELS_RB" -- "$@"; }
MODELS_CFG=""      # file holding the effective config for this tick
resolve_config() { # sets MODELS_CFG; returns 1 (and logs) only when no usable config exists at all
  local def err out good_note
  def=$(mktemp "${TMPDIR:-/tmp}/models-default.XXXXXX")
  # The project's own factory-models.yaml (its model choices) wins; without one the engine's default is used.
  if { ! git -C "$REPO" show "origin/$DEFAULT_BRANCH:factory-models.yaml" > "$def" 2>/dev/null || [ ! -s "$def" ]; } \
     && { [ "$ENGINE_REPO" = "$REPO" ] || ! engine_show factory-models.yaml > "$def" 2>/dev/null || [ ! -s "$def" ]; }; then
    rm -f "$def"; log "models: couldn't read factory-models.yaml from origin/$DEFAULT_BRANCH or the engine (origin/$ENGINE_BRANCH of $ENGINE_REPO); no run started"; return 1
  fi
  # The same files as the last successful call this tick (the launch path resolves twice, around the fetch):
  # reuse its result and skip the Ruby start.
  local key ov_txt=""
  [ -f "$MODELS_OVERRIDE" ] && ov_txt=$(<"$MODELS_OVERRIDE")
  key=$(<"$def")$'\n--\n'$ov_txt
  if [ -n "$MODELS_KEY" ] && [ "$key" = "$MODELS_KEY" ] && [ -s "$MODELS_CFG" ]; then rm -f "$def"; return 0; fi
  MODELS_KEY=""
  # The same files and the same resolver as the last tick that validated them: models-last-good.json is its result.
  local khash; khash=$(printf '%s\n%s' "$MODELS_RB" "$key" | git hash-object --stdin)
  if [ -s "$MODELS_GOOD" ] && [ "$(cat "$MODELS_GOOD.key" 2>/dev/null)" = "$khash" ]; then
    MODELS_KEY=$key; MODELS_CFG=$MODELS_GOOD; rm -f "$def"
    [ $DRY_RUN = 0 ] && rm -f "$MODELS_ERR_SEEN"
    return 0
  fi
  if out=$(models_rb config "$def" "$MODELS_OVERRIDE" 2>&1); then
    MODELS_KEY=$key
    rm -f "$def"
    if [ $DRY_RUN = 0 ]; then
      printf '%s\n' "$out" > "$MODELS_GOOD.tmp" && mv "$MODELS_GOOD.tmp" "$MODELS_GOOD"
      printf '%s\n' "$khash" > "$MODELS_GOOD.key"
      rm -f "$MODELS_ERR_SEEN"
    fi
    MODELS_CFG=$(mktemp "${TMPDIR:-/tmp}/models-cfg.XXXXXX"); printf '%s\n' "$out" > "$MODELS_CFG"; return 0
  fi
  err=${out%%$'\n'*}
  if [ -s "$MODELS_GOOD" ]; then
    MODELS_CFG=$MODELS_GOOD; good_note="keeping the last good config"
  elif out=$(models_rb config "$def" 2>&1); then
    MODELS_CFG=$(mktemp "${TMPDIR:-/tmp}/models-cfg.XXXXXX"); printf '%s\n' "$out" > "$MODELS_CFG"; good_note="using factory-models.yaml alone"
  else
    rm -f "$def"; log "models: $err; no usable config, no run started"; return 1
  fi
  rm -f "$def"
  if [ $DRY_RUN = 1 ] || [ "$(cat "$MODELS_ERR_SEEN" 2>/dev/null)" != "$err" ]; then
    log "models: $err; $good_note"
    [ $DRY_RUN = 0 ] && printf '%s\n' "$err" > "$MODELS_ERR_SEEN"
  fi
  return 0
}
issue_size_args() { # ID:S|M|L (or ID:) for each issue in $ISSUES, from the Linear response
  printf '%s' "$RESPONSE" | jq -r --arg ids "${ISSUES:-}" '
    .data.issues.nodes[] | select(.identifier as $i | ($ids | split(" ") | index($i)))
    | "\(.identifier):" + ([.labels.nodes[].name | ascii_upcase | select(test("^(SIZE[: /]+)?[SML]$")) | .[-1:]] | unique
       | if index("L") then "L" elif index("M") then "M" elif index("S") then "S" else "" end)' 2>/dev/null
}
RUN_MODELS=""; RUN_MODEL=""; RUN_EFFORT=""; RUN_KEY=""
resolve_run_models() { # sets RUN_MODELS (JSON), RUN_MODEL, RUN_EFFORT; returns 1 and logs if the run can't be fully resolved
  local args out err
  resolve_config || return 1
  args=$(issue_size_args | tr '\n' ' ')
  # Same config, mode and issues as the last successful call this tick: nothing to resolve again.
  [ -n "$RUN_KEY" ] && [ "$RUN_KEY" = "$MODELS_KEY|$MODE|$args" ] && [ -n "$RUN_MODELS" ] && return 0
  # shellcheck disable=SC2086
  if ! out=$(models_rb run "$MODE" $args < "$MODELS_CFG" 2>&1); then
    err="run: ${out%%$'\n'*}"
    if [ $DRY_RUN = 1 ] || [ "$(cat "$MODELS_ERR_SEEN" 2>/dev/null)" != "$err" ]; then
      log "models: $err; no run started"
      [ $DRY_RUN = 0 ] && printf '%s\n' "$err" > "$MODELS_ERR_SEEN"
    fi
    return 1
  fi
  RUN_MODELS=$out
  { read -r RUN_MODEL; read -r RUN_EFFORT; } < <(jq -r '.orchestrator.model, (.orchestrator.effort // "")' <<< "$out")
  RUN_KEY="$MODELS_KEY|$MODE|$args"
  return 0
}

# Keep the gate log small.
if [ -f "$GATE_LOG" ] && [ "$(wc -l < "$GATE_LOG")" -gt "$GATE_LOG_MAX_LINES" ]; then
  tail -n "$GATE_LOG_KEEP_LINES" "$GATE_LOG" > "$GATE_LOG.tmp" && mv "$GATE_LOG.tmp" "$GATE_LOG"
fi

# Run logs: delete after the retention days, and keep only the newest N.
if [ $DRY_RUN = 0 ]; then
  find "$LOG_DIR" -maxdepth 1 \( -name 'run-*.log' -o -name 'run-*.models.json' -o -name 'run-*.launch.json' \) -mtime +"$RUN_LOG_RETENTION_DAYS" -delete 2>/dev/null
  ls -t "$LOG_DIR"/run-*.log 2>/dev/null | tail -n +"$((RUN_LOG_KEEP_COUNT + 1))" | while IFS= read -r f; do rm -f -- "$f" "${f%.log}.launch.json"; rm -rf -- "${f%.log}.procedures"; done
  find "$LOG_DIR" -maxdepth 1 -type d -name 'run-*.procedures' -mtime +"$RUN_LOG_RETENTION_DAYS" -exec rm -rf {} + 2>/dev/null
fi

proc_start() { ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//'; }

notify() {  # notify <message>; notify.enabled: false (or <PREFIX>_NOTIFY=0) turns it off
  [ "$NOTIFY_ENABLED" = false ] && return 0
  [ $DRY_RUN = 1 ] && return 0
  if [ -n "$NOTIFY_COMMAND" ]; then bash -c "$NOTIFY_COMMAND"' "$@"' notify "$NOTIFY_TITLE" "$1" >/dev/null 2>&1 || true; return 0; fi
  "${OSASCRIPT_BIN:-osascript}" -e "display notification \"$(printf '%s' "$1" | tr -d '"\\')\" with title \"$(printf '%s' "$NOTIFY_TITLE" | tr -d '"\\')\"" >/dev/null 2>&1 || true
}

# ---- Prompt templates ----
# The prompts, procedures and agent files are templates in prompts.dir on origin/<default branch>, rendered strictly
# from the config by render-prompt.sh (docs/factory/prompt-templates.md). Every tick checks that they all render
# (dummy run values; cached by a hash of the config and the templates), so a bad template is found when it changes,
# not when a run starts. A run gets its own render in <run log>.procedures/ and never reads a template.
RENDER_SH="${RENDER_PROMPT_BIN:-$HERE/render-prompt.sh}"
ENGINE_ARGS=(--engine-dir "$ENGINE_REPO" --engine-ref "origin/$ENGINE_BRANCH")   # where the runs fetch scripts/*.sh from
RENDER_STATE="$STATE_DIR/render"
RENDER_ERR_SEEN="$STATE_DIR/render-error-seen"
TPL_DIR=$(jq -r '.prompts.dir' "$FACTORY_CONFIG_JSON")
TEMPLATES_OK=1
tpl_extract() {  # tpl_extract <dir>: the template directory as on origin/<default branch>, at <dir>/<prompts.dir>
  # With a separate engine clone its templates come first; a file of the same name in the project's own prompts.dir wins.
  if [ $ENGINE_RELEASE = 1 ]; then
    [ ! -d "$ENGINE_REPO/$TPL_DIR" ] || { mkdir -p "$1/$TPL_DIR" && cp -R "$ENGINE_REPO/$TPL_DIR/." "$1/$TPL_DIR/"; } 2>/dev/null
  elif [ "$ENGINE_REPO" != "$REPO" ]; then
    git -C "$ENGINE_REPO" archive "origin/$ENGINE_BRANCH" -- "$TPL_DIR" 2>/dev/null | tar -x -C "$1" 2>/dev/null
  fi
  git -C "$REPO" archive "origin/$DEFAULT_BRANCH" -- "$TPL_DIR" 2>/dev/null | tar -x -C "$1" 2>/dev/null
  [ -d "$1/$TPL_DIR" ] && [ -n "$(find "$1/$TPL_DIR" -type f -name '*.md' | head -n 1)" ]
}
# outdated_scripts: the installed scripts next to this gate that differ from the engine's origin/<branch>, one per line.
# Compares with the last fetched ref (the tick fetched it); a file the engine does not have is skipped.
outdated_scripts() {
  local f
  for f in watcher-gate.sh factory-gate.sh run-summary.sh factory-config.sh render-prompt.sh render-prompt.jq sync-board.sh; do
    [ -f "$HERE/$f" ] || continue
    if [ $ENGINE_RELEASE = 1 ]; then
      [ -f "$ENGINE_REPO/scripts/$f" ] || continue
      cmp -s "$ENGINE_REPO/scripts/$f" "$HERE/$f" || printf '%s\n' "$f"
      continue
    fi
    git -C "$ENGINE_REPO" cat-file -e "origin/$ENGINE_BRANCH:scripts/$f" 2>/dev/null || continue
    git -C "$ENGINE_REPO" show "origin/$ENGINE_BRANCH:scripts/$f" 2>/dev/null | cmp -s - "$HERE/$f" || printf '%s\n' "$f"
  done
}
# outdated_hint <problem text>: when installed scripts are outdated, logs one line with the update command, once per
# distinct problem (the same files and the same error). A template error is often just old scripts meeting new templates.
outdated_hint() {
  local files seen key proj="" cmd sync=""
  files=$(outdated_scripts); [ -n "$files" ] || return 0
  key=$(printf '%s\n--\n%s\n' "$files" "$1" | shasum -a 256 | cut -c1-16)
  seen="$STATE_DIR/scripts-outdated-seen"
  [ $DRY_RUN = 1 ] || [ "$(cat "$seen" 2>/dev/null)" != "$key" ] || return 0
  [ "$ENGINE_REPO" = "$REPO" ] || proj=" --project '$REPO'"
  cmd="git -C '$ENGINE_REPO' pull --ff-only && '$ENGINE_REPO/scripts/install-watcher-gate.sh'$proj"
  [ $ENGINE_RELEASE = 0 ] || cmd="'$ENGINE_REPO/factory/bin/factory' upgrade"
  grep -qx 'sync-board.sh' <<< "$files" && sync="$sync; '$ENGINE_REPO/scripts/install-board-sync.sh'$proj --factory-dir '$HERE'"
  log "installed scripts differ from origin/$ENGINE_BRANCH ($(tr '\n' ' ' <<< "$files" | sed 's/ $//')); templates may need newer scripts. Update: $cmd$sync"
  [ $DRY_RUN = 1 ] || printf '%s\n' "$key" > "$seen"
}
render_error() {  # render_error <lines of "<file>:<line>: <problem>">: each distinct problem is logged once; one notification
  local m fresh=0
  while IFS= read -r m; do
    [ -n "$m" ] || continue
    if [ $DRY_RUN = 1 ] || ! grep -qxF -- "$m" "$RENDER_ERR_SEEN" 2>/dev/null; then log "template error: $m"; fresh=1; fi
  done <<< "$1"
  outdated_hint "$1"
  [ $fresh = 1 ] && notify "Prompt templates failed to render; see gate.log"
  [ $DRY_RUN = 1 ] || printf '%s\n' "$1" > "$RENDER_ERR_SEEN"
  return 0
}
render_validate() {
  local tmp hash out tree_key="" t_proj t_eng=none
  # Quick check first: the same config and the same template trees (git's own tree ids) as the last good render
  # means nothing to extract, hash or render. Anything unusual falls through to the full check below.
  if [ $ENGINE_RELEASE = 0 ] && [ $DRY_RUN = 0 ] && t_proj=$(git -C "$REPO" rev-parse "origin/$DEFAULT_BRANCH:$TPL_DIR" 2>/dev/null); then
    [ "$ENGINE_REPO" = "$REPO" ] || t_eng=$(git -C "$ENGINE_REPO" rev-parse "origin/$ENGINE_BRANCH:$TPL_DIR" 2>/dev/null || echo none)
    tree_key=t$({ cat "$FACTORY_CONFIG_JSON"; echo "$ENGINE_REPO $ENGINE_BRANCH $t_proj $t_eng"; } | git hash-object --stdin)   # git's own hash: much cheaper to start than shasum
    if [ -f "$RENDER_STATE/ok-$tree_key" ]; then
      [ -s "$RENDER_ERR_SEEN" ] && log "templates render again"
      rm -f "$RENDER_ERR_SEEN" "$STATE_DIR/scripts-outdated-seen"; return 0
    fi
  fi
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/gate-templates.XXXXXX") || return 0
  if ! tpl_extract "$tmp"; then
    render_error "no templates in $TPL_DIR on origin/$DEFAULT_BRANCH"; TEMPLATES_OK=0; rm -rf "$tmp"; return 0
  fi
  hash=$({ cat "$FACTORY_CONFIG_JSON"; echo "$ENGINE_REPO $ENGINE_BRANCH"; find "$tmp/$TPL_DIR" -type f | LC_ALL=C sort | xargs cat; } | shasum -a 256 | cut -c1-16)
  if [ $DRY_RUN = 0 ] && [ -f "$RENDER_STATE/ok-$hash" ]; then
    # already known good: an error recorded earlier is gone, so clear it (the doctor reads this file)
    [ -s "$RENDER_ERR_SEEN" ] && log "templates render again"
    rm -f "$RENDER_ERR_SEEN" "$STATE_DIR/scripts-outdated-seen"; rm -rf "$tmp"; return 0
  fi
  if out=$("$RENDER_SH" --config "$FACTORY_CONFIG_JSON" --dir "$tmp/$TPL_DIR" --out "$tmp/out" --dummy "${ENGINE_ARGS[@]}" 2>&1); then
    if [ $DRY_RUN = 0 ]; then
      mkdir -p "$RENDER_STATE"; find "$RENDER_STATE" -maxdepth 1 -name 'ok-*' -delete 2>/dev/null; : > "$RENDER_STATE/ok-$hash"
      [ -z "$tree_key" ] || : > "$RENDER_STATE/ok-$tree_key"
      [ -s "$RENDER_ERR_SEEN" ] && log "templates render again"
      rm -f "$RENDER_ERR_SEEN" "$STATE_DIR/scripts-outdated-seen"
    fi
  else
    TEMPLATES_OK=0; render_error "$out"
  fi
  rm -rf "$tmp"
}
# render_run_files: renders every template for this run into $PROC_DIR (needs MODE, ISSUES or FINISH_ID, RUN_ID_GATE).
# On a failed render it falls back to the previous render for the same config; with none, no run starts.
render_run_files() {
  local tmp out prev old f CFG_HASH
  CFG_HASH=$({ cat "$FACTORY_CONFIG_JSON"; echo "$ENGINE_REPO $ENGINE_BRANCH"; } | shasum -a 256 | cut -c1-16)   # only a launch needs it
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/gate-templates.XXXXXX") || return 1
  if ! tpl_extract "$tmp"; then
    render_error "no templates in $TPL_DIR on origin/$DEFAULT_BRANCH"; rm -rf "$tmp"; log "no run started: no templates"; return 1
  fi
  if out=$("$RENDER_SH" --config "$FACTORY_CONFIG_JSON" --dir "$tmp/$TPL_DIR" --out "$PROC_DIR" --run-id "$RUN_ID_GATE" \
        --run-kind "$MODE" --run-issues "${ISSUES:-${FINISH_ID:-}}" --procedures-dir "$PROC_DIR" "${ENGINE_ARGS[@]}" 2>&1); then
    rm -rf "$RENDER_STATE/prev-$CFG_HASH"; mkdir -p "$RENDER_STATE"
    cp -R "$PROC_DIR" "$RENDER_STATE/prev-$CFG_HASH" && printf '%s\n' "$PROC_DIR" > "$RENDER_STATE/prev-$CFG_HASH.dir"
    rm -f "$RENDER_ERR_SEEN" "$STATE_DIR/scripts-outdated-seen"; rm -rf "$tmp"; return 0
  fi
  rm -rf "$tmp" "$PROC_DIR"
  render_error "$out"
  prev="$RENDER_STATE/prev-$CFG_HASH"
  if [ -d "$prev" ] && [ -s "$prev.dir" ]; then
    old=$(cat "$prev.dir"); cp -R "$prev" "$PROC_DIR" || return 1
    while IFS= read -r f; do sed "s|$old|$PROC_DIR|g" "$f" > "$f.tmp" && mv "$f.tmp" "$f"; done < <(find "$PROC_DIR" -type f -name '*.md')
    log "template error: using the previous render for this config"
    return 0
  fi
  log "template error: no previous render for this config; no run started"
  return 1
}
render_validate

group_cpu() {  # group_cpu <pgid>: CPU time (hundredths of a second) used by the live processes of the group
  ps -axo pgid=,cputime= 2>/dev/null | awk -v g="$1" '$1 == g {
    t = $2; d = 0
    if (t ~ /-/) { split(t, a, "-"); d = a[1]; t = a[2] }
    n = split(t, p, ":"); s = 0
    for (i = 1; i <= n; i++) s = s * 60 + p[i]
    tot += s + d * 86400 } END { printf "%d\n", tot * 100 + 0.5 }'
}
file_mtime() { local m; m=$(stat -c %Y "$1" 2>/dev/null) && [[ "$m" =~ ^[0-9]+$ ]] && { echo "$m"; return; }; m=$(stat -f %m "$1" 2>/dev/null) && [[ "$m" =~ ^[0-9]+$ ]] && { echo "$m"; return; }; echo 0; }

iso() { fmt_epoch_utc "$1"; }
fmt_epoch_utc() { date -u -r "$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ'; }

# watcher-status.json: written atomically on every tick, no Claude.
# write_status <idle|busy|backoff> [run started epoch] [cap minutes]
RUN_HELD=0
write_status() {
  [ $DRY_RUN = 1 ] && return 0
  local state=$1 started=${2:-0} cap=${3:-0} run=null meta log_path boff=null
  if [ "$state" = busy ]; then
    meta=$(cat "$LOCK_DIR/meta" 2>/dev/null)
    jq -e . >/dev/null 2>&1 <<< "$meta" || meta='{}'
    log_path=$(cat "$LOCK_DIR/log" 2>/dev/null)
    run=$(jq -nc --argjson m "$meta" --arg s "$(iso "$started")" --argjson cap "$cap" --arg log "$log_path" \
      '{id:null, kind:null, issues:[]} + $m + {started_at:$s, cap_min:$cap, log:$log}')
  fi
  [ "$state" = backoff ] && boff="\"$(iso "$BACKOFF_UNTIL")\""
  jq -nc --arg checked "$(iso "$NOW")" --arg state "$state" --argjson run "$run" --argjson boff "$boff" --arg next "$(iso $((NOW + TICK_SECONDS)))" \
    '{checked_at:$checked, state:$state, run:$run, backoff_until:$boff, next_check_at:$next}' \
    > "$GLOBAL_DIR/watcher-status.json.tmp" && mv "$GLOBAL_DIR/watcher-status.json.tmp" "$GLOBAL_DIR/watcher-status.json"
}

# Sleep gap (BUL-16): launchd does not tick while the Mac sleeps, so a long gap between ticks means a sleep (or the gate
# not running), not a failure. Log it, and keep it from counting against a live run: the run gets the gap back on its
# size cap (`slept` in the lock dir) and a fresh idle window from the wake (`last-wake`). Ticks of several projects share
# one file in GLOBAL_DIR, so the gap is logged once per wake.
LAST_TICK_FILE="$GLOBAL_DIR/last-tick"; LAST_WAKE_FILE="$GLOBAL_DIR/last-wake"
last_tick=$(cat "$LAST_TICK_FILE" 2>/dev/null); [[ "$last_tick" =~ ^[0-9]+$ ]] || last_tick=$NOW
SLEPT=0
if [ $((NOW - last_tick)) -gt "$SLEEP_GAP_SECONDS" ]; then
  SLEPT=$((NOW - last_tick))
  log "sleep gap: no gate tick for $((SLEPT / 60)) min (since $(date -r "$last_tick" '+%H:%M' 2>/dev/null || date -d "@$last_tick" '+%H:%M')); the Mac was asleep or the gate was not running, so a stall around this time is not a run failure"
  if [ $DRY_RUN = 0 ]; then
    printf '%s\n' "$NOW" > "$LAST_WAKE_FILE"
    if [ -d "$LOCK_DIR" ]; then
      prev_slept=$(cat "$LOCK_DIR/slept" 2>/dev/null); [[ "$prev_slept" =~ ^[0-9]+$ ]] || prev_slept=0
      printf '%s\n' $((prev_slept + SLEPT)) > "$LOCK_DIR/slept"
      log "sleep gap: a run was live; its size cap gives back $((SLEPT / 60)) min and its idle clock restarts at the wake"
    fi
  fi
fi
[ $DRY_RUN = 0 ] && printf '%s\n' "$NOW" > "$LAST_TICK_FILE"
LAST_WAKE=$(cat "$LAST_WAKE_FILE" 2>/dev/null); [[ "$LAST_WAKE" =~ ^[0-9]+$ ]] || LAST_WAKE=0

# 1. Lock: one watcher run at a time. The lock file holds "pid<TAB>start-epoch<TAB>ps lstart".
if [ -d "$LOCK_DIR" ]; then
  if [ -f "$LOCK_DIR/info" ]; then
    IFS=$'\t' read -r pid started lstart < "$LOCK_DIR/info" || true
    if [ -n "${pid:-}" ] && [ "$(proc_start "$pid")" = "${lstart:-}" ]; then
      # Stuck-run checks: over the size cap, or silent log AND no CPU since the last check.
      { IFS=$'\t' read -r cap_min cap_size < "$LOCK_DIR/cap"; } 2>/dev/null || true
      [[ "${cap_min:-}" =~ ^[0-9]+$ ]] || { cap_min=$DEFAULT_CAP_MINUTES; cap_size=unknown; }
      slept_total=$(cat "$LOCK_DIR/slept" 2>/dev/null); [[ "$slept_total" =~ ^[0-9]+$ ]] || slept_total=0
      elapsed=$((NOW - ${started:-$NOW} - slept_total))
      [ "$elapsed" -ge 0 ] || elapsed=0
      kill_reason=""
      run_log=$(cat "$LOCK_DIR/log" 2>/dev/null)
      if [ "$elapsed" -gt $((cap_min * 60)) ]; then
        kill_reason="over the ${cap_min} min limit for size ${cap_size:-unknown}"
      else
        cpu_now=$(group_cpu "$pid"); cpu_prev=$(cat "$LOCK_DIR/cpu" 2>/dev/null)
        [ $DRY_RUN = 0 ] && printf '%s\n' "$cpu_now" > "$LOCK_DIR/cpu"
        if [ -n "$run_log" ] && [ -f "$run_log" ]; then
          log_mtime=$(file_mtime "$run_log"); [ "$log_mtime" -ge "$LAST_WAKE" ] || log_mtime=$LAST_WAKE   # a sleep is not silence
          idle=$((NOW - log_mtime))
          if [ "$idle" -gt "$IDLE_KILL_SECONDS" ] && [ -n "$cpu_prev" ] && [ "$cpu_now" = "$cpu_prev" ]; then
            kill_reason="no output for $((idle / 60)) min"
          fi
        fi
      fi
      if [ -n "$kill_reason" ]; then
        if [ $DRY_RUN = 0 ]; then
          kill -TERM -- "-$pid" 2>/dev/null; sleep "$KILL_GRACE_SECONDS"; kill -KILL -- "-$pid" 2>/dev/null
          [ -n "$run_log" ] && [ -f "$run_log" ] && printf 'killed: %s\n' "$kill_reason" >> "$run_log"
          # the wrapper died with the group, so the summary is written here (exit 143 = SIGTERM).
          # the run belongs to the project that started it, which may not be the one whose gate is killing it
          run_state=$(jq -r '.state // empty' "$LOCK_DIR/meta" 2>/dev/null); run_state="${run_state:-$STATE_DIR}"
          "$RUN_SUMMARY_BIN" "${run_log:-}" "$LOCK_DIR/meta" "${run_log%.log}.models.json" "$run_state" "${started:-0}" 143 >/dev/null 2>&1 || true
          rm -rf "$LOCK_DIR"
          log "killed watcher run $pid after $((elapsed / 60)) min: $kill_reason"
          notify "Watcher run killed: $kill_reason"
          write_status idle
        else
          say "watcher run $pid looks stuck ($kill_reason); a real run would kill it"
        fi
        exit 0
      else
        say "watcher run $pid is active; nothing to do"
        [ $DRY_RUN = 1 ] && exit 0
        # keep going (status file, queued labels) without touching the run.
        RUN_HELD=1; HELD_STARTED=${started:-$NOW}; HELD_CAP=$cap_min
        write_status busy "$HELD_STARTED" "$HELD_CAP"
      fi
    fi
  else
    # Lock just created by another gate that hasn't written its info yet.
    lock_age=$(( NOW - $(file_mtime "$LOCK_DIR") ))
    if [ "$lock_age" -lt $NEW_LOCK_GRACE_SECONDS ]; then say "lock is being set up; nothing to do"; exit 0; fi
  fi
  [ $DRY_RUN = 0 ] && [ $RUN_HELD = 0 ] && rm -rf "$LOCK_DIR"  # stale lock from a run that died (or a reused PID)
fi

# Usage-limit back-off. A failed run that hit a usage limit makes the gate start no run until the reset time (the
# default back-off if the log gives none). The orphan check below still runs. A limit shows in the run log's own
# fields, not its wording (BUL-34): the final result has api_error_status 429, or the last main-agent message that
# carries an error has rate_limit or billing_error. Only when neither says so, the final result text is matched
# against usage_limit_pattern. A clean exit is never a limit stop, whatever a rate_limit_event in its log says.
run_failed() {  # run_failed <run log>: the run did not end with a clean "exit 0" (an error exit, a kill, or no exit line at all)
  [ -f "$1" ] && [ "$(tail -n 1 "$1")" != "exit 0" ]
}
limit_scan() {  # limit_scan <run log>: JSON {structured, text, resets_at} from the log's JSON lines (other lines are skipped)
  jq -Rsc '
    [split("\n")[] | fromjson? | select(type == "object")] as $o
    | ([$o[] | select(.type == "result")] | last) as $res
    | ([$o[] | select(.type == "assistant" and .parent_tool_use_id == null and (.error // null) != null)] | last) as $err
    | ([$o[] | select(.type == "rate_limit_event" and .rate_limit_info.status == "rejected")] | last) as $rej
    | ($rej.rate_limit_info.resetsAt // null) as $r
    | { structured: ((($res.api_error_status // null) == 429) or (($err.error // "") | IN("rate_limit", "billing_error"))),
        text: (($res.result // "") | if type == "string" then . else "" end),
        resets_at: (if ($r | type) == "number" then ($r | if . > 100000000000 then . / 1000 else . end | floor) else null end) }' "$1" 2>/dev/null
}
limit_hit() {  # limit_hit <run log>: failed run that hit a usage limit (the one check every caller uses)
  local scan
  run_failed "$1" || return 1
  scan=$(limit_scan "$1") || return 1
  [ -n "$scan" ] || return 1
  [ "$(jq -r '.structured' <<< "$scan")" = true ] && return 0
  jq -r '.text' <<< "$scan" | grep -Eiq "$LIMIT_RE"
}
auth_hit() {  # auth_hit <run log>: failed run that could not authenticate (the Claude login expired or is signed out)
  run_failed "$1" || return 1
  jq -Rse '
    [split("\n")[] | fromjson? | select(type == "object")] as $o
    | ([$o[] | select(.type == "assistant" and .parent_tool_use_id == null and (.error // null) != null)] | last) as $err
    | ([$o[] | select(.type == "result")] | last) as $res
    | (($err.error // "") == "authentication_failed")
      or ((($res.is_error // false) == true) and (($res.api_error_status // null) == 401))' "$1" >/dev/null 2>&1
}
claude_login_state() {  # claude_login_state: 0 signed in, 1 signed out, 2 unknown (a token is in use, or the answer is not JSON)
  local out
  [ -z "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] || return 2
  out=$("$CLAUDE_BIN" auth status 2>/dev/null </dev/null)
  case "$(jq -r '.loggedIn | tostring' <<< "$out" 2>/dev/null)" in true) return 0 ;; false) return 1 ;; *) return 2 ;; esac
}
fmt_epoch() {  # fmt_epoch <epoch> <format>: BSD (macOS) or GNU date
  date -r "$1" "$2" 2>/dev/null || date -d "@$1" "$2"
}
reset_epoch() {  # reset_epoch <run log>: resetsAt of the last rejected event; missing, past or too far away: the default
  local t
  t=$(limit_scan "$1" | jq -r '.resets_at // empty' 2>/dev/null)
  if [[ "$t" =~ ^[0-9]+$ ]] && [ "$t" -gt "$NOW" ] && [ "$t" -le $((NOW + BACKOFF_MAX_RESET_SECONDS)) ]; then echo "$t"; return 0; fi
  echo $((NOW + BACKOFF_DEFAULT_SECONDS))
}
refund_attempts() {  # refund_attempts <run log>: a finish or upkeep run that stopped on a limit does not count as an attempt
  local f=${1%.log}.launch.json mode st fid fhead num head base
  [ -f "$f" ] || return 0
  mode=$(jq -r '.mode // empty' "$f"); st=$(jq -r '.state // empty' "$f")
  [ -d "$st" ] || return 0
  if [ "$mode" = finish ]; then
    read -r fid fhead _ <<< "$(jq -r '.finish // empty' "$f")"
    if [ -n "$fid" ] && [ -f "$st/finish-state" ]; then
      awk -v i="$fid" -v h="$fhead" '$1 == i && $2 == h && $3 > 0 { $3-- } { print }' "$st/finish-state" > "$st/finish-state.tmp" \
        && mv "$st/finish-state.tmp" "$st/finish-state" && log "limit stop: finish attempt for $fid not counted"
    fi
  elif [ "$mode" = upkeep ]; then
    while read -r num head base _; do
      [ -n "$num" ] && [ -f "$st/upkeep-state" ] || continue
      awk -v n="$num" -v h="$head" '$1 == n && $2 == h && $4 > 0 { $4-- } { print }' "$st/upkeep-state" > "$st/upkeep-state.tmp" \
        && mv "$st/upkeep-state.tmp" "$st/upkeep-state" && log "limit stop: upkeep attempt for PR #$num not counted"
    done <<< "$(jq -r '.upkeep // empty' "$f")"
  fi
  return 0
}

# Pause after repeated failed runs (BUL-34): catches failures the limit check does not recognise. Two failed runs in a
# row (an error exit, a kill, or a run that died) pause every project for backoff_default_seconds; the owner is told
# once, when the streak reaches 2. A clean exit ends the streak; a limit stop neither adds to it nor ends it.
FAIL_STREAK_FILE="$GLOBAL_DIR/fail-streak"
FAIL_PAUSE_FILE="$GLOBAL_DIR/fail-pause-until"
FAIL_STREAK_PAUSE_AT=2
AUTH_PAUSE_FILE="$GLOBAL_DIR/auth-pause"   # BUL-58: the login failed; holds the time to try again when a token is in use
AUTH_NOTIFIED_FILE="$GLOBAL_DIR/auth-notified"   # BUL-58: the owner was told; cleared only when the login is seen working
claude_login_hint() { echo "run 'claude auth login' to sign in again"; }

BACKOFF_UNTIL=$(cat "$BACKOFF_FILE" 2>/dev/null || echo 0)
[[ "$BACKOFF_UNTIL" =~ ^[0-9]+$ ]] || BACKOFF_UNTIL=0
FAIL_PAUSE_UNTIL=$(cat "$FAIL_PAUSE_FILE" 2>/dev/null || echo 0)
[[ "$FAIL_PAUSE_UNTIL" =~ ^[0-9]+$ ]] || FAIL_PAUSE_UNTIL=0
LAST_LOG=$(ls "$LOG_DIR"/run-*.log 2>/dev/null | tail -n 1)
if [ $RUN_HELD = 0 ] && [ -n "$LAST_LOG" ] && [ "$(cat "$BACKOFF_SEEN_FILE" 2>/dev/null)" != "$LAST_LOG" ]; then
  [ $DRY_RUN = 0 ] && printf '%s\n' "$LAST_LOG" > "$BACKOFF_SEEN_FILE"
  if auth_hit "$LAST_LOG"; then
    # Not signed in (BUL-58): no more runs until the login works again; the attempt is handed back and the run is not a
    # failure for the streak. The owner is told once (not again while the pause file is there).
    if [ $DRY_RUN = 0 ]; then
      [ -f "$AUTH_NOTIFIED_FILE" ] && AUTH_NOTIFIED=1
      : > "$AUTH_NOTIFIED_FILE"
      printf '%s\n' $((NOW + BACKOFF_DEFAULT_SECONDS)) > "$AUTH_PAUSE_FILE"; refund_attempts "$LAST_LOG"
    fi
    log "Claude login failed (log: $LAST_LOG): $(claude_login_hint); starting no runs until it works"
    [ "${AUTH_NOTIFIED:-0}" = 1 ] || notify "Claude login expired: no watcher runs until you sign in (claude auth login)"
  elif limit_hit "$LAST_LOG"; then
    BACKOFF_UNTIL=$(reset_epoch "$LAST_LOG")
    if [ $DRY_RUN = 0 ]; then printf '%s\n' "$BACKOFF_UNTIL" > "$BACKOFF_FILE"; refund_attempts "$LAST_LOG"; fi
    log "usage limit hit (log: $LAST_LOG); starting no runs until $(fmt_epoch "$BACKOFF_UNTIL" '+%Y-%m-%d %H:%M:%S')"
    notify "Usage limit hit: no watcher runs until $(fmt_epoch "$BACKOFF_UNTIL" '+%H:%M')"
  elif run_failed "$LAST_LOG"; then
    streak=$(cat "$FAIL_STREAK_FILE" 2>/dev/null || echo 0); [[ "$streak" =~ ^[0-9]+$ ]] || streak=0
    streak=$((streak + 1))
    [ $DRY_RUN = 0 ] && printf '%s\n' "$streak" > "$FAIL_STREAK_FILE"
    if [ "$streak" -ge "$FAIL_STREAK_PAUSE_AT" ]; then
      FAIL_PAUSE_UNTIL=$((NOW + BACKOFF_DEFAULT_SECONDS))
      [ $DRY_RUN = 0 ] && printf '%s\n' "$FAIL_PAUSE_UNTIL" > "$FAIL_PAUSE_FILE"
      log "run failures: $streak runs in a row ended without finishing (log: $LAST_LOG); starting no runs until $(fmt_epoch "$FAIL_PAUSE_UNTIL" '+%Y-%m-%d %H:%M:%S')"
      [ "$streak" = "$FAIL_STREAK_PAUSE_AT" ] && notify "$streak watcher runs failed in a row: no runs until $(fmt_epoch "$FAIL_PAUSE_UNTIL" '+%H:%M'); see gate.log"
    fi
  else
    [ $DRY_RUN = 0 ] && rm -f "$FAIL_STREAK_FILE" "$AUTH_NOTIFIED_FILE"
  fi
fi
BACKING_OFF=0; BACKOFF_KIND=limit
if [ $RUN_HELD = 0 ]; then
  if [ "$BACKOFF_UNTIL" -le "$NOW" ] && [ -f "$BACKOFF_FILE" ]; then
    [ $DRY_RUN = 0 ] && rm -f "$BACKOFF_FILE"
    log "usage-limit back-off over; resuming"
  fi
  if [ "$FAIL_PAUSE_UNTIL" -le "$NOW" ] && [ -f "$FAIL_PAUSE_FILE" ]; then
    [ $DRY_RUN = 0 ] && rm -f "$FAIL_PAUSE_FILE"
    log "run failures: pause over; resuming"
  fi
  if [ "$FAIL_PAUSE_UNTIL" -gt "$BACKOFF_UNTIL" ]; then BACKOFF_UNTIL=$FAIL_PAUSE_UNTIL; BACKOFF_KIND=failures; fi
  if [ -f "$AUTH_PAUSE_FILE" ]; then
    # The sweep fingerprint would hold the waiting work back for an hour after sign-in: forget it while paused.
    [ $DRY_RUN = 0 ] && rm -f "$FINGERPRINT_FILE"
    auth_until=$(cat "$AUTH_PAUSE_FILE" 2>/dev/null); [[ "$auth_until" =~ ^[0-9]+$ ]] || auth_until=0
    claude_login_state; auth_st=$?
    if [ $auth_st = 0 ] || { [ $auth_st = 2 ] && [ "$auth_until" -le "$NOW" ]; }; then
      [ $DRY_RUN = 0 ] && rm -f "$AUTH_PAUSE_FILE"
      [ $auth_st = 0 ] && [ $DRY_RUN = 0 ] && rm -f "$AUTH_NOTIFIED_FILE"
      log "Claude login works again; resuming"
    else
      [ "$auth_until" -gt "$NOW" ] || auth_until=$((NOW + TICK_SECONDS))
      BACKOFF_UNTIL=$auth_until; BACKOFF_KIND=login
    fi
  fi
  [ "$BACKOFF_UNTIL" -gt "$NOW" ] && BACKING_OFF=1
  if [ $BACKING_OFF = 1 ]; then write_status backoff; else write_status idle; fi
fi

# 2. Ask Linear (the key goes to curl via stdin, never in argv or logs).
#    <PREFIX>_FAKE_RESPONSE=<file> replaces the main query's API call and
#    <PREFIX>_API_URL / <PREFIX>_LINEAR_KEY point other calls at a fake (tests only).
_flt="team: { key: { eq: \"$TEAM\" } }"
QUERY=$(gq "query { issues(first: $PAGE_SIZE, filter: { $_flt, state: { name: { in: [\"$ST_RTI\", \"$ST_PROG\", \"$ST_REVIEW\", \"$ST_READY\"] } } }) { nodes { id identifier branchName priority createdAt updatedAt state { name } labels(first: 15) { nodes { id name } } inverseRelations(first: 20) { nodes { type issue { identifier state { type } } } } } } queued: issues(first: $PAGE_SIZE, filter: { $_flt, labels: { name: { eq: \"$L_QUEUED\" } } }) { nodes { id identifier state { name } labels(first: 10) { nodes { id name } } } } agl: issues(first: $PAGE_SIZE, filter: { $_flt, labels: { name: { startsWith: \"$L_AGENT\" } } }) { nodes { id identifier state { name } labels(first: 15) { nodes { id name } } } } latest: issues(first: 1, orderBy: updatedAt, filter: { $_flt }) { nodes { updatedAt } } }")
# state_query <name>: the workflow state's id in the team. meta_query: also the viewer (who the gate acts as).
state_query() { gq "query { workflowStates(filter: { $_flt, name: { eq: \"$1\" } }) { nodes { id } } }"; }
#    The issue a parked run is handed back to goes to the owner (people.owner.name), not to `viewer`: with the app
#    token the viewer is the app (BUL-74). owner_id: the id the meta_query's users part found, "" unless exactly one.
meta_query() {
  local n; n=$(jq -Rn --arg v "$OWNER_NAME" '$v')
  gq "query { users(filter: { or: [{ email: { eq: $n } }, { name: { eqIgnoreCase: $n } }, { displayName: { eqIgnoreCase: $n } }] }) { nodes { id } } workflowStates(filter: { $_flt, name: { eq: \"$ST_NEEDS\" } }) { nodes { id } } }"
}
owner_id() { jq -r 'if (.data.users.nodes | length) == 1 then .data.users.nodes[0].id else empty end' <<< "$1" 2>/dev/null; }

# linear <json body>: prints the response (tracker.api_url, default api.linear.app). Exit 2 = no key, 1 = request failed.
# Reads and writes use the app token when the app's client credentials are stored (it is fetched and renewed by
# lib-linear-token.sh), else the personal key as before (BUL-74).
linear() {
  local key out to=$TRACKER_READ_TIMEOUT
  [ -n "${LINEAR_WRITE_OUT:-}" ] && to=$TRACKER_WRITE_TIMEOUT
  key="${FACTORY_LINEAR_KEY:-$(ov LINEAR_KEY)}"
  if [ -z "$key" ]; then
    lt_read_mode "$KEY_SERVICE" "$APP_SERVICE" >/dev/null || return 2
    out=$(LT_WRITE_OUT="${LINEAR_WRITE_OUT:-}" lt_read "$KEY_SERVICE" "$APP_SERVICE" "$API_URL" "$to" "$1") || { printf '%s' "$out"; return 1; }
    printf '%s' "$out"; return 0
  fi
  out=$(printf 'header = "Authorization: %s"\n' "$key" | curl -sS --connect-timeout 10 --max-time "$to" --config - \
    ${LINEAR_WRITE_OUT:+-w '\n%{http_code}'} -H 'Content-Type: application/json' --data "$1" "$API_URL" 2>&1) || { printf '%s' "$out"; return 1; }
  printf '%s' "$out"
}

# linear_auth_fail <reason>: the credentials do not work. Starts nothing; the owner is told once (until a call works again).
LINEAR_AUTH_NOTIFIED_FILE="$GLOBAL_DIR/linear-auth-notified"
linear_auth_fail() {
  log "error: Linear credentials do not work ($1); starting no runs. Fix: store the app's <client id>:<client secret> with: security add-generic-password -U -s '$APP_SERVICE-client' -a \"\$USER\" -w (docs/factory/setup.md)"
  if [ $DRY_RUN = 0 ] && [ ! -f "$LINEAR_AUTH_NOTIFIED_FILE" ]; then
    : > "$LINEAR_AUTH_NOTIFIED_FILE"
    notify "Linear credentials do not work: no watcher runs until fixed (see the gate log)"
  fi
  exit 0
}

if [ -n "$FAKE_RESPONSE" ]; then
  RESPONSE=$(cat "$FAKE_RESPONSE")
else
  RESPONSE=$(linear "$QUERY"); rc=$?
  if [ $rc = 2 ]; then linear_auth_fail "no Keychain item '$APP_SERVICE-client' or '$KEY_SERVICE'"; fi
  if [ $rc != 0 ]; then
    case "$RESPONSE" in "could not fetch the app token"*|"no Keychain item"*) linear_auth_fail "${RESPONSE:0:150}" ;; esac
    log "error: Linear API request failed: ${RESPONSE:0:200}"; exit 0
  fi
  if lt_rejected "$RESPONSE"; then linear_auth_fail "Linear rejected the token and it could not be renewed"; fi
  [ $DRY_RUN = 1 ] || rm -f "$LINEAR_AUTH_NOTIFIED_FILE"
fi

if ! printf '%s' "$RESPONSE" | jq -e '.data.issues.nodes' >/dev/null 2>&1; then
  log "error: unexpected Linear response: $(printf '%s' "$RESPONSE" | jq -c '.errors // .' 2>/dev/null | cut -c1-300)"
  exit 0
fi

# Change marker for the board job: the newest updatedAt among tracker issue
# (status moves and comments both bump it), from the same request. Written only
# when it changed; on a failed call we exited above and left the file alone.
LATEST=$(printf '%s' "$RESPONSE" | jq -r '.data.latest.nodes[0].updatedAt // empty' 2>/dev/null)
MARKER_FILE="$STATE_DIR/linear-changed"
if [ $DRY_RUN = 0 ] && [ -n "$LATEST" ] && [ "$(cat "$MARKER_FILE" 2>/dev/null)" != "$LATEST" ]; then
  printf '%s\n' "$LATEST" > "$MARKER_FILE.tmp" && mv "$MARKER_FILE.tmp" "$MARKER_FILE"
fi

# 2a. Label hygiene and the `queued` label. Linear API only.
READY_JQ="select(.state.name == $J_RTI
        and ([.labels.nodes[].name] | index($J_NH) | not)
        and ([.inverseRelations.nodes[]? | select(.type == \"blocks\")
              | select(.issue.state.type != \"completed\" and .issue.state.type != \"canceled\")] | length == 0))"
# writes keep Linear's answer so a failure says why (HTTP status and the first
# error message, never the key or headers). WRITE_ERR holds the reason after a failure.
WRITE_ERR=""
linear_write() {  # linear_write <request json> <jq path to .success>: 0 on success
  local raw code body msg rc
  WRITE_ERR=""
  raw=$(LINEAR_WRITE_OUT=1 linear "$1"); rc=$?
  if [ $rc = 2 ]; then WRITE_ERR="no API key"; return 1; fi
  if [ $rc != 0 ] || [ -z "$raw" ]; then WRITE_ERR="no response"; return 1; fi
  code=${raw##*$'\n'}; body=${raw%$'\n'*}
  if jq -e "$2 == true" >/dev/null 2>&1 <<< "$body"; then return 0; fi
  msg=$(jq -r '.errors[0].message // empty' <<< "$body" 2>/dev/null | tr '\n' ' ' | cut -c1-200)
  [[ "$code" =~ ^[0-9]+$ ]] || code="?"
  WRITE_ERR="HTTP $code: ${msg:-no error message (body not a success)}"
  return 1
}
issue_update() {  # issue_update <uuid> <addedLabelIds json array> <removedLabelIds json array>
  local req
  req=$(jq -nc --arg id "$1" --argjson add "$2" --argjson rem "$3" \
    '{query:"mutation($id:String!,$input:IssueUpdateInput!){ issueUpdate(id:$id,input:$input){ success } }",variables:{id:$id,input:{addedLabelIds:$add,removedLabelIds:$rem}}}')
  linear_write "$req" '.data.issueUpdate.success'
}
issue_move() {  # issue_move <uuid> <stateId>
  local req
  req=$(jq -nc --arg id "$1" --arg s "$2" \
    '{query:"mutation($id:String!,$input:IssueUpdateInput!){ issueUpdate(id:$id,input:$input){ success } }",variables:{id:$id,input:{stateId:$s}}}')
  linear_write "$req" '.data.issueUpdate.success'
}
issue_comment() {  # issue_comment <uuid> <body>
  local req
  req=$(jq -nc --arg id "$1" --arg body "$2" '{query:"mutation($input:CommentCreateInput!){ commentCreate(input:$input){ success } }",variables:{input:{issueId:$id,body:$body}}}')
  linear_write "$req" '.data.commentCreate.success'
}
# log_write_error <key> <message>: log a failed write with its reason, at most once per key
# per hour (state: write-errors in the state dir), so a persistent failure doesn't clutter gate.log.
log_write_error() {
  local f="$STATE_DIR/write-errors" last
  last=$(awk -v k="$1" '$1 == k { t = $2 } END { print t + 0 }' "$f" 2>/dev/null)
  [ $((NOW - last)) -ge "$WRITE_ERROR_LOG_SECONDS" ] || return 0
  log "error: $2 [$WRITE_ERR]"
  { grep -v -F -- "$1 " "$f" 2>/dev/null; printf '%s %s\n' "$1" "$NOW"; } > "$f.tmp" 2>/dev/null && mv "$f.tmp" "$f"
}
hygiene() {
  # queued only while Ready to implement (not needs-human, unblocked); a Ready issue with a red PR goes back to In Review.
  local ready_ids ident uuid lid
  ready_ids=$(printf '%s' "$RESPONSE" | jq -r ".data.issues.nodes[] | $READY_JQ | .identifier" 2>/dev/null)
  while IFS=$'\t' read -r ident uuid lid; do
    [ -n "$uuid" ] && [ -n "$lid" ] || continue
    grep -qx -- "$ident" <<< "$ready_ids" && continue
    if issue_update "$uuid" '[]' "$(jq -nc --arg l "$lid" '[$l]')"; then log "$ident: removed queued (no longer Ready)"; else log_write_error "$ident:remove-queued" "$ident: couldn't remove queued"; fi
  done < <(printf '%s' "$RESPONSE" | jq -r --arg q "$L_QUEUED" '.data.queued.nodes[]? | [.identifier, .id, (.labels.nodes[] | select(.name==$q) | .id)] | @tsv' 2>/dev/null)
  ready_red
  # an agent:* role label is only meaningful while a run works the issue. Drop it from
  # issues that left In Progress / In Review, and (no live run) from issues without `watcher`;
  # PR upkeep holds no `watcher` and also works Ready issues (red CI), so while a run holds the lock
  # a Ready issue keeps its agent:upkeep.
  while IFS=$'\t' read -r ident uuid ids; do
    [ -n "$uuid" ] && [ -n "$ids" ] || continue
    if issue_update "$uuid" '[]' "$ids"; then log "$ident: removed stale agent label"; else log_write_error "$ident:remove-agent" "$ident: couldn't remove the agent label"; fi
  done < <(printf '%s' "$RESPONSE" | jq -r --argjson held "$RUN_HELD" --arg wl "$L_WATCHER" --arg ap "$L_AGENT" --arg sp "$ST_PROG" --arg sr "$ST_REVIEW" --arg sy "$ST_READY" '.data.agl.nodes[]?
    | ([.labels.nodes[].name] | index($wl)) as $w
    | select((.state.name != $sp and .state.name != $sr and (.state.name != $sy or $held == 0)) or ($w == null and $held == 0))
    | [.identifier, .id, ([.labels.nodes[] | select(.name | startswith($ap)) | .id] | tojson)] | @tsv' 2>/dev/null)
}
# an issue in Ready whose PR head has a failed `CI OK` goes back to In Review. The
# comment is posted once: after the move the issue is no longer Ready. PR upkeep takes it from there.
ready_red() {
  local ident uuid branch prs sha sid
  while IFS=$'\t' read -r ident uuid branch; do
    [ -n "$uuid" ] && [ -n "$branch" ] || continue
    prs=$(cd "$REPO" && bounded "$GH_BIN" pr list --head "$branch" --state open --json number,headRefOid,isCrossRepository,statusCheckRollup 2>/dev/null) || { log "$ident: Ready CI check: gh failed; skipped"; continue; }
    sha=$(jq -r --arg ci "$CI_CHECK" --argjson red "$CI_RED" '[.[]? | select(.isCrossRepository != true) | select(any(.statusCheckRollup[]?; .name == $ci and ((.conclusion // "") | IN($red[]))))][0].headRefOid // empty' <<< "$prs" 2>/dev/null)
    [ -n "$sha" ] || continue
    sid=$(linear "$(state_query "$ST_REVIEW")" | jq -r '.data.workflowStates.nodes[0].id // empty' 2>/dev/null)
    [ -n "$sid" ] || { log "error: $ST_REVIEW state not found in the tracker; $ident left in $ST_READY"; continue; }
    if issue_move "$uuid" "$sid"; then
      issue_comment "$uuid" "$BOT **CI went red after $ST_READY:** \`$CI_CHECK\` failed on ${sha:0:7}. Moved back to $ST_REVIEW; PR upkeep will pick it up." || log_write_error "$ident:ready-red-comment" "$ident: moved to In Review, but the comment failed"
      log "$ident: $ST_READY but $CI_CHECK failed on ${sha:0:7}; moved to $ST_REVIEW"
    else log_write_error "$ident:ready-red" "$ident: couldn't move to $ST_REVIEW"; fi
  done < <(printf '%s' "$RESPONSE" | jq -r --arg r "$ST_READY" '.data.issues.nodes[] | select(.state.name == $r) | select(.id) | [.identifier, .id, (.branchName // "")] | @tsv' 2>/dev/null)
}
queue_ready() {  # queue_ready <held|backoff>: label + one comment per Ready issue that lacks `queued`
  local mode=$1 todo qid body ident uuid meta ids started_hm end_hm kind holder
  todo=$(printf '%s' "$RESPONSE" | jq -r ".data.issues.nodes[] | $READY_JQ | select(.id) | select([.labels.nodes[].name] | index($J_QUEUED) | not) | [.identifier, (.id // \"\")] | @tsv" 2>/dev/null)
  [ -n "$todo" ] || return 0
  qid=$(linear "$(gq "query { issueLabels(filter: { name: { eq: \"$L_QUEUED\" } }) { nodes { id } } }")" | jq -r '.data.issueLabels.nodes[0].id // empty' 2>/dev/null)
  [ -n "$qid" ] || { log "error: $L_QUEUED label not found in the tracker; skipped"; return 0; }
  if [ "$mode" = held ]; then
    meta=$(cat "$LOCK_DIR/meta" 2>/dev/null); jq -e . >/dev/null 2>&1 <<< "$meta" || meta='{}'
    kind=$(jq -r '.kind // "run"' <<< "$meta"); ids=$(jq -r '(.issues // []) | join(", ")' <<< "$meta")
    holder=$(jq -r --arg me "$CFG_SLUG" '.project // empty | select(. != $me)' <<< "$meta")   # another project's run: say whose
    [ -z "$holder" ] || { ids="$holder${ids:+ $ids}"; [ -n "$ids" ] || ids=$holder; }
    started_hm=$(fmt_epoch "$HELD_STARTED" '+%H:%M'); end_hm=$(fmt_epoch $((HELD_STARTED + HELD_CAP * 60)) '+%H:%M')
    if [ -n "$ids" ]; then body="$BOT **Queued:** the watcher is busy with $ids (since $started_hm). This issue will be picked up after that run; its latest end is ~$end_hm."
    else body="$BOT **Queued:** the watcher is busy with a $kind (since $started_hm). This issue will be picked up after it; its latest end is ~$end_hm."; fi
  elif [ "$BACKOFF_KIND" = login ]; then
    body="$BOT **Queued:** the Claude login on this Mac has expired. Sign in with \`claude auth login\`; this issue will be picked up after that, with nothing else to do."
  elif [ "$BACKOFF_KIND" = failures ]; then
    body="$BOT **Queued:** the watcher is paused after repeated failed runs until $(fmt_epoch "$BACKOFF_UNTIL" '+%H:%M'). This issue will be picked up after that."
  else
    body="$BOT **Queued:** the watcher is backing off after a usage limit until $(fmt_epoch "$BACKOFF_UNTIL" '+%H:%M'). This issue will be picked up after that."
  fi
  while IFS=$'\t' read -r ident uuid; do
    [ -n "$uuid" ] || continue
    if issue_update "$uuid" "$(jq -nc --arg l "$qid" '[$l]')" '[]'; then
      issue_comment "$uuid" "$body" || log_write_error "$ident:queued-comment" "$ident: queued, but the comment failed"
      log "$ident: queued ($mode)"
    else log_write_error "$ident:add-queued" "$ident: couldn't add queued"; fi
  done <<< "$todo"
}
[ $DRY_RUN = 0 ] && hygiene

# 2a'. Automation (automation.* in factory.yaml): the gate itself moves an eligible Spec issue to Ready to implement
#      and merges an eligible pull request. Linear API, gh and git only: no Claude. Both switches are off by default;
#      the override labels (tracker.labels.auto_*) can turn one step on for one issue. Rules 10 and 11 forbid agents
#      from doing either step; the gate is not an agent. A reason an issue is left alone is logged once, until it changes.
AUTO_PICKED_FILE="$STATE_DIR/auto-picked"          # "<issue> <epoch>": issues the gate has picked up (never again)
AUTO_MERGED_FILE="$STATE_DIR/auto-merged"          # "<issue> <head sha>": issues the gate has merged
AUTO_REFUSED_FILE="$STATE_DIR/auto-merge-refused"  # "<issue> <head sha> <why>": GitHub refused this head; not tried again
AUTO_PICK_BOARD_FILE="$STATE_DIR/auto-pickup-reasons.json"   # { "KEY-1": "reason" } for the board (Spec issues)
AUTO_BASE_FILE="$STATE_DIR/auto-quiet-base"        # "<issue> <epoch>": when the issue last changed, before the gate's own comment touched it
AUTO_SEEN_FILE="$STATE_DIR/auto-reasons-seen"      # "<issue>\t<kind>\t<reason>" logged on an earlier tick
AUTO_BOARD_FILE="$STATE_DIR/auto-merge-reasons.json"   # { "KEY-1": "reason" } for the board
AUTO_REASONS=""; AUTO_KINDS=""; AUTO_WHY=""; AUTO_CTX=""
US=$'\037'
read -r -d '' AUTO_JQ_COMMON <<'JQ' || true
def ts: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
def has($L; $x): ($L | index($x)) != null;
def size: ([.labels.nodes[].name | ascii_upcase | select(test("^(SIZE[: /]+)?[SML]$")) | .[-1:]] | unique
           | if index("L") then "L" elif index("M") then "M" elif index("S") then "S" else "" end);
def sizereason($sizes): size as $z | if ($sizes | index($z)) == null then "size \(if $z == "" then "none" else $z end) is not in \($sizes | join(", "))" else null end;
def firstof: map(select(. != null)) | first;
def isbot: (.body // "") | sub("^\\s+"; "") | startswith($bot);
def gatenote($k): isbot and ((.body // "") | contains("**\($k) automatically:**"));
def isgate: gatenote("Not picked up") or gatenote("Not merged");
def lastnote($i; $k): [$i.comments.nodes[]? | select(gatenote($k))] | sort_by(.createdAt) | last;
def flat: (. // "") | gsub("[\t\n\u001f]"; " ") | sub("\\s+$"; "");
def clock: strftime("%Y-%m-%d %H:%M UTC");
JQ
read -r -d '' AUTO_PICK_JQ <<'JQ' || true
def section($desc; $name):
  reduce (($desc // "") | split("\n"))[] as $l ({found: false, on: false, lvl: 0, out: []};
    ([$l | capture("^(?<h>#{1,6})[ \t]+(?<t>.*)$")] | first) as $h
    | if $h != null then
        ($h.h | length) as $n
        | ($h.t | sub("[ \t#]+$"; "") | gsub("[*_`:]"; "") | ascii_downcase | sub("^ +"; "") | sub(" +$"; "")) as $t
        | (if .on and $n <= .lvl then .on = false else . end)
        | (if (.on | not) and $t == ($name | ascii_downcase) then .on = true | .found = true | .lvl = $n else . end)
      elif .on then .out += [$l] else . end)
  | {found: .found, text: (.out | join("\n") | gsub("<!--[^>]*-->"; "") | sub("^\\s+"; "") | sub("\\s+$"; ""))};
.data.issues.nodes[] | . as $i | [.labels.nodes[].name] as $L
| has($L; $napl) as $no | has($L; $apl) as $auto
| lastnote($i; "Not picked up") as $gc
| ([$i.comments.nodes[]? | select(gatenote("Not picked up")) | ((.updatedAt // .createdAt) | ts)] | max) as $gct
| (if $gct != null and ($i.updatedAt | ts) <= $gct + 10 and $bases[$i.identifier] != null then $bases[$i.identifier] else ($i.updatedAt | ts) end) as $eff
| (if $no then {d: "skip", r: "it has the \($napl) label"}
   elif ($enabled or $auto) | not then {d: "ignore"}
   else
     ( [ (if has($L; $nh) or has($L; $aq) then "it has \($nh) or \($aq)" else null end),
         ([$i.inverseRelations.nodes[]? | select(.type == "blocks") | select(.issue.state.type != "completed" and .issue.state.type != "canceled") | .issue.identifier] as $b
           | if ($b | length) > 0 then "blocked by \($b | join(", "))" else null end),
         ([$sections[] as $n | section($i.description; $n) as $s
           | if ($s.found | not) then "section \($n) is missing"
             elif ($s.text | length) == 0 then "section \($n) is empty"
             elif ($n | ascii_downcase | test("acceptance")) and ($s.text | test("(?m)^\\s*[-*+]\\s*\\[[ xX]\\]\\s*\\S") | not) then "section \($n) has no filled checkbox"
             else null end] | firstof),
         (if ($now - $eff) < ($quiet * 60) then "changed recently; the quiet period ends at \(($eff + $quiet * 60) | clock)" else null end),
         (if ($prior | index($i.identifier)) != null or any($i.comments.nodes[]?; .body | contains("Picked up automatically")) then "the gate picked it up before; it waits for the owner" else null end),
         (if ($auto | not) and (($i.description // "") | sub("^\\s+"; "") | startswith($bot)) then "an agent filed it; it needs the \($apl) label" else null end)
       ] | firstof) as $safety
     | if $safety != null then {d: "skip", r: $safety}
       elif $auto then {d: "pick"}
       elif ($i | sizereason($sizes)) != null then {d: "skip", r: ($i | sizereason($sizes))}
       else {d: "pick-capped"} end
   end)
| [$i.identifier, $i.id, .d, (.r // ""), ($gc.id // ""), ($gc.body | flat), ($eff | tostring)] | join("\u001f")
JQ
read -r -d '' AUTO_READY_JQ <<'JQ' || true
.data.issues.nodes[] | . as $i | [.labels.nodes[].name] as $L
| has($L; $naml) as $no
| lastnote($i; "Not merged") as $gcm | has($L; $aml) as $auto
| ([$i.history.nodes[]? | select(.toState.name == $ready) | .createdAt | ts] | max) as $rdy
| ([$i.comments.nodes[]? | select(isbot) | select(isgate | not) | select(.body | test("(?i)\\*{0,2}Auto-merge:\\*{0,2}\\s*\\**\\s*(yes|no)\\b"))] | sort_by(.createdAt) | last) as $rec
| ([($rec.body // "") | capture("(?i)\\*{0,2}Auto-merge:\\*{0,2}\\s*\\**\\s*(?<v>yes|no)\\b[ \t*:—–-]*(?<rest>[^\n]*)")] | first) as $m
| ([($m.rest // "") | capture("(?<s>[0-9a-f]{7,40})")] | first | .s // "") as $sha
| (if $no then {d: "skip", r: "it has the \($naml) label"}
   elif ($enabled or $auto) | not then {d: "ignore"}
   else
     ( [ (if $L | any(. == $w or . == $nh or . == $aq or startswith($agp)) then "it has a \($w), agent, \($nh) or \($aq) label" else null end),
         (if $m == null then "the finishing run recorded no Auto-merge line"
          elif ($m.v | ascii_downcase) == "no" then "the finishing run recorded Auto-merge: no (\($m.rest))"
          elif $sha == "" then "the Auto-merge: yes line names no commit" else null end),
         (if $rdy == null then "cannot tell when it became \($ready)"
          elif any($i.comments.nodes[]?; (isbot | not) and ((.createdAt | ts) > $rdy)) then "the owner commented on the issue since it became \($ready)" else null end),
         (if $rdy != null and ($now - $rdy) < ($wait * 60) then "waiting: the wait of \($wait) min after \($ready) ends at \(($rdy + $wait * 60) | clock)" else null end)
       ] | firstof) as $safety
     | if $safety != null then {d: "skip", r: $safety} else {d: "go"} end
   end)
| [$i.identifier, $i.id, ($i.branchName // ""), .d, (.r // ""), (if $auto then "1" else "0" end), ($i | sizereason($sizes) // ""), ($rdy // 0 | tostring), $sha, ($gcm.id // ""), ($gcm.body | flat)] | join("\u001f")
JQ
read -r -d '' AUTO_PR_JQ <<'JQ' || true
def cname: .name // .context // "";
def cstate: if (.__typename == "StatusContext") or (.status == null and .state != null) then .state
            elif .status != "COMPLETED" then "PENDING" else (.conclusion // "PENDING") end;
def isbot: (.body // "") | sub("^\\s+"; "") | startswith($bot);
.[0] as $p | ($p.statusCheckRollup // []) as $ck | ($p.headRefOid // "") as $h
| ([ (if $p.isDraft then "the pull request is a draft" else null end),
     (if $p.isCrossRepository then "the pull request is from another repository" else null end),
     (if ($p.headRefName | startswith($prefix) | not) then "branch \($p.headRefName) is not on the prefix \($prefix)" else null end),
     (if $p.baseRefName != $base then "it targets \($p.baseRefName), not \($base)" else null end),
     (($ck | map(select(cname == $ci)) | last) as $c
       | if $c == null then "\($ci) has not run on \($h[0:7])"
         elif ($c | cstate) != "SUCCESS" then "\($ci) is \($c | cstate | ascii_downcase) on \($h[0:7])" else null end),
     ([$ck[] | select(cname != $ci) | select(cstate | IN("SUCCESS", "NEUTRAL", "SKIPPED") | not)] | first
       | if . == null then null else "check \(cname) is \(cstate | ascii_downcase)" end),
     (if $p.mergeable == "CONFLICTING" then "it has merge conflicts"
      elif $p.mergeable != "MERGEABLE" then "GitHub has not said whether it merges cleanly (\(($p.mergeable // "unknown") | ascii_downcase))" else null end)
   ] | firstof) as $a
| ([ (if $p.reviewDecision == "CHANGES_REQUESTED" or any(($p.latestReviews // [])[]; .state == "CHANGES_REQUESTED") then "a review requests changes" else null end),
     (if any(($p.comments // [])[]; (isbot | not) and ((.createdAt | ts) > $rdy))
         or any(($p.reviews // [])[]; ((.body // "") | length) > 0 and (isbot | not) and ((.submittedAt | ts) > $rdy))
      then "the owner commented on the pull request since it became Ready" else null end),
     (if ($p.changedFiles // 0) > (($p.files // []) | length) then "too many files to check the protected paths" else null end),
     (([($p.files // [])[].path | select(. as $f | any($prot[]; . as $q | $f == $q or ($f | startswith(($q | rtrimstr("/")) + "/"))))] | first)
       | if . == null then null else "it changes the protected path \(.)" end)
   ] | firstof) as $b
| ((($p.additions // 0) + ($p.deletions // 0)) as $n | if $auto == 1 then null elif $n > $maxlines then "\($n) changed lines; the limit is \($maxlines)" else null end) as $lim
| [($p.number | tostring), $h, ($a // ""), ($b // ""), ($lim // ""), ($p | length | tostring), ($p.headRefName // "")] | join("\u001f")
JQ

auto_reason() { AUTO_REASONS+="$1"$'\t'"$2"$'\t'"$3"$'\n'; }   # auto_reason <issue> <pickup|merge> <why not>
auto_ctx() { AUTO_CTX+="$1$US$2$US$3$US$4$US$5$US$6"$'\n'; }   # auto_ctx <issue> <kind> <uuid> <gate comment id> <its body> <last change epoch>
comment_edit() {  # comment_edit <comment id> <body>
  local req
  req=$(jq -nc --arg id "$1" --arg body "$2" '{query:"mutation($id:String!,$input:CommentUpdateInput!){ commentUpdate(id:$id,input:$input){ success } }",variables:{id:$id,input:{body:$body}}}')
  linear_write "$req" '.data.commentUpdate.success'
}
auto_note() { if [ -n "$2" ]; then comment_edit "$2" "$3"; else issue_comment "$1" "$3"; fi; }   # auto_note <uuid> <existing gate comment id or ""> <body>
# auto_write_notes: one gate comment per issue and step saying why it was left alone, edited when the reason changes and
# not rewritten when it has not. A failed write is logged and tried again next tick; it never stops a pickup or merge.
auto_write_notes() {
  local line id kind reason ctx uuid cid cbody eff label want
  [ $DRY_RUN = 0 ] || return 0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    IFS=$'\t' read -r id kind reason <<< "$line"
    ctx=$(awk -F"$US" -v i="$id" -v k="$kind" '$1 == i && $2 == k { print; exit }' <<< "$AUTO_CTX")
    [ -n "$ctx" ] || continue
    IFS="$US" read -r _ _ uuid cid cbody eff <<< "$ctx"
    [ -n "$uuid" ] || continue
    if [ "$kind" = pickup ]; then label="Not picked up automatically"; else label="Not merged automatically"; fi
    want="$BOT **$label:** $reason"
    [ "$cbody" != "$want" ] || continue
    if auto_note "$uuid" "$cid" "$want"; then
      [ "$kind" != pickup ] || [ -z "$eff" ] || { { grep -v -- "^$id " "$AUTO_BASE_FILE" 2>/dev/null; printf '%s %s\n' "$id" "$eff"; } > "$AUTO_BASE_FILE.tmp" && mv "$AUTO_BASE_FILE.tmp" "$AUTO_BASE_FILE"; }
    else log_write_error "$id:auto-note-$kind" "$id: could not write the \"$label\" comment"; fi
  done <<< "$AUTO_REASONS"
}
auto_flush() {  # logs each new reason once; a dry run prints them all and remembers nothing
  local line id kind reason what
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    IFS=$'\t' read -r id kind reason <<< "$line"
    if [ "$kind" = pickup ]; then what="not picked up"; else what="not merged"; fi
    if [ $DRY_RUN = 1 ]; then say "$id: $what: $reason"
    elif ! grep -qxF -- "$line" "$AUTO_SEEN_FILE" 2>/dev/null; then log "$id: $what: $reason"; fi
  done <<< "$AUTO_REASONS"
  [ $DRY_RUN = 0 ] || return 0
  auto_write_notes
  { awk -F'\t' -v ran="$AUTO_KINDS" 'index(" " ran " ", " " $2 " ") == 0' "$AUTO_SEEN_FILE" 2>/dev/null; printf '%s' "$AUTO_REASONS"; } > "$AUTO_SEEN_FILE.tmp" \
    && mv "$AUTO_SEEN_FILE.tmp" "$AUTO_SEEN_FILE"
  case " $AUTO_KINDS " in *" merge "*)
    printf '%s' "$AUTO_REASONS" | jq -Rn '[inputs | split("\t") | select(length == 3 and .[1] == "merge") | {(.[0]): .[2]}] | add // {}' > "$AUTO_BOARD_FILE.tmp" 2>/dev/null \
      && mv "$AUTO_BOARD_FILE.tmp" "$AUTO_BOARD_FILE" ;;
  esac
  case " $AUTO_KINDS " in *" pickup "*)
    printf '%s' "$AUTO_REASONS" | jq -Rn '[inputs | split("\t") | select(length == 3 and .[1] == "pickup") | {(.[0]): .[2]}] | add // {}' > "$AUTO_PICK_BOARD_FILE.tmp" 2>/dev/null \
      && mv "$AUTO_PICK_BOARD_FILE.tmp" "$AUTO_PICK_BOARD_FILE" ;;
  esac
}

auto_pickup() {
  local flt q resp prior bases today sid ident uuid d why cid cbody eff picked=0 n line=""
  AUTO_KINDS="$AUTO_KINDS pickup"
  flt=""; [ "$AP_ON" = true ] || flt=", labels: { name: { eq: \"$L_AP\" } }"
  q=$(gq "query AutoSpec { issues(first: $PAGE_SIZE, filter: { $_flt, state: { name: { eq: \"$ST_SPEC\" } }$flt }) { nodes { id identifier createdAt updatedAt description labels(first: 20) { nodes { name } } inverseRelations(first: 20) { nodes { type issue { identifier state { type } } } } comments(first: 50) { nodes { id body createdAt updatedAt } } } } }")
  resp=$(linear "$q") || { AUTO_KINDS=${AUTO_KINDS% pickup}; return 0; }
  if ! jq -e '.data.issues.nodes' >/dev/null 2>&1 <<< "$resp"; then
    AUTO_KINDS=${AUTO_KINDS% pickup}; WRITE_ERR=$(printf '%s' "${resp:0:100}" | tr '\n' ' '); log_write_error "auto-spec-read" "automation: could not read the $ST_SPEC issues"; return 0
  fi
  prior=$(awk '{ print $1 }' "$AUTO_PICKED_FILE" 2>/dev/null | jq -Rn '[inputs]')
  bases='{}'; [ ! -f "$AUTO_BASE_FILE" ] || bases=$(jq -Rn '[inputs | split(" ") | select(length == 2) | {(.[0]): (.[1] | tonumber? // 0)}] | add // {}' < "$AUTO_BASE_FILE" 2>/dev/null) || bases='{}'
  [ -n "$bases" ] || bases='{}'
  today=$(awk -v t=$((NOW - 86400)) '$2 + 0 >= t' "$AUTO_PICKED_FILE" 2>/dev/null | wc -l | tr -d ' ')
  while IFS="$US" read -r ident uuid d why cid cbody eff; do
    [ -n "$ident" ] || continue
    [ "$d" = ignore ] || auto_ctx "$ident" pickup "$uuid" "$cid" "$cbody" "$eff"
    case "$d" in
      ignore) continue ;;
      skip) auto_reason "$ident" pickup "$why"; continue ;;
      pick-capped)
        if [ $((today + picked)) -ge "$AP_MAX_DAY" ]; then auto_reason "$ident" pickup "the daily maximum of $AP_MAX_DAY is reached"; continue; fi ;;
    esac
    if [ $DRY_RUN = 1 ]; then say "$ident: would pick up: move to $ST_RTI"; picked=$((picked + 1)); continue; fi
    sid=$(linear "$(state_query "$ST_RTI")" | jq -r '.data.workflowStates.nodes[0].id // empty' 2>/dev/null)
    [ -n "$sid" ] || { log "error: $ST_RTI state not found in the tracker; $ident left in $ST_SPEC"; return 0; }
    if issue_move "$uuid" "$sid"; then
      printf '%s %s\n' "$ident" "$NOW" >> "$AUTO_PICKED_FILE"
      picked=$((picked + 1))
      auto_note "$uuid" "$cid" "$BOT **Picked up automatically** by the gate (automation.pickup): the Spec is complete, nothing blocks it and the quiet period has passed. Moved to $ST_RTI; the normal run, including the clarity check, follows." \
        || log_write_error "$ident:pickup-comment" "$ident: picked up, but the comment failed"
      log "$ident: picked up automatically: moved $ST_SPEC to $ST_RTI"
    else log_write_error "$ident:auto-pickup" "$ident: couldn't move to $ST_RTI"; fi
  done < <(jq -r --argjson now "$NOW" --argjson prior "$prior" --argjson bases "$bases" --arg bot "$BOT" --arg nh "$L_NEEDS_HUMAN" --arg aq "$L_AQ" --arg apl "$L_AP" --arg napl "$L_NAP" \
    --argjson enabled "$AP_ON" --argjson sizes "$AP_SIZES" --argjson sections "$AP_SECTIONS" --argjson quiet "$AP_QUIET" "$AUTO_JQ_COMMON $AUTO_PICK_JQ" <<< "$resp" 2>/dev/null)
}

# auto_head_ok <checked sha> <head sha>: 0 when the head contains the latest default branch and is the checked commit
# or only conflict-free merges of the default branch on top of it. Otherwise 1, with the reason in AUTO_WHY.
auto_head_ok() {
  local checked=$1 head=$2 full prev x p1 p2 extra tree rest
  git -C "$REPO" cat-file -e "$head^{commit}" 2>/dev/null || { AUTO_WHY="the head commit ${head:0:7} is not in the local clone"; return 1; }
  git -C "$REPO" merge-base --is-ancestor "origin/$DEFAULT_BRANCH" "$head" 2>/dev/null \
    || { AUTO_WHY="the branch does not contain the latest $DEFAULT_BRANCH"; return 1; }
  case "$head" in "$checked"*) return 0 ;; esac
  full=$(git -C "$REPO" rev-parse -q --verify "$checked^{commit}" 2>/dev/null) || { AUTO_WHY="the checked commit $checked is not in the local clone"; return 1; }
  git -C "$REPO" merge-base --is-ancestor "$full" "$head" 2>/dev/null || { AUTO_WHY="the head ${head:0:7} is not built on the checked commit ${checked:0:7}"; return 1; }
  prev=$full
  while read -r x p1 p2 extra; do
    [ -n "$x" ] || continue
    if [ -z "$p2" ] || [ -n "$extra" ] || [ "$p1" != "$prev" ]; then AUTO_WHY="the head ${head:0:7} has changes after the checked commit ${checked:0:7}"; return 1; fi
    git -C "$REPO" merge-base --is-ancestor "$p2" "origin/$DEFAULT_BRANCH" 2>/dev/null || { AUTO_WHY="commit ${x:0:7} after the checked commit is not a merge of $DEFAULT_BRANCH"; return 1; }
    tree=$(git -C "$REPO" merge-tree --write-tree "$p1" "$p2" 2>/dev/null | head -n 1) || tree=""
    if [ -z "$tree" ] || [ "$tree" != "$(git -C "$REPO" rev-parse "$x^{tree}" 2>/dev/null)" ]; then AUTO_WHY="merge ${x:0:7} of $DEFAULT_BRANCH has conflicts or changes of its own"; return 1; fi
    prev=$x
  done < <(git -C "$REPO" rev-list --first-parent --reverse --parents "$full..$head" 2>/dev/null)
  [ "$prev" = "$head" ] || { AUTO_WHY="the head ${head:0:7} is not reached from the checked commit by merges of $DEFAULT_BRANCH"; return 1; }
  return 0
}

# auto_skip_check <head sha>: 0 when the pull request adds no line that disables or narrows tests. Otherwise 1, with the
# reason in AUTO_WHY. Reads only the added lines of test files (a path containing "test" or "spec") in the diff from the
# default branch to the head, from the local clone. A diff that cannot be read, or a pattern that cannot be used, stops the merge.
# No label lifts it. The built-in list is fixed; automation.merge.skip_patterns (extended regexes) only adds to it.
AUTO_SKIP_BUILTIN=('.only(' '.todo(' 'xit(' 'xdescribe(' 'xtest(' '@unittest.skip' 'skipTest(' 'pytest.skip(' 'pytest.mark.skip' 'pytest.mark.xfail' 't.Skip' '#[ignore' '@Disabled' '@Ignore' '.skip(')
AUTO_SKIP_ERE=('\.only\(' '\.todo\(' '(^|[^A-Za-z0-9_])xit\(' '(^|[^A-Za-z0-9_])xdescribe\(' '(^|[^A-Za-z0-9_])xtest\(' '@unittest\.skip' 'skipTest\(' 'pytest\.skip\(' 'pytest\.mark\.skip' 'pytest\.mark\.xfail' '(^|[^A-Za-z0-9_])t\.Skip' '#\[ignore' '@Disabled' '@Ignore' '\.skip\(')
# (the generic .skip( is last so the Python patterns that contain it are named first)
auto_skip_check() {
  local head=$1 d texts paths i pat rc n f
  d=$(mktemp -d "${TMPDIR:-/tmp}/auto-skip.XXXXXX") || { AUTO_WHY="could not read the diff to check for skipped tests"; return 1; }
  texts="$d/texts"; paths="$d/paths"; : > "$texts"; : > "$paths"
  if ! git -C "$REPO" -c core.quotepath=false diff -U0 --no-color --no-ext-diff --no-renames "origin/$DEFAULT_BRANCH...$head" > "$d/diff" 2>/dev/null; then
    rm -rf "$d"; AUTO_WHY="could not read the diff to check for skipped tests"; return 1
  fi
  LC_ALL=C awk -v T="$texts" -v P="$paths" '
    /^diff --git / { hdr = 1; next }
    hdr && /^\+\+\+ / { f = substr($0, 5); sub(/^"/, "", f); sub(/"$/, "", f); sub(/\t.*$/, "", f); if (f == "/dev/null") f = ""; else sub(/^b\//, "", f); t = (f != "" && tolower(f) ~ /test|spec/); next }
    /^@@/ { hdr = 0; next }
    !hdr && t && /^\+/ { print substr($0, 2) >> T; print f >> P }
  ' "$d/diff" || { rm -rf "$d"; AUTO_WHY="could not read the diff to check for skipped tests"; return 1; }
  if [ ! -s "$texts" ]; then rm -rf "$d"; return 0; fi
  for i in "${!AUTO_SKIP_BUILTIN[@]}"; do
    LC_ALL=C grep -a -n -m1 -E -e "${AUTO_SKIP_ERE[$i]}" "$texts" > "$d/hit" 2>/dev/null; rc=$?
    if [ $rc = 0 ]; then
      n=$(cut -d: -f1 "$d/hit"); f=$(sed -n "${n}p" "$paths"); AUTO_WHY="it adds a line with the skip pattern ${AUTO_SKIP_BUILTIN[$i]} in $f"; rm -rf "$d"; return 1
    fi
  done
  while IFS= read -r pat; do
    [ -n "$pat" ] || continue
    LC_ALL=C grep -a -n -m1 -E -e "$pat" "$texts" > "$d/hit" 2>/dev/null; rc=$?
    if [ $rc = 0 ]; then
      n=$(cut -d: -f1 "$d/hit"); f=$(sed -n "${n}p" "$paths"); AUTO_WHY="it adds a line with the skip pattern $pat in $f"; rm -rf "$d"; return 1
    fi
    if [ $rc != 1 ]; then AUTO_WHY="the skip pattern $pat is not a valid regular expression"; rm -rf "$d"; return 1; fi
  done < <(jq -r '.[]' <<< "$AM_SKIP" 2>/dev/null)
  rm -rf "$d"; return 0
}

auto_merge() {
  local want=0 q resp prot upkeep=0 fetched=0 kind ident uuid branch d why auto limit rdy checked prs res
  local num head ra rb rl rn rbr out sha7 rc n refused cid cbody merged_now=""
  [ "$AM_ON" = true ] && want=1
  printf '%s' "$RESPONSE" | jq -e --arg r "$ST_READY" --arg l "$L_AM" 'any(.data.issues.nodes[]?; .state.name == $r and (any(.labels.nodes[]?; .name == $l)))' >/dev/null 2>&1 && want=1
  [ $want = 1 ] || { [ $DRY_RUN = 1 ] || rm -f "$AUTO_BOARD_FILE"; return 0; }
  AUTO_KINDS="$AUTO_KINDS merge"
  q=$(gq "query AutoReady { issues(first: $PAGE_SIZE, filter: { $_flt, state: { name: { eq: \"$ST_READY\" } } }) { nodes { id identifier branchName updatedAt labels(first: 20) { nodes { name } } history(first: 50) { nodes { createdAt toState { name } } } comments(first: 50) { nodes { id body createdAt updatedAt } } } } }")
  resp=$(linear "$q") || { AUTO_KINDS=${AUTO_KINDS% merge}; return 0; }
  if ! jq -e '.data.issues.nodes' >/dev/null 2>&1 <<< "$resp"; then
    AUTO_KINDS=${AUTO_KINDS% merge}; WRITE_ERR=$(printf '%s' "${resp:0:100}" | tr '\n' ' '); log_write_error "auto-ready-read" "automation: could not read the $ST_READY issues"; return 0
  fi
  # an upkeep run that holds the lock may be working a Ready issue's pull request: merge nothing meanwhile
  if [ "${RUN_HELD:-0}" = 1 ] && [ "$(jq -r '.kind // empty' "$LOCK_DIR/meta" 2>/dev/null)" = upkeep ]; then upkeep=1; fi
  prot=$(jq -nc --argjson a "$AM_PROTECTED" --arg p "$PROMPTS_DIR" '["factory.yaml", "factory-models.yaml", ".github", ".claude", $p] + $a')
  while IFS="$US" read -r ident uuid branch d why auto limit rdy checked cid cbody; do
    [ -n "$ident" ] || continue
    [ "$d" = ignore ] && continue
    auto_ctx "$ident" merge "$uuid" "$cid" "$cbody" ""
    if [ "$d" = skip ]; then auto_reason "$ident" merge "$why"; continue; fi
    awk -v i="$ident" '$1 == i { f = 1 } END { exit !f }' "$AUTO_MERGED_FILE" 2>/dev/null && continue   # merged before: waiting for the tracker to move it
    if [ -n "$merged_now" ]; then auto_reason "$ident" merge "the gate merged $merged_now in this tick; it merges at most one pull request a tick"; continue; fi
    if [ $upkeep = 1 ]; then auto_reason "$ident" merge "a PR upkeep run is active"; continue; fi
    [ -n "$branch" ] || { auto_reason "$ident" merge "the issue has no branch name"; continue; }
    prs=$(cd "$REPO" && bounded "$GH_BIN" pr list --head "$branch" --state open --json number,headRefOid,headRefName,baseRefName,isDraft,isCrossRepository,mergeable,reviewDecision,latestReviews,reviews,comments,statusCheckRollup,files,changedFiles,additions,deletions 2>/dev/null) \
      || { auto_reason "$ident" merge "gh could not list the pull requests"; continue; }
    n=$(jq 'length' <<< "$prs" 2>/dev/null) || n=0
    if [ "${n:-0}" = 0 ]; then auto_reason "$ident" merge "no open pull request on $branch"; continue; fi
    if [ "$n" -gt 1 ]; then auto_reason "$ident" merge "more than one open pull request on $branch"; continue; fi
    res=$(jq -r --arg bot "$BOT" --arg prefix "$BRANCH_PREFIX" --arg base "$DEFAULT_BRANCH" --arg ci "$CI_CHECK" --argjson rdy "$rdy" --argjson auto "$auto" \
      --argjson maxlines "$AM_MAX_LINES" --argjson prot "$prot" "$AUTO_JQ_COMMON $AUTO_PR_JQ" <<< "$prs" 2>/dev/null) || { auto_reason "$ident" merge "could not read the pull request"; continue; }
    IFS="$US" read -r num head ra rb rl rn rbr <<< "$res"
    if [ -n "$ra" ]; then auto_reason "$ident" merge "#$num: $ra"; continue; fi
    if [ $fetched = 0 ]; then
      fetched=1
      bounded git -C "$REPO" fetch -q origin 2>/dev/null || { auto_reason "$ident" merge "git fetch failed"; fetched=2; continue; }
    elif [ $fetched = 2 ]; then auto_reason "$ident" merge "git fetch failed"; continue; fi
    if ! auto_head_ok "$checked" "$head"; then auto_reason "$ident" merge "#$num: $AUTO_WHY"; continue; fi
    if [ -n "$rb" ]; then auto_reason "$ident" merge "#$num: $rb"; continue; fi
    if ! auto_skip_check "$head"; then auto_reason "$ident" merge "#$num: $AUTO_WHY"; continue; fi
    if [ "$auto" != 1 ] && [ -n "$limit" ]; then auto_reason "$ident" merge "$limit"; continue; fi
    if [ -n "$rl" ]; then auto_reason "$ident" merge "#$num: $rl"; continue; fi
    sha7=${head:0:7}
    if [ $DRY_RUN = 1 ]; then say "$ident: would merge #$num ($AM_METHOD) at $sha7"; break; fi
    refused=$(awk -v k="$ident $head" '$0 == k { print "no reason was recorded"; exit } index($0, k " ") == 1 { print substr($0, length(k) + 2); exit }' "$AUTO_REFUSED_FILE" 2>/dev/null)
    if [ -n "$refused" ]; then auto_reason "$ident" merge "GitHub refused the merge of #$num at $sha7: $refused"; continue; fi
    out=$(cd "$REPO" && bounded "$GH_BIN" pr merge "$num" "--$AM_METHOD" --match-head-commit "$head" 2>&1); rc=$?
    if [ $rc = 0 ]; then
      printf '%s %s\n' "$ident" "$head" >> "$AUTO_MERGED_FILE"
      merged_now=$ident
      auto_note "$uuid" "$cid" "$BOT **Merged automatically** by the gate (automation.merge): #$num at \`$sha7\` ($AM_METHOD), the commit the run checked; \`$CI_CHECK\` passed on it." \
        || log_write_error "$ident:merge-comment" "$ident: merged, but the comment failed"
      log "$ident: merged #$num ($AM_METHOD) at $sha7"
      notify "$ident merged automatically ($sha7)"
    else
      why=$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200)
      why=${why:-no reason given}
      printf '%s %s %s\n' "$ident" "$head" "$why" >> "$AUTO_REFUSED_FILE"
      log "$ident: GitHub refused to merge #$num at $sha7: $why"
      auto_reason "$ident" merge "GitHub refused the merge of #$num at $sha7: $why"
    fi
    continue   # at most one pull request per project per tick; the rest are noted as waiting
  done < <(jq -r --argjson now "$NOW" --arg bot "$BOT" --arg w "$L_WATCHER" --arg nh "$L_NEEDS_HUMAN" --arg aq "$L_AQ" --arg agp "$L_AGENT" --arg ready "$ST_READY" \
    --arg aml "$L_AM" --arg naml "$L_NAM" --argjson enabled "$AM_ON" --argjson sizes "$AM_SIZES" --argjson wait "$AM_WAIT" "$AUTO_JQ_COMMON $AUTO_READY_JQ" <<< "$resp" 2>/dev/null)
}
automation_run() {
  AUTO_REASONS=""; AUTO_KINDS=""
  auto_pickup
  auto_merge
  auto_flush
}
automation_run

# 2b. Orphaned claims: In Progress / In Review with `watcher`, a claim comment
#     older than 10 minutes, no open PR on the Linear branch, and (we got past the lock
#     check) no run alive. Parked with the Linear API, git and gh only: no Claude, no sweep.
NOPR_IDS=" "
DEAD_IDS=""   # claims the gate found dead (no live run, no PR, past the grace period); the sweep must not count them
RESCUE_SCRIPT_TMP=""
removable_label_ids() {  # JSON array of ids of `watcher` and every agent:* label in a re-read issue
  jq -c --arg w "$L_WATCHER" --arg ap "$L_AGENT" '[.data.issue.labels.nodes[]? | select(.name == $w or (.name | startswith($ap))) | .id]' <<< "$1"
}
# Failed park writes are counted per issue (park-failures: <id> <count> <last attempt> <notified>). After
# PARK_MAX_ATTEMPTS the gate stops for PARK_PAUSE_SECONDS, notifies once and lists the issue in park-stuck,
# which the board shows under Needs action. A success clears the record.
PARK_FILE="$STATE_DIR/park-failures"; PARK_STUCK_FILE="$STATE_DIR/park-stuck"
PF_COUNT=0; PF_LAST=0; PF_NOTIFIED=0
park_state_get() {  # park_state_get <identifier>: sets PF_COUNT PF_LAST PF_NOTIFIED
  local rec
  rec=$(awk -v n="$1" '$1 == n' "$PARK_FILE" 2>/dev/null | tail -n 1)
  PF_COUNT=0; PF_LAST=0; PF_NOTIFIED=0
  [ -n "$rec" ] && read -r _ PF_COUNT PF_LAST PF_NOTIFIED <<< "$rec"
  [[ "$PF_COUNT" =~ ^[0-9]+$ ]] || PF_COUNT=0; [[ "$PF_LAST" =~ ^[0-9]+$ ]] || PF_LAST=0; [[ "$PF_NOTIFIED" =~ ^[0-9]+$ ]] || PF_NOTIFIED=0
}
park_state_put() {  # park_state_put <identifier> <count|-> <last> <notified>: "-" removes the record
  { grep -v -- "^$1 " "$PARK_FILE" 2>/dev/null; [ "$2" = - ] || printf '%s %s %s %s\n' "$1" "$2" "$3" "$4"; } > "$PARK_FILE.tmp" 2>/dev/null \
    && mv "$PARK_FILE.tmp" "$PARK_FILE"
  awk -v m="$PARK_MAX_ATTEMPTS" '$2 >= m { print $1 }' "$PARK_FILE" > "$PARK_STUCK_FILE.tmp" 2>/dev/null && mv "$PARK_STUCK_FILE.tmp" "$PARK_STUCK_FILE"
}
park_failed() {  # park_failed <identifier> <what failed>: count the failure; at the limit, notify once
  park_state_get "$1"
  PF_COUNT=$((PF_COUNT + 1))
  log "error: orphan $1: $2 [$WRITE_ERR]; left as is (attempt $PF_COUNT of $PARK_MAX_ATTEMPTS)"
  if [ "$PF_COUNT" -ge "$PARK_MAX_ATTEMPTS" ]; then
    if [ "$PF_NOTIFIED" = 0 ]; then
      notify "$1: the gate could not park or release the claim ($PARK_MAX_ATTEMPTS tries); see gate.log"
      PF_NOTIFIED=1
    fi
    log "orphan $1: stopping park attempts for $((PARK_PAUSE_SECONDS / 60)) min; shown under $ST_NEEDS on the board"
  fi
  park_state_put "$1" "$PF_COUNT" "$NOW" "$PF_NOTIFIED"
}
release_issue() {  # release_issue <identifier> <issue uuid> <re-read json> <branch> <run id> <rescue result>: limit death, back to Ready to implement
  local id=$1 uuid=$2 reread=$3 branch=$4 runid=$5 rescue_out=$6 rid req
  rid=$(linear "$(state_query "$ST_RTI")" | jq -r '.data.workflowStates.nodes[0].id // empty' 2>/dev/null)
  if [ -z "$rid" ]; then WRITE_ERR="state $ST_RTI not found"; park_failed "$id" "couldn't release the claim"; return 0; fi
  req=$(jq -nc --arg id "$uuid" --arg state "$rid" --argjson label "$(removable_label_ids "$reread")" \
    '{query:"mutation($id:String!,$input:IssueUpdateInput!){ issueUpdate(id:$id,input:$input){ success } }",variables:{id:$id,input:{stateId:$state,removedLabelIds:$label}}}')
  if ! linear_write "$req" '.data.issueUpdate.success'; then park_failed "$id" "Linear update failed (release after a usage limit)"; return 0; fi
  park_state_put "$id" - 0 0
  if [ -n "${AUTH_RELEASE:-}" ]; then
    issue_comment "$uuid" "$BOT **Released after a failed Claude login:** watcher run $runid could not sign in and stopped. The claim is removed and the issue is back in $ST_RTI; the watcher retries it once the login works again (\`claude auth login\`). Branch: $branch. Rescued: $rescue_out." \
      || log_write_error "$id:release-comment" "orphan $id: released, but the comment failed"
    log "released claim on $id after a failed Claude login (run $runid): back to $ST_RTI"
    return 0
  fi
  issue_comment "$uuid" "$BOT **Released after a usage limit:** watcher run $runid hit a Claude usage limit and stopped. The claim is removed and the issue is back in $ST_RTI; the watcher retries it after the back-off. Branch: $branch. Rescued: $rescue_out." \
    || log_write_error "$id:release-comment" "orphan $id: released, but the comment failed"
  log "released claim on $id after a usage limit (run $runid): back to $ST_RTI"
}
park_issue() {  # park_issue <identifier> <branch> <run id>
  local id=$1 branch=$2 runid=$3 req id_log cause_log cause rescue_out rescue_rc tail_text reread uuid state labels body watcher_id
  if [ $DRY_RUN = 1 ]; then
    echo "would park orphaned claim $id (branch $branch, run $runid): rescue worktree, remove $L_WATCHER, $ST_NEEDS, assign $OWNER, comment"
    return 0
  fi
  park_state_get "$id"
  if [ "$PF_COUNT" -ge "$PARK_MAX_ATTEMPTS" ] && [ $((NOW - PF_LAST)) -lt "$PARK_PAUSE_SECONDS" ]; then return 0; fi
  id_log=""  # the log found by this claim's run ID; only it can show a limit death
  [ -n "$runid" ] && id_log=$(grep -l -- "$runid" "$LOG_DIR"/run-*.log 2>/dev/null | tail -n 1)
  cause_log=${id_log:-$LAST_LOG}  # the last log is still fine for the comment's tail
  cause="The run stopped without opening a PR."
  if [ -n "$id_log" ] && auth_hit "$id_log"; then
    cause="The run could not sign in to Claude (the login expired)."
  elif [ -n "$id_log" ] && limit_hit "$id_log"; then
    cause="The run hit a Claude usage limit (spend, usage or rate limit) and stopped at once."
  fi
  if [ -n "$cause_log" ] && [[ "$(tail -n 1 "$cause_log")" == killed:\ * ]]; then
    cause="The gate killed the run: $(tail -n 1 "$cause_log")."
  fi
  tail_text=""
  [ -n "$cause_log" ] && tail_text=$(tail -n 5 "$cause_log" | cut -c1-200)

  # Rescue first; a failure goes in the comment.
  if [ -z "$runid" ]; then
    rescue_out="run ID not found, rescue skipped"
    runid="(unknown)"
  elif [ -n "$RESCUE_SCRIPT_ENV" ]; then
    RESCUE_SCRIPT_TMP=$RESCUE_SCRIPT_ENV
  elif [ -z "$RESCUE_SCRIPT_TMP" ]; then
    RESCUE_SCRIPT_TMP="$STATE_DIR/rescue-worktree.sh"
    engine_show scripts/rescue-worktree.sh > "$RESCUE_SCRIPT_TMP" || RESCUE_SCRIPT_TMP=""
  fi
  if [ -n "${rescue_out:-}" ]; then :
  elif [ -z "$RESCUE_SCRIPT_TMP" ]; then
    rescue_out="rescue FAILED: couldn't read scripts/rescue-worktree.sh from origin/$ENGINE_BRANCH of $ENGINE_REPO"
  else
    rescue_out=$(cd "$REPO" && FACTORY_DEFAULT_BRANCH="$DEFAULT_BRANCH" bash "$RESCUE_SCRIPT_TMP" "$branch" "$runid" 2>&1); rescue_rc=$?
    [ $rescue_rc = 0 ] || rescue_out="rescue FAILED (exit $rescue_rc): ${rescue_out:0:300}"
  fi
  rescue_out=$(printf '%s' "$rescue_out" | tr '\n' ' ' | cut -c1-400)

  # Re-read before each write; leave the issue alone if Alex changed it since the check.
  reread=$(linear "$(jq -nc --arg id "$id" '{query:"query($id:String!){ issue(id:$id){ id state{name} labels{nodes{id name}} } }",variables:{id:$id}}')") || { log "orphan $id: re-read failed; left alone"; return 0; }
  state=$(jq -r '.data.issue.state.name // empty' <<< "$reread")
  uuid=$(jq -r '.data.issue.id // empty' <<< "$reread")
  labels=$(jq -r '[.data.issue.labels.nodes[].name] | join(",")' <<< "$reread" 2>/dev/null)
  if [ -z "$uuid" ] || { [ "$state" != "$ST_PROG" ] && [ "$state" != "$ST_REVIEW" ]; } || [[ ",$labels," != *,"$L_WATCHER",* ]]; then
    log "orphan $id: state or labels changed since the check ($state / $labels); left alone"; return 0
  fi
  # A usage-limit death is not a human problem: release the claim, no assignee, the back-off covers the retry.
  if [ -n "$id_log" ] && { limit_hit "$id_log" || auth_hit "$id_log"; }; then
    if auth_hit "$id_log"; then AUTH_RELEASE=1; else AUTH_RELEASE=""; fi
    release_issue "$id" "$uuid" "$reread" "$branch" "$runid" "$rescue_out"; return 0
  fi
  watcher_id=$(removable_label_ids "$reread")  # watcher plus any agent:* role label
  req=$(jq -nc --arg id "$uuid" --arg state "$NEEDS_ACTION_ID" --arg user "$VIEWER_ID" --argjson label "$watcher_id" \
    '{query:"mutation($id:String!,$input:IssueUpdateInput!){ issueUpdate(id:$id,input:$input){ success } }",variables:{id:$id,input:{stateId:$state,assigneeId:$user,removedLabelIds:$label}}}')
  if ! linear_write "$req" '.data.issueUpdate.success'; then park_failed "$id" "Linear update failed"; return 0; fi
  park_state_put "$id" - 0 0

  reread=$(linear "$(jq -nc --arg id "$id" '{query:"query($id:String!){ issue(id:$id){ id state{name} labels{nodes{id name}} } }",variables:{id:$id}}')") || reread=""
  if [ "$(jq -r '.data.issue.state.name // empty' <<< "$reread")" != "$ST_NEEDS" ]; then
    log "orphan $id: state changed after the update; no comment posted"; return 0
  fi
  body=$(printf '%s\n' "$BOT **What you need to do:**" \
    "1. Check the Mac's Claude usage and billing if the cause below is a limit." \
    "2. Move back to $ST_RTI to retry." \
    "" \
    "**Options:** Retry now by moving it back to $ST_RTI (recommended). Or leave it parked until you have looked at the run log." \
    "" \
    "**Why it failed:** $cause Watcher run $runid claimed this issue, then no run was alive and the branch has no open PR. The gate parked it (no Claude involved). Branch: $branch. Rescued: $rescue_out. Last lines of the run log:" \
    '```' "${tail_text:-(no run log found)}" '```')
  if linear "$(jq -nc --arg id "$uuid" --arg body "$body" '{query:"mutation($input:CommentCreateInput!){ commentCreate(input:$input){ success } }",variables:{input:{issueId:$id,body:$body}}}')" \
      | jq -e '.data.commentCreate.success == true' >/dev/null 2>&1; then
    log "parked orphaned claim $id (run $runid, branch $branch): $rescue_out"
    notify "$id parked: claim had no live run or PR"
  else
    log "error: orphan $id: parked, but the comment failed"
  fi
}

unfinish_issue() {  # unfinish_issue <identifier> <PR head sha>: drop `watcher`, say the run ended; the issue stays In Review
  local id=$1 head=${2:-unknown} cm recent reread uuid state wid tail_text body claim_run run_log
  if [ $DRY_RUN = 1 ]; then echo "would end the stale watcher claim on $id ($ST_REVIEW, open PR, no live run)"; return 0; fi
  cm=$(linear "$(jq -nc --arg id "$id" '{query:"query($id:String!){ issue(id:$id){ comments(last: 30) { nodes { body createdAt } } } }",variables:{id:$id}}')") || { log "unfinished $id: comments query failed; will retry next check"; return 0; }
  # The run holding the claim: the run ID in the latest claim comment. A log of this gate that names it
  # means the gate started the run; no gate run is live here, so it has ended and needs no grace period.
  claim_run=$(jq -r --arg claimed "$BOT $CLAIM_TEXT" '
    ([.data.issue.comments.nodes[]? | select(.body | startswith($claimed))] | sort_by(.createdAt) | last) as $c
    | (($c.body // "") | capture("(?<r>w-[0-9]{8}-[0-9]{4}-[0-9a-f]{4})") | .r) // ""' <<< "$cm" 2>/dev/null)
  run_log=""
  [ -n "$claim_run" ] && run_log=$(grep -l -- "$claim_run" "$LOG_DIR"/run-*.log 2>/dev/null | head -n 1)  # the earliest: later runs read the claim comment and name the ID too
  if [ -z "$run_log" ]; then
    # A hand-run or cloud run holds no gate lock: act only when its latest 🤖 comment is past the grace period.
    # Only comments naming the claim's run ID count; with no run ID, any but an upkeep report.
    recent=$(jq -r --argjson now "$NOW" --argjson grace "$ORPHAN_GRACE_SECONDS" --arg b "$BOT" --arg run "$claim_run" --arg up "$BOT Upkeep" '
      ([.data.issue.comments.nodes[]? | select(.body | startswith($b))
         | select(.body | if $run != "" then contains($run) else (startswith($up) | not) end)] | sort_by(.createdAt) | last) as $c
      | if $c == null then "old" elif ($now - ($c.createdAt | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601)) > $grace then "old" else "recent" end' <<< "$cm" 2>/dev/null)
    [ "$recent" = old ] || { log "unfinished $id: latest $BOT comment of the claiming run under the grace period (or unreadable); left alone"; return 0; }
  fi
  reread=$(linear "$(jq -nc --arg id "$id" '{query:"query($id:String!){ issue(id:$id){ id state{name} labels{nodes{id name}} } }",variables:{id:$id}}')") || { log "unfinished $id: re-read failed; will retry next check"; return 0; }
  state=$(jq -r '.data.issue.state.name // empty' <<< "$reread"); uuid=$(jq -r '.data.issue.id // empty' <<< "$reread")
  wid=$(jq -r --arg w "$L_WATCHER" '.data.issue.labels.nodes[]? | select(.name==$w) | .id' <<< "$reread")
  if [ -z "$uuid" ] || [ "$state" != "$ST_REVIEW" ] || [ -z "$wid" ]; then log "unfinished $id: state or labels changed; left alone"; return 0; fi
  tail_text=""
  [ -n "$run_log" ] && tail_text=$(tail -n 3 "$run_log" 2>/dev/null | cut -c1-160 | tr '
' '|')
  body="$BOT **Run ended before finishing:** review and checks may be incomplete (last log lines: ${tail_text:-no run log found})"
  if issue_update "$uuid" '[]' "$(removable_label_ids "$reread")"; then
    issue_comment "$uuid" "$body" || log_write_error "$id:unfinished-comment" "unfinished $id: watcher removed, but the comment failed"
    log "$id: $ST_REVIEW with an open PR but no live run; removed $L_WATCHER (stays $ST_REVIEW)"
    # remember it, so a later tick can start a finish run for what is left.
    { grep -v -- "^$id " "$FINISH_PENDING_FILE" 2>/dev/null; printf '%s %s\n' "$id" "$head"; } > "$FINISH_PENDING_FILE.tmp" \
      && mv "$FINISH_PENDING_FILE.tmp" "$FINISH_PENDING_FILE"
  else log_write_error "$id:remove-watcher" "unfinished $id: couldn't remove watcher"; fi
}

CANDIDATES=$(printf '%s' "$RESPONSE" | jq -r --arg sp "$ST_PROG" --arg sr "$ST_REVIEW" --arg wl "$L_WATCHER" '
  .data.issues.nodes[]
  | . as $i
  | select(($i.state.name == $sp or $i.state.name == $sr)
           and ([$i.labels.nodes[].name] | index($wl)))
  | [$i.identifier, ($i.branchName // ""), $i.state.name]
  | @tsv' 2>/dev/null)

if [ -n "$CANDIDATES" ] && [ $RUN_HELD = 0 ]; then
  META_READY=0
  while IFS=$'\t' read -r cid cbranch cstate; do
    [ -n "$cbranch" ] || continue
    # gh needs the repo: launchd's cwd isn't the checkout.
    prs=$(cd "$REPO" && bounded "$GH_BIN" pr list --head "$cbranch" --state open --json number,headRefOid,isCrossRepository 2>/dev/null) || { log "orphan check $cid: gh failed; skipped"; continue; }
    prs=$(jq -c '[.[]? | select(.isCrossRepository != true)]' <<< "$prs" 2>/dev/null) || { log "orphan check $cid: bad gh output; skipped"; continue; }  # a fork's PR is not this issue's PR (rule 13)
    if [ "$(jq 'length' <<< "$prs" 2>/dev/null)" != 0 ]; then
      # Open PR. In Review + watcher with no live run: the agent died before finishing.
      if [ "$cstate" = "$ST_REVIEW" ]; then NOPR_IDS="$NOPR_IDS$cid "; unfinish_issue "$cid" "$(jq -r '.[0].headRefOid // "unknown"' <<< "$prs" 2>/dev/null)"; fi
      continue
    fi
    # Comments only for orphan candidates, so the main query stays small.
    cm=$(linear "$(jq -nc --arg id "$cid" '{query:"query($id:String!){ issue(id:$id){ comments(last: 30) { nodes { body createdAt } } } }",variables:{id:$id}}')") || { log "orphan check $cid: comments query failed; skipped"; continue; }
    claim=$(jq -r --argjson now "$NOW" --argjson grace "$ORPHAN_GRACE_SECONDS" --arg claimed "$BOT $CLAIM_TEXT" '
      ([.data.issue.comments.nodes[]? | select(.body | startswith($claimed))] | sort_by(.createdAt) | last) as $c
      | select($c != null)
      | select($now - ($c.createdAt | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) > $grace)
      | "claim:" + (($c.body | capture("(?<r>w-[0-9]{8}-[0-9]{4}-[0-9a-f]{4})") | .r) // "")' <<< "$cm" 2>/dev/null)
    [ -n "$claim" ] || continue   # no claim comment, or it is under the grace period
    claim=${claim#claim:}
    NOPR_IDS="$NOPR_IDS$cid "; DEAD_IDS="$DEAD_IDS$cid "
    if [ $DRY_RUN = 0 ] && [ $META_READY = 0 ]; then
      META=$(linear "$(meta_query)") || META=""
      VIEWER_ID=$(owner_id "$META")   # the owner (people.owner.name), not the app
      NEEDS_ACTION_ID=$(jq -r '.data.workflowStates.nodes[0].id // empty' <<< "$META" 2>/dev/null)
      if [ -z "$VIEWER_ID" ] || [ -z "$NEEDS_ACTION_ID" ]; then log "error: orphan recovery: couldn't look up the $ST_NEEDS state or find the owner (people.owner.name); skipped"; break; fi
      META_READY=1
    fi
    park_issue "$cid" "$cbranch" "$claim"
  done <<< "$CANDIDATES"
fi

if [ $RUN_HELD = 1 ]; then
  queue_ready held
  exit 0
fi
if [ $BACKING_OFF = 1 ]; then
  queue_ready backoff
  if [ "$BACKOFF_KIND" = login ]; then say "the Claude login has expired (run 'claude auth login'); no run started"
  elif [ "$BACKOFF_KIND" = failures ]; then say "paused after repeated failed runs until $(fmt_epoch "$BACKOFF_UNTIL" '+%H:%M'); no run started"
  else say "backing off after a usage limit until $(fmt_epoch "$BACKOFF_UNTIL" '+%H:%M'); no run started"; fi
  exit 0
fi

# Work = Ready issues without needs-human whose blockers are all completed/canceled,
#      + In Progress / In Review issues with the watcher label not updated for 3 hours
#   (except orphans the gate handles itself above: no PR).
WORK_ORD=$(printf '%s' "$RESPONSE" | jq -c --argjson now "$NOW" --argjson stale "$STALE_CLAIM_SECONDS" --arg nopr "$NOPR_IDS" --arg srti "$ST_RTI" --arg sp "$ST_PROG" --arg sr "$ST_REVIEW" --arg nh "$L_NEEDS_HUMAN" --arg wl "$L_WATCHER" '
  .data.issues.nodes[]
  | . as $i
  | ([$i.labels.nodes[].name]) as $labels
  | ($i.updatedAt | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) as $updated
  | select(
      ($i.state.name == $srti
        and ($labels | index($nh) | not)
        and ([$i.inverseRelations.nodes[]
              | select(.type == "blocks")
              | select(.issue.state.type != "completed" and .issue.state.type != "canceled")] | length == 0))
      or
      (($i.state.name == $sp or $i.state.name == $sr)
        and ($labels | index($wl))
        and ($nopr | contains(" \($i.identifier) ") | not)
        and ($now - $updated > $stale))
    )
  | {line: "\($i.identifier) \($i.updatedAt)",
     key: [(if $i.state.name == $srti then 0 else 1 end),
           (($i.priority // 0) | if . == 0 then 5 else . end),
           ($i.createdAt // ""),
           ($i.identifier | sub("^.*-"; "") | tonumber? // 0)]}
  ' | jq -rs 'sort_by(.key) | .[].line')
# Pick order: Ready issues by priority (urgent first, no priority last), then oldest created, then lowest number;
# stale claims after them. WORK is the same set as text, sorted, for the launch fingerprint.
WORK=$(printf '%s\n' "$WORK_ORD" | sed '/^$/d' | sort)



# 3. Pick the mode. A sweep (Linear work) always wins over PR upkeep.
#    Sweep fingerprint: don't relaunch for the same set of issues more than hourly.
MODE=""
if [ -n "$WORK" ]; then
  FP=$(printf '%s' "$WORK" | shasum -a 256 | cut -d' ' -f1)
  last_fp=""; last_time=0
  [ -f "$FINGERPRINT_FILE" ] && { read -r last_fp last_time < "$FINGERPRINT_FILE" || true; }
  if [ "$last_fp" = "$FP" ] && [ $((NOW - ${last_time:-0})) -lt $RELAUNCH_SAME_SECONDS ]; then
    say "same work as the last launch < 1h ago; waiting:"; say "$WORK"
  else
    MODE=sweep
    ISSUES=$(printf '%s\n' "$WORK_ORD" | sed '/^$/d' | cut -d' ' -f1 | tr '\n' ' ')
    PROMPT_FILE=$PROMPT_SWEEP
    LAUNCH_DESC="watcher run for: $ISSUES"
  fi
fi

# Finish run: an issue a dead run left In Review (unfinish_issue remembered it). Starts one
# headless run that does only what is left of implement-issue.md. At most 2 attempts per issue and PR
# head; after that the issue goes to Needs action. Only In Review issues without `watcher` qualify, so a
# Ready issue is never picked. Priority: sweep, finish, upkeep.
finish_give_up() {  # finish_give_up <identifier> <uuid> <head>
  local id=$1 uuid=$2 head=$3 meta viewer na body req
  meta=$(linear "$(meta_query)") || meta=""
  viewer=$(owner_id "$meta"); na=$(jq -r '.data.workflowStates.nodes[0].id // empty' <<< "$meta" 2>/dev/null)
  if [ -z "$viewer" ] || [ -z "$na" ]; then log "error: finish $id: couldn't look up $ST_NEEDS or find the owner; left alone"; return 1; fi
  req=$(jq -nc --arg id "$uuid" --arg s "$na" --arg u "$viewer" \
    '{query:"mutation($id:String!,$input:IssueUpdateInput!){ issueUpdate(id:$id,input:$input){ success } }",variables:{id:$id,input:{stateId:$s,assigneeId:$u}}}')
  if linear_write "$req" '.data.issueUpdate.success'; then
    body=$(printf '%s\n' "$BOT **What you need to do:**" \
      "1. Open the PR for $id and see what is left: reviewer pass, verifier pass (UI), \`$CI_CHECK\` on the head commit, the Session note comment." \
      "2. Finish it by hand, or move back to $ST_RTI to re-run it from the start." \
      "" \
      "**Options:** Finish by hand and move it to $ST_READY (recommended if the PR looks complete). Or move it back to $ST_RTI." \
      "" \
      "**Why it failed:** $MAX_FINISH_ATTEMPTS finish runs for PR head ${head:0:7} ended before the issue reached $ST_READY. The gate stopped retrying (no Claude involved).")
    issue_comment "$uuid" "$body" || log_write_error "$id:finish-giveup-comment" "$id: moved to $ST_NEEDS, but the comment failed"
    log "$id: $MAX_FINISH_ATTEMPTS finish attempts used for head ${head:0:7}; moved to $ST_NEEDS"
    notify "$id parked: finish runs did not complete it"
  else log_write_error "$id:finish-giveup" "$id: couldn't move to $ST_NEEDS"; fi
}
FINISH_ID=""; FINISH_RECORD=""
if [ -z "$MODE" ] && [ -s "$FINISH_PENDING_FILE" ]; then
  while read -r fid fhead; do
    [ -n "$fid" ] || continue
    fstate=$(printf '%s' "$RESPONSE" | jq -r --arg id "$fid" --arg wl "$L_WATCHER" '.data.issues.nodes[] | select(.identifier == $id)
      | "\(.state.name)\t\(.id // "-")\t\(if ([.labels.nodes[].name] | index($wl)) then "claimed" else "free" end)"' 2>/dev/null | head -n 1)
    IFS=$'\t' read -r fs fuuid fclaim <<< "$fstate"
    if [ "${fs:-}" != "$ST_REVIEW" ]; then   # moved on (Ready, Done, Spec, ...): forget it
      [ $DRY_RUN = 0 ] && { grep -v -- "^$fid " "$FINISH_PENDING_FILE" > "$FINISH_PENDING_FILE.tmp"; mv "$FINISH_PENDING_FILE.tmp" "$FINISH_PENDING_FILE"; }
      continue
    fi
    [ "${fclaim:-}" = free ] || continue      # a run holds it again (or the gate has not cleaned up yet)
    rec=$(awk -v n="$fid" '$1 == n' "$FINISH_STATE_FILE" 2>/dev/null | tail -1)
    rhead=""; rcount=0
    [ -n "$rec" ] && read -r _ rhead rcount <<< "$rec"
    count=1
    if [ "$rhead" = "$fhead" ]; then
      if [ "${rcount:-0}" -ge $MAX_FINISH_ATTEMPTS ]; then
        if [ $DRY_RUN = 1 ]; then say "$fid: $MAX_FINISH_ATTEMPTS finish attempts used for this head; would move to $ST_NEEDS"
        else
          finish_give_up "$fid" "$fuuid" "$fhead"
          grep -v -- "^$fid " "$FINISH_PENDING_FILE" > "$FINISH_PENDING_FILE.tmp"; mv "$FINISH_PENDING_FILE.tmp" "$FINISH_PENDING_FILE"
        fi
        continue
      fi
      count=$(( ${rcount:-0} + 1 ))
    fi
    FINISH_ID=$fid; FINISH_RECORD="$fid $fhead $count"
    break
  done < "$FINISH_PENDING_FILE"
  if [ -n "$FINISH_ID" ]; then
    MODE=finish
    ISSUES="$FINISH_ID "
    PROMPT_FILE=$PROMPT_FINISH
    LAUNCH_DESC="finish run for: $FINISH_ID"
  fi
fi

# PR upkeep: open, non-draft PRs on the project's branch prefix that are BEHIND or DIRTY
# or have a failed check. Token-free: gh only. UNKNOWN merge state means "check again
# next run". A launch is recorded as "started" and only the run's own clean exit marks it "done" (BUL-16): a run that was
# killed, died, or slept through (its record still says "started") is relaunched for the same pair, within the attempt cap.
# <PREFIX>_FAKE_PRS=<file> replaces gh and <PREFIX>_FAKE_BASE_SHA
# the base lookup (tests only).
UPKEEP_STATE_FILE="$STATE_DIR/upkeep-state"   # lines: <pr> <head sha> <base sha> <attempts at this head> <started|done>; no fifth field = an old record, taken as done
if [ -z "$MODE" ]; then
  if [ -n "$FAKE_PRS" ]; then
    PRS=$(cat "$FAKE_PRS")
  else
    PRS=$(cd "$REPO" 2>/dev/null && bounded "${GH_BIN:-gh}" pr list --state open --limit "$PAGE_SIZE" \
      --json number,headRefName,headRefOid,isDraft,isCrossRepository,mergeStateStatus,statusCheckRollup 2>&1) || {
      log "error: gh pr list failed: ${PRS:0:200}"; PRS="[]"; }
  fi
  CANDIDATES=$(printf '%s' "$PRS" | jq -r --arg bp "$BRANCH_PREFIX" --argjson failed "$CI_FAILED" '
    .[]
    | select(.isDraft | not)
    | select(.isCrossRepository != true)   # a fork PR is outside text: never starts a run (BUL-64)
    | select(.headRefName | startswith($bp))
    | select(
        .mergeStateStatus == "BEHIND" or .mergeStateStatus == "DIRTY"
        or ([(.statusCheckRollup // [])[]
             | select((.conclusion // "") as $c | (.state // "") as $s
                      | ($c | IN($failed[])) or ($s | IN("FAILURE", "ERROR")))]
            | length > 0))
    | "\(.number) \(.headRefOid)"' 2>/dev/null | sort -n)
  if [ -n "$CANDIDATES" ]; then
    if [ -n "$FAKE_BASE_SHA" ]; then
      BASE_SHA=$FAKE_BASE_SHA
    else
      BASE_SHA=$(bounded git -C "$REPO" ls-remote origin refs/heads/$DEFAULT_BRANCH 2>/dev/null | cut -f1)
    fi
    PICKED=""; PICKED_RECORDS=""; n=0
    # An issue that is claimed (`watcher` on) or waiting for a finish run comes first: no upkeep for its PR.
    HELD_BRANCHES=$(printf '%s' "$RESPONSE" | jq -r --arg wl "$L_WATCHER" --arg pend " $(cut -d' ' -f1 "$FINISH_PENDING_FILE" 2>/dev/null | tr '\n' ' ')" '
      .data.issues.nodes[]? | . as $i | select(($i.branchName // "") != "")
      | select(([$i.labels.nodes[].name] | index($wl)) or ($pend | contains(" \($i.identifier) ")))
      | $i.branchName' 2>/dev/null)
    HELD_IDS=$(cut -d' ' -f1 "$FINISH_PENDING_FILE" 2>/dev/null | tr 'A-Z' 'a-z')
    if [ -z "$BASE_SHA" ]; then
      log "error: couldn't read origin/$DEFAULT_BRANCH for PR upkeep; will retry next check"
    else
      while read -r num head; do
        [ -n "$num" ] || continue
        br=$(printf '%s' "$PRS" | jq -r --argjson n "$num" '.[] | select(.number == $n) | .headRefName' 2>/dev/null | head -n 1)
        held=0
        if [ -n "$br" ] && printf '%s\n' "$HELD_BRANCHES" | grep -qxF -- "$br"; then held=1; fi
        for hid in $HELD_IDS; do   # a pending issue the tracker reply did not list: match its key in the branch name
          case "$(printf '%s' "$br" | tr 'A-Z' 'a-z')" in */"$hid"-*|*/"$hid") held=1 ;; esac
        done
        if [ $held = 1 ]; then say "PR #$num: its issue is claimed or waiting for a finish run; no upkeep"; continue; fi
        rec=$(awk -v n="$num" '$1 == n' "$UPKEEP_STATE_FILE" 2>/dev/null | tail -1)
        rhead=""; rbase=""; rcount=0; rout=""
        [ -n "$rec" ] && read -r _ rhead rbase rcount rout <<< "$rec"
        count=1
        if [ "$rhead" = "$head" ]; then
          if [ "$rbase" = "$BASE_SHA" ] && [ "$rout" != started ]; then say "PR #$num: already tried this head and main; waiting"; continue; fi
          if [ "${rcount:-0}" -ge $MAX_UPKEEP_ATTEMPTS ]; then
            say "PR #$num: $MAX_UPKEEP_ATTEMPTS upkeep attempts used for this head; left to $OWNER"; continue
          fi
          count=$(( ${rcount:-0} + 1 ))
        fi
        [ $n -ge $MAX_UPKEEP_PRS ] && break
        n=$((n + 1))
        PICKED="$PICKED#$num "
        PICKED_RECORDS="$PICKED_RECORDS$num $head $BASE_SHA $count started"$'\n'
      done <<< "$CANDIDATES"
    fi
    if [ -n "$PICKED" ]; then
      MODE=upkeep
      PROMPT_FILE=$PROMPT_UPKEEP
      LAUNCH_DESC="PR upkeep run for: $PICKED"
    fi
  fi
fi

if [ -z "$MODE" ]; then
  [ -z "$WORK" ] && say "no watcher work"
  exit 0  # the common case: silent, no tokens
fi

[ $CONFIG_OK = 1 ] || exit 0   # no usable factory config; already logged this tick
# Resolve the models first: a run is never started with a half-resolved model.
resolve_run_models || exit 0

if [ $DRY_RUN = 1 ]; then
  echo "would start a $LAUNCH_DESC (--model $RUN_MODEL${RUN_EFFORT:+ --effort $RUN_EFFORT})"
  exit 0
fi

# 4. Start one headless watcher run.
mkdir "$LOCK_DIR" 2>/dev/null || exit 0  # lost a race with another gate
printf '%s\t%s\t%s\n' "$$" "$NOW" "$(proc_start $$)" > "$LOCK_DIR/info"  # hold the lock while setting up

# Time cap by total work: the per-issue caps (S 45, M 90, L 150; no size = 150) of all
# the run's issues added up, at most 240 min. Upkeep = 150 min. RUN_SIZE is the largest size label.
RUN_SIZE=""; CAP_MIN=$DEFAULT_CAP_MINUTES
if [ "$MODE" = sweep ] || [ "$MODE" = finish ]; then
  SIZES=$(printf '%s' "$RESPONSE" | jq -r --arg ids "$ISSUES" '
    .data.issues.nodes[] | select(.identifier as $i | ($ids | split(" ") | index($i)))
    | ([.labels.nodes[].name | ascii_upcase | select(test("^(SIZE[: /]+)?[SML]$")) | .[-1:]] | unique
       | if index("L") then "L" elif index("M") then "M" elif index("S") then "S" else "?" end)' 2>/dev/null)
  if [ -n "$SIZES" ]; then
    CAP_MIN=0
    while read -r sz; do
      case "$sz" in S) CAP_MIN=$((CAP_MIN + CAP_S));; M) CAP_MIN=$((CAP_MIN + CAP_M));; L) CAP_MIN=$((CAP_MIN + CAP_L));; *) CAP_MIN=$((CAP_MIN + DEFAULT_CAP_MINUTES));; esac
    done <<< "$SIZES"
    [ $CAP_MIN -gt $MAX_CAP_MINUTES ] && CAP_MIN=$MAX_CAP_MINUTES
    if grep -qx L <<< "$SIZES"; then RUN_SIZE=L; elif grep -qx M <<< "$SIZES"; then RUN_SIZE=M; elif grep -qx S <<< "$SIZES"; then RUN_SIZE=S; fi
  fi
fi
[ -n "$RUN_SIZE" ] || RUN_SIZE=unknown
[ "$MODE" = upkeep ] && { RUN_SIZE=upkeep; CAP_MIN=$UPKEEP_CAP_MINUTES; }

GIT_NET=(-c http.lowSpeedLimit=1000 -c "http.lowSpeedTime=$GIT_NET_LOW_SPEED_SECONDS")
# The low-speed settings only catch a transfer that crawls; a hard time limit also catches one that never starts or
# stalls with data trickling. Generous (a first fetch can be large): ten low-speed windows, at least 5 minutes.
if [ -z "${GIT_FETCH_HARD_SECONDS:-}" ]; then
  GIT_FETCH_HARD_SECONDS=$((GIT_NET_LOW_SPEED_SECONDS * 10)); [ "$GIT_FETCH_HARD_SECONDS" -ge 300 ] || GIT_FETCH_HARD_SECONDS=300
fi
if ! NET_TIMEOUT=$GIT_FETCH_HARD_SECONDS bounded git -C "$REPO" "${GIT_NET[@]}" fetch -q origin 2>>"$GATE_LOG"; then
  log "error: git fetch failed or timed out after ${GIT_FETCH_HARD_SECONDS}s; will retry next check"; rm -rf "$LOCK_DIR"; exit 0
fi
# A separate engine clone is only read (origin/$ENGINE_BRANCH); fetch it so the runs get current templates and scripts.
# If that fails the last fetched state is used; the gate logs it and carries on.
if [ "$ENGINE_REPO" != "$REPO" ] && [ $ENGINE_RELEASE = 0 ] && ! NET_TIMEOUT=$GIT_FETCH_HARD_SECONDS bounded git -C "$ENGINE_REPO" "${GIT_NET[@]}" fetch -q origin 2>>"$GATE_LOG"; then
  log "warning: git fetch in the engine clone $ENGINE_REPO failed; using what it last fetched"
fi

# Claude Code loads settings and hooks (the push guard) from the checkout's working
# tree, so keep its main current. Only fast-forward a clean checkout on main;
# never reset, stash or switch branches. A failure is logged and the run still starts.
branch=$(git -C "$REPO" symbolic-ref -q --short HEAD 2>/dev/null)
if [ "$branch" != "$DEFAULT_BRANCH" ]; then
  log "checkout is on ${branch:-a detached HEAD}, not $DEFAULT_BRANCH; left as is"
elif [ -n "$(git -C "$REPO" status --porcelain --untracked-files=no 2>&1)" ]; then
  log "checkout $DEFAULT_BRANCH has uncommitted changes; left as is"
elif [ "$(git -C "$REPO" rev-parse HEAD)" != "$(git -C "$REPO" rev-parse origin/$DEFAULT_BRANCH 2>/dev/null)" ]; then
  if git -C "$REPO" merge -q --ff-only origin/$DEFAULT_BRANCH >/dev/null 2>>"$GATE_LOG"; then
    log "fast-forwarded checkout $DEFAULT_BRANCH to origin/$DEFAULT_BRANCH ($(git -C "$REPO" rev-parse --short HEAD))"
  else
    log "error: couldn't fast-forward checkout $DEFAULT_BRANCH to origin/$DEFAULT_BRANCH; left as is"
  fi
fi

resolve_run_models || { rm -rf "$LOCK_DIR"; exit 0; }   # the fetch may have brought a new factory-models.yaml

# Named by the second (run-YYYYMMDD-HHMMSS[-tag].log); a name already taken moves on to the next free second.
_run_ts=$(date '+%s')
_run_name() { date -r "$1" '+%Y%m%d-%H%M%S' 2>/dev/null || date -d "@$1" '+%Y%m%d-%H%M%S'; }
_run_stamp=$(_run_name "$_run_ts")
while [ -e "$LOG_DIR/run-$_run_stamp${LOG_TAG:+-$LOG_TAG}.log" ]; do _run_ts=$((_run_ts + 1)); _run_stamp=$(_run_name "$_run_ts"); done
RUN_LOG="$LOG_DIR/run-$_run_stamp${LOG_TAG:+-$LOG_TAG}.log"
# Render every template for this run. The run reads the rendered procedures from $PROC_DIR; its task prompt is
# the rendered one. A failed render starts no run (render_run_files logged why and notified).
RUN_ID_GATE=$(basename "$RUN_LOG" .log | sed 's/^run-//')
PROC_DIR="${RUN_LOG%.log}.procedures"
render_run_files || { rm -rf "$LOCK_DIR"; exit 0; }
[ "$MODE" = sweep ] && printf '%s\n' $ISSUES > "$PROC_DIR/pick-order.txt"
[ -n "$DEAD_IDS" ] && printf '%s\n' $DEAD_IDS > "$PROC_DIR/dead-claims.txt"
PROMPT=$(cat "$PROC_DIR/${PROMPT_FILE#"$TPL_DIR"/}" 2>/dev/null)
if [ -z "$PROMPT" ]; then
  log "error: couldn't read the rendered ${PROMPT_FILE#"$TPL_DIR"/} (origin/$DEFAULT_BRANCH:$PROMPT_FILE)"; rm -rf "$LOCK_DIR" "$PROC_DIR"; exit 0
fi

printf '%s\t%s\n' "$CAP_MIN" "$RUN_SIZE" > "$LOCK_DIR/cap"
printf '%s\n' "$RUN_LOG" > "$LOCK_DIR/log"
# What this run counted as attempts, so a later tick can hand them back if the run stopped on a usage limit.
jq -nc --arg mode "$MODE" --arg state "$STATE_DIR" --arg finish "${FINISH_RECORD:-}" --arg upkeep "${PICKED_RECORDS:-}" \
  '{mode:$mode, state:$state, finish:$finish, upkeep:$upkeep}' > "${RUN_LOG%.log}.launch.json"
jq -nc --arg id "$(basename "$RUN_LOG" .log | sed 's/^run-//')" --arg kind "$MODE" --arg ids "${ISSUES:-}" --arg project "$CFG_SLUG" --arg state "$STATE_DIR" \
  '{id:$id, kind:$kind, project:$project, state:$state, issues:($ids | split(" ") | map(select(length > 0)))}' > "$LOCK_DIR/meta"
# The resolved models for this run, role by role and issue by issue. The run reads this file
# instead of any model name in its prompts; the env vars below make the aliases the Agent tool accepts
# (opus, sonnet, haiku) mean those exact models.
RUN_MODELS_FILE="${RUN_LOG%.log}.models.json"
printf '%s\n' "$RUN_MODELS" > "$RUN_MODELS_FILE"
PROMPT="$PROMPT"$'\n\n'"Resolved models for this run: read $RUN_MODELS_FILE (JSON). For each Agent call use the \`alias\` of that role (per issue under \`issues\`, else under \`default\`) as \`model\`."
while IFS=$'\t' read -r k v; do
  case "$k" in ANTHROPIC_DEFAULT_OPUS_MODEL|ANTHROPIC_DEFAULT_SONNET_MODEL|ANTHROPIC_DEFAULT_HAIKU_MODEL) export "$k=$v";; esac
done < <(jq -r '.env | to_entries[] | "\(.key)\t\(.value)"' <<< "$RUN_MODELS")
write_status busy "$NOW" "$CAP_MIN"
: > "$RUN_LOG"   # its mtime starts the idle clock
log "starting $LAUNCH_DESC (log: $RUN_LOG; cap $CAP_MIN min, size $RUN_SIZE)"
if [ "$MODE" = sweep ]; then
  printf '%s %s\n' "$FP" "$NOW" > "$FINGERPRINT_FILE"
elif [ "$MODE" = finish ]; then
  # Count this attempt. The issue stays on the pending list until it leaves In Review or is given up,
  # so a run that dies before claiming it is retried (bounded by MAX_FINISH_ATTEMPTS).
  PROMPT="$PROMPT"$'\n\n'"Issue to finish (the ID only; re-read it from Linear): $FINISH_ID"
  { grep -v -- "^$FINISH_ID " "$FINISH_STATE_FILE" 2>/dev/null; printf '%s\n' "$FINISH_RECORD"; } | tail -n "$STATE_MAX_RECORDS" > "$FINISH_STATE_FILE.tmp" \
    && mv "$FINISH_STATE_FILE.tmp" "$FINISH_STATE_FILE"
else
  # Remember head + base of these attempts (separate from the sweep fingerprint).
  # The PR numbers go to the run as "which PRs" only; it re-reads them from GitHub.
  PROMPT="$PROMPT"$'\n\n'"Open PRs to check (numbers only; re-read them from GitHub): $PICKED"
  { while read -r num _; do
      [ -n "$num" ] && awk -v n="$num" '$1 != n' "$UPKEEP_STATE_FILE" 2>/dev/null > "$UPKEEP_STATE_FILE.cur" \
        && mv "$UPKEEP_STATE_FILE.cur" "$UPKEEP_STATE_FILE"
    done <<< "$PICKED_RECORDS"
    cat "$UPKEEP_STATE_FILE" 2>/dev/null; printf '%s' "$PICKED_RECORDS"; } | tail -n "$STATE_MAX_RECORDS" > "$UPKEEP_STATE_FILE.tmp" \
    && mv "$UPKEEP_STATE_FILE.tmp" "$UPKEEP_STATE_FILE"
fi

# Keep the Mac awake while the run works (idle sleep only; closing the lid still sleeps it). Optional, and only if caffeinate exists.
AWAKE_CMD=""
[ "$KEEP_AWAKE" = true ] && command -v caffeinate >/dev/null 2>&1 && AWAKE_CMD="caffeinate -i"
OUTCOME_STATE=""; OUTCOME_PRS=""
[ "$MODE" = upkeep ] && { OUTCOME_STATE=$UPKEEP_STATE_FILE; OUTCOME_PRS=$PICKED; }

# perl setpgrp puts the run in its own process group, so a timeout can kill all of it.
perl -e 'setpgrp(0,0); exec @ARGV' /bin/bash -c '
  cd "$1" || exit 1
  awake=${11}
  $awake "$2" -p "$3" --permission-mode auto --model "$6" ${7:+--effort "$7"} --output-format stream-json --verbose > "$4" 2>&1
  rc=$?
  echo "exit $rc" >> "$4"
  # PR upkeep: a clean exit marks the PRs "done" in upkeep-state; any other end leaves "started", so the next tick retries.
  if [ "$rc" = 0 ] && [ -n "${12}" ]; then
    for n in ${13}; do
      awk -v n="${n#\#}" "\$1 == n { \$5 = \"done\" } { print }" "${12}" > "${12}.fin" && mv "${12}.fin" "${12}"
    done
  fi
  # record models, tokens and cost in runs.jsonl; it never makes the gate fail.
  "${10}" "$4" "$5/meta" "${4%.log}.models.json" "$8" "$9" "$rc" >/dev/null 2>&1 || true
  rm -rf "$5"
' gate-run "$REPO" "$CLAUDE_BIN" "$PROMPT" "$RUN_LOG" "$LOCK_DIR" "$RUN_MODEL" "$RUN_EFFORT" "$STATE_DIR" "$NOW" "$RUN_SUMMARY_BIN" "$AWAKE_CMD" "$OUTCOME_STATE" "$OUTCOME_PRS" &
child=$!
printf '%s\t%s\t%s\n' "$child" "$NOW" "$(proc_start $child)" > "$LOCK_DIR/info"
printf '%s\n' "$CFG_SLUG" > "$GLOBAL_DIR/launched"   # tells factory-gate.sh which project started a run this tick
disown
exit 0
