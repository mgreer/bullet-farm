#!/bin/bash
# Tests for the strict template renderer and the real templates: syntax and strictness of
# render-prompt.sh, every template in factory/prompts renders with the Acme config, and the second
# fixture project (scripts/fixtures/harbor) renders its own names with none of Acme's left.
#
#   scripts/test-render-prompt.sh
set -uo pipefail

SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPTS/.." && pwd)"
RENDER="$SCRIPTS/render-prompt.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/render-prompt-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
FAILS=0
check() {  # check <description> <command...>
  local desc=$1; shift
  if "$@"; then echo "ok   $desc"; else echo "FAIL $desc"; FAILS=$((FAILS + 1)); fi
}

# The validated configs (defaults filled in) come from the loader, as in the gate.
. "$SCRIPTS/factory-config.sh"
config_json() {  # config_json <yaml> <out>
  _factory_config_check "$1" | sed -n 2p > "$2"
  [ -s "$2" ]
}
config_json "$ROOT/scripts/fixtures/acme.factory.yaml" "$TMP/fw.json"; check "Acme config loads" [ -s "$TMP/fw.json" ]
config_json "$SCRIPTS/fixtures/harbor/factory.yaml" "$TMP/harbor.json"; check "fixture config loads" [ -s "$TMP/harbor.json" ]

render() {  # render <template text> [renderer options]: text on stdout, messages on stderr
  local t=$1; shift
  printf '%s' "$t" > "$TMP/t.md"
  "$RENDER" --config "$TMP/fw.json" --template "$TMP/t.md" --dummy "$@"
}
renders_as() { [ "$(render "$1" "${@:3}" 2>/dev/null; echo x)" = "$2"$'x' ]; }
fails_with() {  # fails_with <template> <message fragment>
  local out rc
  out=$(render "$1" 2>&1 >/dev/null); rc=$?
  [ $rc -ne 0 ] && printf '%s' "$out" | grep -qF -- "$2"
}

# ---- syntax ----
check "a variable is replaced"                       renders_as 'a {{project.name}} b' 'a Acme b'
check "spaces inside the braces are allowed"         renders_as '{{ project.name }}' 'Acme'
check "a list is joined by ', '"                     renders_as '{{tracker.labels.agent_roles}}' 'implementer, reviewer, verifier, upkeep'
check "shorthand and config.* are the same value"    renders_as '{{tracker.team_key}}{{config.tracker.team_key}}' 'ACMACM'
check "each repeats the block"                       renders_as '{{#each config.areas}}[{{this}}]{{/each}}' '[web][ingest][db][infra][factory]'
check "if keeps the block when the value is set"     renders_as '{{#if tracker.workspace_url}}url{{/if}}' 'url'
check "if drops the block when the value is not set" renders_as 'a{{#if paths.nope}}x{{/if}}b' 'ab'
check "\\{{ is a literal {{"                         renders_as '\{{literal}}' '{{literal}}'
check "<angle brackets> are left alone"              renders_as 'run <run ID> on <branch>' 'run <run ID> on <branch>'
check "text without tags is unchanged, newlines too" renders_as $'one\n\ntwo\n' $'one\n\ntwo\n'
check "derived values"                               renders_as '{{derived.issue_id_pattern}} {{derived.owner}} {{derived.agent_labels}}' 'ACM-<n> Alex agent:implementer, agent:reviewer, agent:verifier, agent:upkeep'
check "run values come from the options"             renders_as '{{run.id}} {{run.kind}} {{run.procedures_dir}}' 'w-1 finish /p' --run-id w-1 --run-kind finish --procedures-dir /p

# ---- strictness ----
check "an unknown variable fails, with file and line"  fails_with $'ok\n{{nope.x}}' 't.md:2: unknown variable nope.x'
check "a null variable fails"                          fails_with '{{tracker.workspace_name.zzz}}' 'unknown variable'
check "a map is not a value"                           fails_with '{{tracker.labels}}' 'is a map'
check "an unclosed each fails"                         fails_with $'x\n{{#each config.areas}}a' 'unclosed {{#each config.areas}}'
check "an unclosed if fails"                           fails_with '{{#if project.name}}a' 'unclosed {{#if project.name}}'
check "a close with no open block fails"               fails_with 'a{{/each}}' 'unexpected {{/each}}'
check "a crossed close fails"                          fails_with '{{#if project.name}}{{#each config.areas}}{{/if}}{{/each}}' 'unexpected {{/if}}'
check "each over a non-list fails"                     fails_with '{{#each project.name}}{{this}}{{/each}}' 'needs a list'
check "each over a missing value fails"                fails_with '{{#each nope}}{{this}}{{/each}}' 'needs a list'
check "nested each fails"                              fails_with '{{#each config.areas}}{{#each config.areas}}{{/each}}{{/each}}' 'cannot be nested'
check "a stray {{ with no }} fails"                    fails_with $'a\nb {{ c' 't.md:2: unclosed {{'
check "a bad tag fails"                                fails_with '{{a b}}' 'bad tag'
check "a run variable that was not given fails"        bash -c "printf '{{run.id}}' > '$TMP/t.md'; ! '$RENDER' --config '$TMP/fw.json' --template '$TMP/t.md' 2>/dev/null"

