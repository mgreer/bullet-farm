#!/bin/bash
# Tests for scripts/factory-config.sh: validation, defaults, last-good handling, log-once.
#   scripts/test-factory-config.sh        (needs yq and jq)
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/factory-config-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
FAILS=0
check() { local d=$1; shift; if "$@"; then echo "ok   $d"; else echo "FAIL $d"; FAILS=$((FAILS + 1)); fi; }

REPO="$TMP/repo"; mkdir -p "$REPO"      # no git, no factory.yaml: only FACTORY_CONFIG is used
STATE_DIR="$TMP/state"; mkdir -p "$STATE_DIR"
DRY_RUN=0
GATE_LOG="$TMP/gate.log"; : > "$GATE_LOG"
log() { printf '%s\n' "$*" >> "$GATE_LOG"; }
# shellcheck source=factory-config.sh
. "$ROOT/scripts/factory-config.sh"

# load <yaml file>: sets RC and CFG (the loaded JSON)
load() { FACTORY_CONFIG="$1"; factory_config_load; RC=$?; CFG=$FACTORY_CONFIG_JSON; }
loglines() { wc -l < "$GATE_LOG" | tr -d ' '; }
logged() { grep -qF -- "$1" "$GATE_LOG"; }
count() { grep -cF -- "$1" "$GATE_LOG"; }
# variant <name> <yq expression>: the real factory.yaml with a change
variant() { yq "$2" "$ROOT/scripts/fixtures/acme.factory.yaml" > "$TMP/$1.yaml"; }

# --- the real file loads
load "$ROOT/scripts/fixtures/acme.factory.yaml"
check "factory.yaml loads" test $RC = 0
check "slug is acme" test "$(jq -r .project.slug "$CFG")" = acme
check "config.json written" test -s "$STATE_DIR/config.json"
check "config.lastgood.json written" test -s "$STATE_DIR/config.lastgood.json"
check "nothing logged on a good load" test "$(loglines)" = 0
check "values are today's (idle_kill_seconds)" test "$(jq -r .limits.idle_kill_seconds "$CFG")" = 1200

# --- defaults, unknown keys, models
cat > "$TMP/min.yaml" <<'EOF'
project: {name: Acme Co, slug: acme, repo_path: /x, github: o/r, branch_prefix: a/b-}
tracker: {team_key: ACM}
people: {owner: {name: Jo Bloggs}}
something_new: {a: 1}
models: {default: sonnet, by_role: {reviewer: opus}}
EOF
load "$TMP/min.yaml"
check "minimal file loads" test $RC = 0
check "default status filled" test "$(jq -r .tracker.statuses.in_review "$CFG")" = "In Review"
check "default int filled" test "$(jq -r .limits.tick_seconds "$CFG")" = 120
check "default uses slug" test "$(jq -r .tracker.key_keychain_service "$CFG")" = acme-linear
check "default uses name" test "$(jq -r .notify.title "$CFG")" = "Acme Co watcher"
check "short_name defaults to first word" test "$(jq -r .people.owner.short_name "$CFG")" = Jo
check "unknown key ignored" test "$(jq -r .something_new.a "$CFG")" = 1
check "models accepted" test "$(jq -r .models.default "$CFG")" = sonnet

# --- automation: off by default, validated
check "automation is off by default (pickup)" test "$(jq -r .automation.pickup.enabled "$CFG")" = false
check "automation is off by default (merge)" test "$(jq -r .automation.merge.enabled "$CFG")" = false
check "automation defaults (merge limits)" test "$(jq -c '.automation.merge | [.sizes, .wait_minutes, .max_changed_lines, .method]' "$CFG")" = '[["S","M"],30,400,"squash"]'
check "skip_patterns defaults to empty" test "$(jq -c .automation.merge.skip_patterns "$CFG")" = '[]'
check "automation defaults (pickup)" test "$(jq -c '.automation.pickup | [.sizes, .require_sections, .quiet_minutes, .max_per_day]' "$CFG")" = '[["S","M"],["Spec","Acceptance criteria"],30,3]'
check "automation label names default" test "$(jq -c '.tracker.labels | [.auto_pickup, .no_auto_pickup, .auto_merge, .no_auto_merge]' "$CFG")" = '["auto-pickup","no-auto-pickup","auto-merge","no-auto-merge"]'
for v in '.automation.pickup.enabled = "yes"' '.automation.merge.method = "ff"' '.automation.merge.sizes = ["S","XL"]' '.automation.merge.wait_minutes = -1' '.automation.pickup.max_per_day = 1.5' '.automation.merge.protected_paths = "x"' '.automation.merge.skip_patterns = "x"' '.automation.merge.skip_patterns = ["(open"]' '.automation.merge.skip_patterns = [""]'; do
  variant bad "$v"
  load "$TMP/bad.yaml"
  check "invalid automation block rejected, last good kept ($v)" test "$CFG" = "$STATE_DIR/config.lastgood.json"
  check "invalid automation block named ($v)" logged "config: automation."
done
variant good '.automation.pickup.enabled = true | .automation.merge.method = "rebase"'
load "$TMP/good.yaml"
check "a valid automation block loads" test "$RC" = 0 -a "$(jq -r '.automation.pickup.enabled, .automation.merge.method' "$CFG" | tr '\n' ' ')" = "true rebase "
load "$ROOT/scripts/fixtures/acme.factory.yaml"

# --- every required key missing is a named problem
for key in project.name project.slug project.repo_path project.github project.branch_prefix tracker.team_key people.owner.name; do
  variant miss "del(.$key)"
  load "$TMP/miss.yaml"
  check "missing $key rejected (last good kept)" test "$CFG" = "$STATE_DIR/config.lastgood.json"
  check "missing $key named" logged "config: $key: required key is missing"
