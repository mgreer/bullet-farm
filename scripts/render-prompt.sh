#!/bin/bash
# Renders prompt templates strictly from a validated factory config.
# Syntax and variables: docs/factory/prompt-templates.md. The renderer itself is render-prompt.jq next to this file.
#
#   render-prompt.sh --config <config.json> --template <file> [options]      text to stdout
#   render-prompt.sh --config <config.json> --dir <templates> --out <dir> [options]
#                       renders every *.md under <templates> (subdirectories kept) into <dir>; renders all
#                       first, so a failure leaves <dir> untouched (one error line per failing file on stderr)
# Options (variables the gate sets; a template that uses one that is not given fails the render):
#   --run-id ID  --run-kind sweep|finish|upkeep  --run-issues "ABC-1 ABC-2"  --procedures-dir DIR
#   --attempt N MAX      --issue IDENTIFIER BRANCH URL SIZE
#   --engine-dir DIR  --engine-ref REF   the engine repo and the ref its scripts are read from (default: project.repo_path, origin/<default branch>)
#   --dummy              fill every run/attempt/issue variable with a placeholder (validation renders)
# Exit: 0 ok, 1 a template failed (messages "<file>:<line>: <message>" on stderr), 2 bad usage or config.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
JQ_SCRIPT="$HERE/render-prompt.jq"

usage() { sed -n '2,15p' "$0" >&2; exit 2; }
CONFIG="" TEMPLATE="" DIR="" OUT="" DUMMY=0 ENGINE_DIR="" ENGINE_REF=""
RUN_ID="" RUN_KIND="" RUN_ISSUES="" PROC_DIR="" ATT_N="" ATT_MAX="" I_ID="" I_BRANCH="" I_URL="" I_SIZE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --config) CONFIG=${2:-}; shift 2 ;;
    --template) TEMPLATE=${2:-}; shift 2 ;;
    --dir) DIR=${2:-}; shift 2 ;;
    --out) OUT=${2:-}; shift 2 ;;
    --run-id) RUN_ID=${2:-}; shift 2 ;;
    --run-kind) RUN_KIND=${2:-}; shift 2 ;;
    --run-issues) RUN_ISSUES=${2:-}; shift 2 ;;
    --procedures-dir) PROC_DIR=${2:-}; shift 2 ;;
    --attempt) ATT_N=${2:-}; ATT_MAX=${3:-}; shift 3 ;;
    --issue) I_ID=${2:-}; I_BRANCH=${3:-}; I_URL=${4:-}; I_SIZE=${5:-}; shift 5 ;;
    --engine-dir) ENGINE_DIR=${2:-}; shift 2 ;;
    --engine-ref) ENGINE_REF=${2:-}; shift 2 ;;
    --dummy) DUMMY=1; shift ;;
    *) echo "render-prompt: unknown argument $1" >&2; usage ;;
  esac
done
[ -f "$CONFIG" ] || { echo "render-prompt: --config <file> is required" >&2; exit 2; }
{ [ -n "$TEMPLATE" ] || [ -n "$DIR" ]; } || usage
if [ -n "$DIR" ]; then [ -d "$DIR" ] && [ -n "$OUT" ] || { echo "render-prompt: --dir needs an existing directory and --out" >&2; exit 2; }; fi

# A release folder (a RELEASE file, no git history): the engine's scripts are plain files there.
ENGINE_REL=0; [ -z "$ENGINE_DIR" ] || [ ! -f "$ENGINE_DIR/RELEASE" ] || ENGINE_REL=1