# ---- the directory mode renders everything first, so a failure writes nothing ----
mkdir -p "$TMP/tpl/sub"; echo 'ok {{project.name}}' > "$TMP/tpl/a.md"; echo 'bad {{nope}}' > "$TMP/tpl/sub/b.md"
"$RENDER" --config "$TMP/fw.json" --dir "$TMP/tpl" --out "$TMP/out1" --dummy 2>"$TMP/err1"; RC=$?
check "dir mode: a failing template fails the render"  [ $RC = 1 ]
check "dir mode: ...names the file and line"           grep -q 'sub/b.md:1: unknown variable nope' "$TMP/err1"
check "dir mode: ...and writes no output"              [ ! -e "$TMP/out1/a.md" ]
echo 'fine' > "$TMP/tpl/sub/b.md"
"$RENDER" --config "$TMP/fw.json" --dir "$TMP/tpl" --out "$TMP/out2" --dummy; RC=$?
check "dir mode: good templates render, subdirectories kept" bash -c '[ "$1" = 0 ] && [ "$(cat "$2/a.md")" = "ok Acme" ] && [ -f "$2/sub/b.md" ]' _ "$RC" "$TMP/out2"

# ---- the real templates ----
TPL="$ROOT/factory/prompts"
"$RENDER" --config "$TMP/fw.json" --dir "$TPL" --out "$TMP/fw-out" --run-id w-test --run-kind sweep --procedures-dir /RUN/procedures 2>"$TMP/fw-err"; RC=$?
check "every template renders with the Acme config" [ $RC = 0 ]
for f in sweep-task finish-task upkeep-task watcher implement-issue finish-issue pr-upkeep rules agents/implementer agents/planner agents/reviewer agents/ui-reviewer agents/verifier; do
  check "template exists and rendered: $f.md" [ -s "$TMP/fw-out/$f.md" ]
done
check "no template syntax is left in the rendered files" bash -c "! grep -rn '{{\|}}' '$TMP/fw-out'"
check "Acme render: task prompt names the repo, bot prefix and rendered procedures" \
  bash -c "grep -q '/srv/acme/checkout' '$TMP/fw-out/sweep-task.md' && grep -q 'cat /RUN/procedures/watcher.md' '$TMP/fw-out/sweep-task.md'"
check "Acme render: the engine rules keep rule 11 and the labels" \
  bash -c "grep -q 'Never create an issue in, or move one into, Ready to implement' '$TMP/fw-out/rules.md' && grep -q 'agent:implementer' '$TMP/fw-out/rules.md'"
for f in rules implement-issue finish-issue pr-upkeep agents/implementer agents/reviewer; do
  check "After merging is required in $f.md" grep -q 'After merging' "$TMP/fw-out/$f.md"
done
check "After merging: rules name Nothing to do, exact commands and the unknown case" \
  bash -c "grep -q 'Nothing to do' '$TMP/fw-out/rules.md' && grep -q 'exact command' '$TMP/fw-out/rules.md' && grep -q 'cannot tell' '$TMP/fw-out/rules.md'"
check "After merging: the PR template has the section" grep -q '^## After merging' "$ROOT/.github/pull_request_template.md"
check "CLAUDE.md holds no engine rules (workflow, numbered rules, labels, watcher)" \
  bash -c "! grep -qE '^## The workflow|^### Labels|^### The watcher|^### Agent roles|^1\. \*\*Spec-first' '$ROOT/CLAUDE.md'"
check "rules.md has the engine rules" \
  bash -c "grep -q '^## The workflow' '$TPL/rules.md' && grep -q '^### Labels' '$TPL/rules.md' && grep -q '^### The watcher' '$TPL/rules.md'"

