#!/bin/bash
# Shared by factory-init.sh and factory-doctor.sh (the `factory` command). Source it; it only defines functions.
# Needs: yq, jq, curl, security. Reads the project's factory.yaml through factory-config.sh.
#
#   fc_load <factory.yaml> <repo>   sets FC_JSON (the validated config) and returns 0, or prints the problems and returns 1
#   fc_get <jq expr>                a value from FC_JSON
#   fc_gql <keychain service> <raw|bearer> <query> <vars json>   prints .data; returns 1 on a transport or API error
#   fc_wanted_statuses / fc_wanted_labels   the names the config uses, one per line
#   fc_tracker_load                 sets FC_TEAM_ID, FC_STATES (names) and FC_LABELS (names), one per line
#   fc_missing_statuses / fc_missing_labels   wanted but not in the tracker (case-insensitive)
FC_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=factory-config.sh
. "$FC_HERE/factory-config.sh"
# shellcheck source=lib-linear-token.sh
. "$FC_HERE/lib-linear-token.sh"

FC_JSON=""
fc_load() {
  local out
  FC_JSON=""
  FC_PROBLEMS=""
  [ -f "$1" ] || { FC_PROBLEMS="no such file: $1"; return 1; }
  REPO="$2"; STATE_DIR="${STATE_DIR:-/nonexistent}"
  out=$(_factory_config_check "$1")
  if [ "$(printf '%s\n' "$out" | head -n 1)" != ok ]; then FC_PROBLEMS=$(printf '%s\n' "$out" | tail -n +2); return 1; fi
  FC_JSON=$(printf '%s\n' "$out" | sed -n 2p)
}
fc_get() { jq -r "$1" <<< "$FC_JSON"; }

# fc_gql <service> <raw|bearer|read> <query> <vars>. `read` ignores <service> and reads with the credential the config's
# Keychain items give (the app token when the client credentials are stored, else the personal key; BUL-74).
fc_gql() {
  local body resp vars="${4:-}" api to
  [ -n "$vars" ] || vars='{}'
  api=$(fc_get .tracker.api_url); to=$(fc_get .limits.tracker_read_timeout_seconds)
  body=$(jq -nc --arg q "$3" --argjson v "$vars" '{query: $q, variables: $v}') || return 1
  if [ "$2" = read ]; then
    # lt_read fetches the app token on first use and renews a rejected one (BUL-74, BUL-78)
    resp=$(lt_read "$(fc_get .tracker.key_keychain_service)" "$(fc_get .tracker.app_keychain_service)" "$api" "$to" "$body") || { echo "$resp" >&2; return 1; }
  else
    lt_token "$1" >/dev/null || { [ "$2" = bearer ] && security find-generic-password -s "$1-client" >/dev/null 2>&1; } || { echo "no Keychain item '$1'" >&2; return 1; }
    # lt_post fetches a missing app token and renews a rejected one when the Keychain item '<service>-client' exists
    resp=$(lt_post "$1" "$2" "$api" "$to" "$body") || { echo "$resp" >&2; return 1; }
  fi
  if ! printf '%s' "$resp" | jq -e '.data != null and (.errors | not)' >/dev/null 2>&1; then
    echo "tracker error: $(printf '%s' "$resp" | jq -r '.errors[0].message // "no data"' 2>/dev/null | cut -c1-100)" >&2; return 1
  fi
  printf '%s' "$resp" | jq -c .data
}

fc_wanted_statuses() { fc_get '.tracker.statuses | to_entries[] | .value'; }
fc_wanted_labels() {
  fc_get '.tracker.labels as $l | [$l.watcher, $l.queued, $l.needs_human, $l.agent_question, $l.parallel_safe, $l.auto_pickup, $l.no_auto_pickup, $l.auto_merge, $l.no_auto_merge] + [$l.agent_roles[] | $l.agent_prefix + .] | .[]'
}