# The variable tree: config.* plus its shorthands, run, attempt, issue, derived (docs/factory/prompt-templates.md).
VARS=$(jq -c \
  --arg run_id "$RUN_ID" --arg run_kind "$RUN_KIND" --arg run_issues "$RUN_ISSUES" --arg proc "$PROC_DIR" \
  --arg engine_dir "$ENGINE_DIR" --arg engine_ref "$ENGINE_REF" --argjson engine_rel "$ENGINE_REL" --arg att_n "$ATT_N" --arg att_max "$ATT_MAX" \
  --arg i_id "$I_ID" --arg i_branch "$I_BRANCH" --arg i_url "$I_URL" --arg i_size "$I_SIZE" --argjson dummy "$DUMMY" '
  . as $c
  | def nz($s; $d): if $s != "" then $s elif $dummy == 1 then $d else null end;
    {config: $c}
  + ($c | {project, tracker, people, commands, limits, sizes, ci, paths})
  + {run: {id: nz($run_id; "w-00000000-0000-0000"), kind: nz($run_kind; "sweep"),
           issues: (if $run_issues != "" then ($run_issues | split(" ") | map(select(length > 0))) elif $dummy == 1 then [] else null end),
           procedures_dir: nz($proc; "/tmp/procedures")}}
  + {attempt: {n: (if $att_n != "" then ($att_n | tonumber) elif $dummy == 1 then 1 else null end),
               max: (if $att_max != "" then ($att_max | tonumber) elif $dummy == 1 then 2 else null end)}}
  + {issue: {identifier: nz($i_id; "\($c.tracker.team_key)-0"), branch_name: nz($i_branch; "\($c.project.branch_prefix)0-example"),
             url: nz($i_url; "https://example.test/issue"), size: nz($i_size; "S")}}
  + {derived: {agent_labels: ($c.tracker.labels.agent_roles | map($c.tracker.labels.agent_prefix + .)),
               issue_id_pattern: "\($c.tracker.team_key)-<n>",
               engine_dir: (if $engine_dir != "" then $engine_dir else $c.project.repo_path end),
               engine_ref: (if $engine_rel == 1 then "release" elif $engine_ref != "" then $engine_ref else "origin/\($c.project.default_branch)" end),
               engine_script: (if $engine_rel == 1 then "cat \($engine_dir)/scripts/"
                               else "git -C \(if $engine_dir != "" then $engine_dir else $c.project.repo_path end) show \(if $engine_ref != "" then $engine_ref else "origin/\($c.project.default_branch)" end):scripts/" end),
               owner: $c.people.owner.short_name,
               max_issues: ($c.limits.max_issues_per_run as $m | ($c.commands.dev.parallel_ports // []) | length as $n | if $n > 0 and $n < $m then $n else $m end),
               env_prefix: ($c.project.slug | ascii_upcase | gsub("[^A-Z0-9]"; "_"))}}
' "$CONFIG") \
  || { echo "render-prompt: could not read $CONFIG" >&2; exit 2; }

# render_one <template> <display name>: text on stdout, message on stderr, status.
render_one() {
  jq -nj --rawfile tpl "$1" --argjson vars "$VARS" --arg file "$2" -f "$JQ_SCRIPT" 2> >(sed -e 's/^jq: error (at <unknown>): //' -e 's/ (while parsing .*//' >&2)
}

if [ -n "$TEMPLATE" ]; then
  [ -f "$TEMPLATE" ] || { echo "render-prompt: no such template $TEMPLATE" >&2; exit 2; }
  render_one "$TEMPLATE" "$(basename "$TEMPLATE")"
  exit $(( $? == 0 ? 0 : 1 ))
fi

STAGE=$(mktemp -d "${TMPDIR:-/tmp}/render-prompt.XXXXXX") || exit 2
trap 'rm -rf "$STAGE"' EXIT
bad=0; count=0
while IFS= read -r f; do
  rel=${f#"$DIR"/}
  mkdir -p "$STAGE/$(dirname "$rel")"
  if render_one "$f" "$rel" > "$STAGE/$rel"; then count=$((count + 1)); else bad=$((bad + 1)); fi
done < <(find "$DIR" -type f -name '*.md' | LC_ALL=C sort)
[ "$bad" -eq 0 ] || exit 1
mkdir -p "$OUT" || exit 2
cp -R "$STAGE"/. "$OUT"/ || exit 2
exit 0