done

# --- wrong types and empty names
variant t1 '.limits.tick_seconds = "fast"'; load "$TMP/t1.yaml"
check "string for an int rejected" logged "config: limits.tick_seconds: expected int, got string"
variant t2 '.limits.tick_seconds = 1.5'; load "$TMP/t2.yaml"
check "fraction for an int rejected" logged "config: limits.tick_seconds: expected int, got number"
variant t3 '.notify.enabled = "yes"'; load "$TMP/t3.yaml"
check "string for a bool rejected" logged "config: notify.enabled: expected bool, got string"
variant t4 '.tracker.projects = "Marin"'; load "$TMP/t4.yaml"
check "string for a list rejected" logged "config: tracker.projects: expected a list of strings, got string"
variant t5 '.tracker.statuses.ready = ""'; load "$TMP/t5.yaml"
check "empty status name rejected" logged "config: tracker.statuses.ready: expected a non-empty string, got an empty string"
variant t6 '.tracker.labels.watcher = 3'; load "$TMP/t6.yaml"
check "number for a label name rejected" logged "config: tracker.labels.watcher: expected a non-empty string, got number"
variant t7 '.project = "x"'; load "$TMP/t7.yaml"
check "wrong section type rejected" logged "config: project: expected map, got string"
printf 'just a string\n' > "$TMP/scalar.yaml"; load "$TMP/scalar.yaml"
check "non-mapping file rejected" logged "the top level must be a mapping"
printf 'a: [unclosed\n' > "$TMP/bad.yaml"; load "$TMP/bad.yaml"
check "invalid YAML rejected" logged "not valid YAML"

# --- invalid file keeps the last good config, logs once, recovery logged
: > "$GATE_LOG"; rm -f "$STATE_DIR/config-problems-seen"
load "$ROOT/scripts/fixtures/acme.factory.yaml"
variant bad1 '.limits.tick_seconds = "fast" | del(.tracker.team_key)'
load "$TMP/bad1.yaml"
check "invalid file still returns usable config" test $RC = 0
check "uses the last good config" test "$CFG" = "$STATE_DIR/config.lastgood.json"
check "last good has the old value" test "$(jq -r .limits.tick_seconds "$CFG")" = 120
check "problem 1 logged" logged "limits.tick_seconds: expected int"
check "problem 2 logged" logged "tracker.team_key: required key is missing"
check "says it kept the last good" logged "keeping the last good config"
N=$(loglines)
load "$TMP/bad1.yaml"; load "$TMP/bad1.yaml"
check "same problems are not logged again" test "$(loglines)" = "$N"
variant bad2 '.limits.tick_seconds = "fast"'
load "$TMP/bad2.yaml"
check "only the new problem set adds lines" test "$(count 'tracker.team_key: required')" = 1
load "$ROOT/scripts/fixtures/acme.factory.yaml"
check "recovery logged" logged "config ok again"
check "recovery logged once" test "$(count 'config ok again')" = 1
load "$ROOT/scripts/fixtures/acme.factory.yaml"
check "no repeat of config ok again" test "$(count 'config ok again')" = 1
load "$TMP/bad1.yaml"; N=$(loglines)
check "a problem that recurs after recovery is logged again" test "$(count 'tracker.team_key: required')" -ge 2

# --- no last good config: no run starts, one log line
rm -f "$STATE_DIR"/config.lastgood.json "$STATE_DIR"/config.json "$STATE_DIR/config-problems-seen"; : > "$GATE_LOG"
load "$TMP/bad1.yaml"
check "no last good: load fails" test $RC != 0
check "no last good: no config file" test -z "$CFG"
check "no last good: says no run started" logged "no last good config; no run started"
N=$(loglines); load "$TMP/bad1.yaml"
check "no last good: not logged twice" test "$(loglines)" = "$N"
FACTORY_CONFIG="$TMP/does-not-exist.yaml"; factory_config_load; RC=$?
check "missing file with no last good fails" test $RC != 0
check "missing file named" logged "factory.yaml: not found"

# --- dry run writes no state
rm -rf "$STATE_DIR"; mkdir -p "$STATE_DIR"; DRY_RUN=1
load "$ROOT/scripts/fixtures/acme.factory.yaml"
check "dry run loads" test $RC = 0
check "dry run writes no last good" test ! -e "$STATE_DIR/config.lastgood.json"
DRY_RUN=0

# --- reads origin/main:factory.yaml, working tree as the fallback
unset FACTORY_CONFIG
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
git init -q --bare -b main "$TMP/o.git"
git clone -q "$TMP/o.git" "$TMP/w" 2>/dev/null
REPO="$TMP/w"
cp "$ROOT/scripts/fixtures/acme.factory.yaml" "$TMP/w/factory.yaml"
rm -rf "$STATE_DIR"; mkdir -p "$STATE_DIR"
factory_config_load; RC=$?
check "working-tree fallback before the first merge" test $RC = 0
git -C "$TMP/w" add -A; git -C "$TMP/w" commit -qm one; git -C "$TMP/w" push -q origin HEAD:main 2>/dev/null; git -C "$TMP/w" fetch -q origin
yq -i '.project.slug = "from-origin"' "$TMP/w/factory.yaml"      # uncommitted edit must be ignored
factory_config_load; RC=$?
check "reads origin/main, not the working tree" test "$(jq -r .project.slug "$FACTORY_CONFIG_JSON")" = acme

echo
[ $FAILS -eq 0 ] && echo "All factory config tests passed." || { echo "$FAILS failed."; exit 1; }