fc_tracker_load() {
  local d svc=-   # "read" picks the credential itself
  FC_TEAM_ID=""; FC_STATES=""; FC_LABELS=""
  d=$(fc_gql "$svc" read 'query($k: String!) { teams(filter: {key: {eq: $k}}) { nodes { id } } }' \
    "$(jq -nc --arg k "$(fc_get .tracker.team_key)" '{k:$k}')") || return 1
  FC_TEAM_ID=$(jq -r '.teams.nodes[0].id // empty' <<< "$d")
  [ -n "$FC_TEAM_ID" ] || { echo "team $(fc_get .tracker.team_key) not found" >&2; return 1; }
  d=$(fc_gql "$svc" read 'query($t: ID!) { workflowStates(first: 250, filter: {team: {id: {eq: $t}}}) { nodes { name } } }' \
    "$(jq -nc --arg t "$FC_TEAM_ID" '{t:$t}')") || return 1
  FC_STATES=$(jq -r '.workflowStates.nodes[].name' <<< "$d")
  d=$(fc_gql "$svc" read 'query($t: ID!) { issueLabels(first: 250, filter: {or: [{team: {id: {eq: $t}}}, {team: {null: true}}]}) { nodes { name } } }' \
    "$(jq -nc --arg t "$FC_TEAM_ID" '{t:$t}')") || return 1
  FC_LABELS=$(jq -r '.issueLabels.nodes[].name' <<< "$d")
}

# _fc_missing <wanted lines> <have lines>: the wanted names that are not among the have names, ignoring case.
_fc_missing() {
  local w have
  have=$(printf '%s\n' "$2" | tr '[:upper:]' '[:lower:]')
  while IFS= read -r w; do
    [ -n "$w" ] || continue
    printf '%s\n' "$have" | grep -qxF -- "$(printf '%s' "$w" | tr '[:upper:]' '[:lower:]')" || printf '%s\n' "$w"
  done <<< "$1"
}
fc_missing_statuses() { _fc_missing "$(fc_wanted_statuses)" "$FC_STATES"; }
fc_missing_labels() { _fc_missing "$(fc_wanted_labels)" "$FC_LABELS"; }