check "implementer resolves a conflict, asks or fails only when it cannot, and never rebases" \
  bash -c "grep -q 'Merge conflicts' '$TMP/fw-out/implement-issue.md' && grep -q 'resolve each conflicted file' '$TMP/fw-out/implement-issue.md' && grep -q 'report \`QUESTION\`' '$TMP/fw-out/implement-issue.md' && grep -q 'Never rebase and never force-push' '$TMP/fw-out/implement-issue.md' && grep -q 'reviewer pass covers the resolution diff' '$TMP/fw-out/implement-issue.md' && ! grep -q 'and report \`FAILED\`)' '$TMP/fw-out/implement-issue.md' && ! grep -q 'is still \`FAILED\`' '$TMP/fw-out/implement-issue.md'"
check "upkeep hand-off lists decisions and no longer offers retry upkeep" \
  bash -c "grep -q 'each decision' '$TMP/fw-out/pr-upkeep.md' && ! grep -q '\"Move back to Ready to implement to retry upkeep\"' '$TMP/fw-out/pr-upkeep.md' && grep -q 'resolves only small mechanical' '$TMP/fw-out/pr-upkeep.md'"

# ---- the sweep's issue limit and ports (BUL-38) ----
sweep_with() {  # sweep_with <limit> <ports json>: the rendered watcher.md on stdout
  jq -c --argjson m "$1" --argjson p "$2" '.limits.max_issues_per_run = $m | .commands.dev.parallel_ports = $p' "$TMP/fw.json" > "$TMP/lim.json"
  "$RENDER" --config "$TMP/lim.json" --template "$TPL/watcher.md" --dummy
}
has() { printf '%s' "$1" | grep -qE -- "$2"; }
check "sweep limit: the example config gives 3 and ports 5201, 5202, 5203" \
  bash -c "grep -q 'until \*\*3\*\* are picked' '$TMP/fw-out/watcher.md' && grep -q 'one port each from 5201, 5202, 5203' '$TMP/fw-out/watcher.md'"
OUT=$(sweep_with 2 '[1,2,3]'); check "sweep limit: a limit of 2 with three ports gives 2" has "$OUT" 'until \*\*2\*\* are picked'
OUT=$(sweep_with 3 '[7001,7002]'); check "sweep limit: a limit of 3 with two ports gives 2" has "$OUT" 'until \*\*2\*\* are picked'
check "sweep ports: custom ports are named" has "$OUT" 'one port each from 7001, 7002'
check "sweep ports: 5201-5203 do not appear with custom ports" bash -c '! printf "%s" "$1" | grep -qE "520[123]"' _ "$OUT"
OUT=$(sweep_with 4 '[]'); check "sweep limit: no ports, the configured limit applies" has "$OUT" 'until \*\*4\*\* are picked'
check "sweep ports: no ports, none is named" bash -c '! printf "%s" "$1" | grep -qE "one port each|520[123]"' _ "$OUT"

# ---- the optional UI review (off by default, tunable) ----
check "ui_review defaults: off, 4 screenshots, 1280 px, 6 findings, advisory" \
  bash -c "jq -e '.ui_review.enabled == false and .ui_review.max_screenshots == 4 and .ui_review.max_image_width == 1280 and .ui_review.max_findings == 6 and .ui_review.blocking == false and .ui_review.design_docs == []' '$TMP/fw.json' >/dev/null"
check "UI review off: the procedure has no UI review step" bash -c "! grep -q 'UI review' '$TMP/fw-out/implement-issue.md' && ! grep -q 'UI review' '$TMP/fw-out/finish-issue.md'"
jq '.ui_review.enabled = true | .ui_review.max_screenshots = 2 | .ui_review.max_image_width = 800 | .ui_review.design_docs = ["docs/design.md"]' "$TMP/fw.json" > "$TMP/ui.json"
"$RENDER" --config "$TMP/ui.json" --dir "$TPL" --out "$TMP/ui-out" --run-id w-test --run-kind sweep --procedures-dir /RUN/procedures 2>"$TMP/ui-err"; RC=$?
check "UI review on: every template renders" [ $RC = 0 ]
check "UI review on: the procedure carries the tuned limits" \
  bash -c "grep -q 'UI review (optional' '$TMP/ui-out/implement-issue.md' && grep -q 'sips -Z 800' '$TMP/ui-out/implement-issue.md' && grep -q 'at most \*\*2\*\*' '$TMP/ui-out/implement-issue.md' && grep -q 'UI review' '$TMP/ui-out/finish-issue.md'"
