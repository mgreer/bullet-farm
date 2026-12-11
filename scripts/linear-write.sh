#!/bin/bash
# Tracker writes as the project's OAuth app (tracker.app_name in factory.yaml): comments, status,
# labels and assignee, so they show the app as author instead of the owner.
# Reads stay on the Linear connector.
#
#   scripts/linear-write.sh comment      <KEY>-123 "<bot prefix> text"     (body "-" reads stdin)
#   scripts/linear-write.sh set-state    <KEY>-123 "<status name>"
#   scripts/linear-write.sh add-label    <KEY>-123 <label>
#   scripts/linear-write.sh remove-label <KEY>-123 <label>   (refuses the four automation labels: auto-pickup, no-auto-pickup, auto-merge, no-auto-merge)
#   scripts/linear-write.sh assign       <KEY>-123 "<owner name>"   (name, display name or email)
#
# The team key, API URL and Keychain service (tracker.app_keychain_service, override with
# LINEAR_APP_KEYCHAIN_SERVICE) come from factory.yaml (FACTORY_CONFIG, else origin/main, else the
# checkout). The app token comes from the macOS Keychain and goes to curl on stdin; it is
# never printed or put on a command line. lib-linear-token.sh (next to this script) sends it; when Linear rejects
# it and the Keychain item '<service>-client' holds "<client id>:<client secret>", it renews the token once.
# Exit: 0 ok; 2 usage; 3 NO TOKEN (callers fall back to the connector and say so);
# 1 any other failure (message on stderr). Tests: scripts/test-linear-write.sh.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="${FACTORY_REPO:-$(cd "$HERE/.." && pwd)}"
# shellcheck source=factory-config.sh
. "$HERE/factory-config.sh"
# shellcheck source=lib-linear-token.sh
. "$HERE/lib-linear-token.sh"
factory_bootstrap
[ -n "$BOOT_JSON" ] || { echo "linear-write: no usable factory.yaml (see scripts/factory-config.sh)" >&2; exit 1; }
eval "$(jq -r '"TEAM=\(.tracker.team_key | @sh)", "CFG_SERVICE=\(.tracker.app_keychain_service | @sh)", "CFG_API=\(.tracker.api_url | @sh)",
  "RTI=\(.tracker.statuses.ready_to_implement | @sh)", "OWNER=\(.people.owner.short_name | @sh)", "RULES=\(.project.rules_file | @sh)",
  "WRITE_TIMEOUT=\(.limits.tracker_write_timeout_seconds | @sh)"' <<< "$BOOT_JSON")"
# The four override labels (tracker.labels.auto_pickup, no_auto_pickup, auto_merge, no_auto_merge), one per line.
AUTO_LABELS=$(jq -r '[.tracker.labels.auto_pickup, .tracker.labels.no_auto_pickup, .tracker.labels.auto_merge, .tracker.labels.no_auto_merge] | .[] | ascii_downcase' <<< "$BOOT_JSON")
SERVICE="${LINEAR_APP_KEYCHAIN_SERVICE:-$CFG_SERVICE}"
API="${LINEAR_API_URL:-$CFG_API}"

die() { echo "linear-write: $*" >&2; exit 1; }
usage() { echo "usage: linear-write.sh comment|set-state|add-label|remove-label|assign $TEAM-<n> <value>" >&2; exit 2; }

[ $# -eq 3 ] || usage
CMD=$1; ISSUE=$2; VALUE=$3
case "$CMD" in comment|set-state|add-label|remove-label|assign) ;; *) usage ;; esac
[[ "$ISSUE" =~ ^$TEAM-[0-9]+$ ]] || { echo "linear-write: issue must look like $TEAM-123" >&2; exit 2; }
[ "$VALUE" = "-" ] && VALUE=$(cat)
[ -n "$VALUE" ] || { echo "linear-write: empty value" >&2; exit 2; }

# Only the owner adds or removes the override labels: they switch the gate's own pickup and merge on or off for an issue.
case "$CMD" in add-label|remove-label)
  if printf '%s\n' "$AUTO_LABELS" | grep -qxF -- "$(printf '%s' "$VALUE" | tr '[:upper:]' '[:lower:]')"; then
    echo "linear-write: refusing to $CMD '$VALUE' (only $OWNER adds or removes the automation labels; $RULES rules 10 and 11)" >&2; exit 2
  fi ;;
esac

if ! lt_token "$SERVICE" >/dev/null; then
  echo "linear-write: no token (Keychain item '$SERVICE' not found); use the Linear connector instead and say so" >&2
  exit 3
fi

# gql <query> <variables-json>: prints .data on success; dies on transport or GraphQL errors.
gql() {
  local body resp
  body=$(jq -nc --arg q "$1" --argjson v "$2" '{query: $q, variables: $v}') || die "bad request"
  # lt_post renews a rejected token once when the Keychain item '<service>-client' exists (BUL-78)
  resp=$(lt_post "$SERVICE" bearer "$API" "$WRITE_TIMEOUT" "$body") || die "$resp"
  if ! printf '%s' "$resp" | jq -e '.data != null and (.errors | not)' >/dev/null 2>&1; then
    die "Linear error: $(printf '%s' "$resp" | jq -r '.errors[0].message // "no data"' 2>/dev/null | cut -c1-120)"
  fi
  printf '%s' "$resp" | jq -c '.data'
}