# ---- the hook entries and the tracker items a project needs (factory init and factory upgrade) ----
# fc_settings_want: the permissions and hook entries .claude/settings.json needs, as JSON.
fc_settings_want() {
  jq -nc '
    def h($cmd; $t): {type: "command", command: ("\"$CLAUDE_PROJECT_DIR\"/.claude/hooks/" + $cmd), timeout: $t};
    {permissions: {deny: ["Bash(gh pr merge:*)", "Bash(git push origin main:*)", "Bash(git push -u origin main:*)", "Bash(git push origin HEAD:main:*)", "Bash(git push --force:*)", "Bash(git push -f:*)"]},
     hooks: {PreToolUse: [{matcher: "Bash", hooks: [h("block-main-push.sh"; 10)]}],
             PostToolUse: [{matcher: "Edit|Write|MultiEdit", hooks: [h("post-edit-format.sh"; 60)]}],
             Stop: [{hooks: [h("stop-run-tests.sh"; 300)]}]}}'
}
# fc_settings_merged <settings.json> <want json>: the file with the wanted entries added; returns 1 when the file is not valid JSON.
fc_settings_merged() {
  jq --argjson w "$2" '
    def has_cmd($arr; $c): any($arr[]?; any(.hooks[]?; .command == $c));
    # the old push guard ran block-main-push.py: change its command to the engine one, or drop it when that one is already there
    def old_guard: type == "object" and ((.command // "") | tostring | contains(".claude/hooks/block-main-push.py"));
    ($w.hooks.PreToolUse[0].hooks[0].command) as $sh
    | (if (.hooks.PreToolUse | type) == "array" then
        has_cmd(.hooks.PreToolUse; $sh) as $have
        | .hooks.PreToolUse |= [.[]
            | if type == "object" and ((.hooks | type) == "array") and any(.hooks[]; old_guard) then
                (if $have then (.hooks |= map(select(old_guard | not))) | (if (.hooks | length) == 0 then empty else . end)
                 else .hooks |= map(if old_guard then .command = $sh else . end) end)
              else . end]
      else . end)
    | .permissions.deny = ((.permissions.deny // []) + ($w.permissions.deny - (.permissions.deny // [])))
    | reduce ($w.hooks | to_entries[]) as $e (.;
        reduce $e.value[] as $entry (.;
          if has_cmd(.hooks[$e.key]; $entry.hooks[0].command) then . else .hooks[$e.key] = ((.hooks[$e.key] // []) + [$entry]) end))' "$1" 2>/dev/null
}
# fc_can_create: true when a personal API key is stored. The app token cannot create statuses or labels; only the key can.
fc_can_create() { lt_token "$(fc_get .tracker.key_keychain_service)" >/dev/null; }
fc_create_by_hand_hint() {
  echo "   The app token cannot create statuses or labels, and no personal key ('$(fc_get .tracker.key_keychain_service)') is stored. Create the ones listed above in Linear by hand (team settings), then run the doctor again."
}
# fc_create_missing <statuses> <labels>: creates the named tracker statuses and labels (after fc_tracker_load); prints one line each
# and returns 1 when any failed.
fc_create_missing() {
  local ms="$1" ml="$2" v k ty rc=0 svc
  svc=$(fc_get .tracker.key_keychain_service)
  while IFS= read -r v; do
    [ -n "$v" ] || continue
    k=$(fc_get '.tracker.statuses | to_entries[] | select(.value | ascii_downcase == ("'"$(printf '%s' "$v" | tr '[:upper:]' '[:lower:]')"'")) | .key' | head -n 1)
    case "$k" in spec) ty=backlog ;; ready_to_implement) ty=unstarted ;; done) ty=completed ;; *) ty=started ;; esac
    fc_gql "$svc" raw 'mutation($t: String!, $n: String!, $ty: String!, $c: String!) { workflowStateCreate(input: {teamId: $t, name: $n, type: $ty, color: $c}) { success } }' \
      "$(jq -nc --arg t "$FC_TEAM_ID" --arg n "$v" --arg ty "$ty" '{t:$t, n:$n, ty:$ty, c:"#95a2b3"}')" >/dev/null && echo "   created status $v" || { echo "   FAILED to create status $v"; rc=1; }
  done <<< "$ms"
  while IFS= read -r v; do
    [ -n "$v" ] || continue
    fc_gql "$svc" raw 'mutation($t: String!, $n: String!) { issueLabelCreate(input: {teamId: $t, name: $n}) { success } }' \
      "$(jq -nc --arg t "$FC_TEAM_ID" --arg n "$v" '{t:$t, n:$n}')" >/dev/null && echo "   created label $v" || { echo "   FAILED to create label $v"; rc=1; }
  done <<< "$ml"
  return $rc
}

# ---- config migrations (migrations/README.md) ----
# What has run is recorded in <factory dir>/migrations-applied, one "<id> <subject>" line each; the subject is a project slug,
# or @mac for a migration that changes the registry or the factory dir (it runs once for the Mac).
mig_files() { local f; for f in "$1"/migrations/[0-9][0-9][0-9][0-9]-*.sh; do [ -f "$f" ] && printf '%s\n' "$f"; done; return 0; }
mig_id() { basename "$1" .sh; }
mig_scope() { local s; s=$(sed -n 's/^# scope: *//p' "$1" | head -n 1 | tr -d ' \r'); printf '%s' "${s:-project-config}"; }   # project-config | registry | factory-dir
mig_subject() { if [ "$(mig_scope "$1")" = project-config ]; then printf '%s' "$2"; else printf '@mac'; fi; }   # mig_subject <file> <slug>
mig_done() { grep -qxF -- "$2 $3" "$1/migrations-applied" 2>/dev/null; }   # mig_done <factory dir> <id> <subject>
mig_record() { mig_done "$1" "$2" "$3" || { mkdir -p "$1"; printf '%s %s\n' "$2" "$3" >> "$1/migrations-applied"; }; }
# mig_pending <engine> <factory dir> <slug>: the ids of the migrations not yet run for this project (and for the Mac).
mig_pending() {
  local f
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    mig_done "$2" "$(mig_id "$f")" "$(mig_subject "$f" "$3")" || mig_id "$f"
  done <<< "$(mig_files "$1")"
}
# mig_record_all <engine> <factory dir> <slug> <also the Mac: 0|1>: a new project has nothing to migrate.
mig_record_all() {
  local f
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if [ "$(mig_scope "$f")" = project-config ]; then mig_record "$2" "$(mig_id "$f")" "$3"
    elif [ "$4" = 1 ]; then mig_record "$2" "$(mig_id "$f")" @mac; fi
  done <<< "$(mig_files "$1")"
}