check "UI review on: the agent file names its limits and design docs" \
  bash -c "grep -q 'at most \*\*2\*\*' '$TMP/ui-out/agents/ui-reviewer.md' && grep -q 'docs/design.md' '$TMP/ui-out/agents/ui-reviewer.md'"
check "UI review agent is screenshots only: no browser or Bash tool" bash -c "grep -q '^tools: Read, Grep, Glob$' '$TPL/agents/ui-reviewer.md'"

# ---- the second project: its own names, none of Acme's ----
"$RENDER" --config "$TMP/harbor.json" --dir "$TPL" --out "$TMP/h-out" --run-id w-test --run-kind sweep --procedures-dir /RUN/procedures 2>"$TMP/h-err"; RC=$?
check "every template renders with the fixture project's config" [ $RC = 0 ]
LEFT=$(grep -rniE 'acme|\bACM\b|Alex|Mike|Marin|🤖|Ready to implement|Needs action|In Progress|In Review|CI OK|agent:|needs-human|agent-question|parallel-safe|/Users/' "$TMP/h-out" | cut -c1-160)
check "fixture render: no Acme names left" [ -z "$LEFT" ]
[ -n "$LEFT" ] && printf '%s\n' "$LEFT" | head -n 10
check "fixture render: its own team key, owner, status, label and bot prefix appear" \
  bash -c "grep -q 'HBR-' '$TMP/h-out/implement-issue.md' && grep -q 'Jane' '$TMP/h-out/rules.md' && grep -q 'Approved' '$TMP/h-out/rules.md' && grep -q 'bot-active' '$TMP/h-out/implement-issue.md' && grep -q '\[bot\]' '$TMP/h-out/implement-issue.md' && grep -q 'who:implementer' '$TMP/h-out/implement-issue.md'"
check "fixture render: no watcher-log instruction" bash -c "! grep -q 'Watcher log' '$TMP/h-out/implement-issue.md'"

# ---- the engine's location ----
check "derived.engine_dir/engine_ref default to the project's repo and default branch" \
  renders_as '{{derived.engine_dir}} {{derived.engine_ref}}' "$(jq -r '.project.repo_path' "$TMP/fw.json") origin/$(jq -r '.project.default_branch' "$TMP/fw.json")"
check "--engine-dir and --engine-ref set derived.engine_dir and engine_ref" \
  renders_as 'git -C {{derived.engine_dir}} show {{derived.engine_ref}}:scripts/x.sh' 'git -C /srv/bullet-farm show origin/main:scripts/x.sh' --engine-dir /srv/bullet-farm --engine-ref origin/main
"$RENDER" --config "$TMP/fw.json" --dir "$TPL" --out "$TMP/e-out" --dummy --engine-dir /srv/bullet-farm --engine-ref origin/main 2>/dev/null
check "the templates fetch scripts from the engine repo" \
  bash -c "grep -q 'git -C /srv/bullet-farm show origin/main:scripts/linear-write.sh' '$TMP/e-out/implement-issue.md' && grep -q 'git -C /srv/bullet-farm show origin/main:scripts/rescue-worktree.sh' '$TMP/e-out/implement-issue.md'"
check "no template still reads scripts from the project's default branch" bash -c "! grep -rE 'git show origin/[^ ]*:scripts/' '$ROOT/factory/prompts'"

# ---- no ticket citations or leftovers in the templates ----
check "no template cites a numbered ticket (only the generic -123 example)" \
  bash -c "! grep -rnE '(team_key\}\}|\b[A-Z]{2,6})-[0-9]+' '$ROOT/factory/prompts' | grep -vE '(team_key\}\}|[A-Z]{2,6})-123\b' | grep -E '(team_key\}\}|\b[A-Z]{2,6})-[0-9]+' | grep -vE 'UTF-8|SHA-|ISO-'"
check "fixture render: no numbered ticket other than the generic example" \
  bash -c "! grep -rnoE 'HBR-[0-9]+' '$TMP/h-out' | grep -v 'HBR-123'"
check "no template mentions the notes sync, the desktop scheduled task or the old gate test" \
  bash -c "! grep -rniE 'notes sync|desktop (scheduled )?task|scheduled task|test-watcher-gate\.sh' '$ROOT/factory/prompts'"

echo
if [ $FAILS = 0 ]; then echo "all passed"; else echo "$FAILS failed"; exit 1; fi