ISSUE_DATA=$(gql 'query($id: String!) { issue(id: $id) { id team { id } } }' "$(jq -nc --arg id "$ISSUE" '{id:$id}')") || exit 1
ISSUE_ID=$(printf '%s' "$ISSUE_DATA" | jq -r '.issue.id // empty')
TEAM_ID=$(printf '%s' "$ISSUE_DATA" | jq -r '.issue.team.id // empty')
[ -n "$ISSUE_ID" ] || die "issue $ISSUE not found"

# ok_or_die <data> <jq path to .success>
ok_or_die() { [ "$(printf '%s' "$1" | jq -r "$2")" = true ] || die "$CMD did not succeed"; }

case "$CMD" in
  comment)
    OUT=$(gql 'mutation($i: String!, $b: String!) { commentCreate(input: {issueId: $i, body: $b}) { success } }' \
      "$(jq -nc --arg i "$ISSUE_ID" --arg b "$VALUE" '{i:$i,b:$b}')") || exit 1
    ok_or_die "$OUT" .commentCreate.success ;;
  set-state)
    # Rule 11 of the rules file: only the owner moves issues into the "ready to implement" status.
    LOWER=$(printf '%s' "$VALUE" | tr '[:upper:]' '[:lower:]')
    RTI_LOWER=$(printf '%s' "$RTI" | tr '[:upper:]' '[:lower:]')
    [[ "$LOWER" == *"$RTI_LOWER"* ]] && { echo "linear-write: refusing to set '$RTI' (only $OWNER does; $RULES rule 11)" >&2; exit 2; }
    OUT=$(gql 'query($t: ID!, $n: String!) { workflowStates(filter: {team: {id: {eq: $t}}, name: {eqIgnoreCase: $n}}) { nodes { id } } }' \
      "$(jq -nc --arg t "$TEAM_ID" --arg n "$VALUE" '{t:$t,n:$n}')") || exit 1
    SID=$(printf '%s' "$OUT" | jq -r '.workflowStates.nodes[0].id // empty')
    [ -n "$SID" ] || die "status '$VALUE' not found"
    OUT=$(gql 'mutation($i: String!, $s: String!) { issueUpdate(id: $i, input: {stateId: $s}) { success } }' \
      "$(jq -nc --arg i "$ISSUE_ID" --arg s "$SID" '{i:$i,s:$s}')") || exit 1
    ok_or_die "$OUT" .issueUpdate.success ;;
  add-label|remove-label)
    OUT=$(gql 'query($t: ID!, $n: String!) { issueLabels(filter: {name: {eqIgnoreCase: $n}, or: [{team: {id: {eq: $t}}}, {team: {null: true}}]}) { nodes { id } } }' \
      "$(jq -nc --arg t "$TEAM_ID" --arg n "$VALUE" '{t:$t,n:$n}')") || exit 1
    N=$(printf '%s' "$OUT" | jq -r '.issueLabels.nodes | length')
    [ "$N" = 1 ] || die "label '$VALUE' matched $N labels (need exactly 1)"
    LID=$(printf '%s' "$OUT" | jq -r '.issueLabels.nodes[0].id')
    if [ "$CMD" = add-label ]; then M='issueAddLabel'; else M='issueRemoveLabel'; fi
    OUT=$(gql "mutation(\$i: String!, \$l: String!) { $M(id: \$i, labelId: \$l) { success } }" \
      "$(jq -nc --arg i "$ISSUE_ID" --arg l "$LID" '{i:$i,l:$l}')") || exit 1
    ok_or_die "$OUT" ".$M.success" ;;
  assign)
    OUT=$(gql 'query($v: String!) { users(filter: {or: [{email: {eq: $v}}, {name: {eqIgnoreCase: $v}}, {displayName: {eqIgnoreCase: $v}}]}) { nodes { id } } }' \
      "$(jq -nc --arg v "$VALUE" '{v:$v}')") || exit 1
    N=$(printf '%s' "$OUT" | jq -r '.users.nodes | length')
    [ "$N" = 1 ] || die "user '$VALUE' matched $N users (need exactly 1)"
    USER_ID=$(printf '%s' "$OUT" | jq -r '.users.nodes[0].id')
    OUT=$(gql 'mutation($i: String!, $u: String!) { issueUpdate(id: $i, input: {assigneeId: $u}) { success } }' \
      "$(jq -nc --arg i "$ISSUE_ID" --arg u "$USER_ID" '{i:$i,u:$u}')") || exit 1
    ok_or_die "$OUT" .issueUpdate.success ;;
esac
echo "ok: $CMD $ISSUE"
