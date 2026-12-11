#!/bin/bash
# Watcher gate: models per role, factory config and prompt templates.
# Part of the watcher gate tests (lib-watcher-gate-test.sh has the shared setup); runs on its own.
#
#   scripts/test-watcher-gate-models.sh
. "$(dirname "$0")/lib-watcher-gate-test.sh"

# models per role.
two_issues
setup mod0
out=$(run_gate mod0 --dry-run 2>&1)
check "models: dry-run sweep shows --model from the default" grep -q 'would start a watcher run.*(--model claude-sonnet-5-5)' <<< "$out"
cp "$TMP/response.json" "$TMP/two.json"; cp "$TMP/no-sweep.json" "$TMP/response.json"
setup mod0u
pr 1 dev/acm-1-behind false BEHIND SUCCESS > "$TMP/prs-mod.json" 2>/dev/null; echo "[$(cat "$TMP/prs-mod.json")]" > "$TMP/prs-mod.json"
out=$(PRS_FILE="$TMP/prs-mod.json" run_gate mod0u --dry-run 2>&1)
check "models: dry-run upkeep shows --model" grep -q 'would start a PR upkeep run.*(--model claude-sonnet-5-5)' <<< "$out"
fin_response "In Review" '[]'
fin_setup mod0f
out=$(run_gate mod0f --dry-run 2>&1)
check "models: dry-run finish shows --model" grep -q 'would start a finish run.*(--model claude-sonnet-5-5)' <<< "$out"

cp "$TMP/two.json" "$TMP/response.json"
setup mod1
run_gate mod1
check "models: real launch passes --model" grep -qx -- '--model' "$TMP/mod1/claude-head.args"
check "models: no --effort by default" bash -c "! grep -qx -- '--effort' '$TMP/mod1/claude-head.args'"
check "models: launch keeps --permission-mode auto" grep -qx -- 'auto' "$TMP/mod1/claude-head.args"
check "models: prompt names the models file, not a model" grep -q 'models.json' "$TMP/mod1/claude-head.prompt"
check "models: implementer default for S" [ "$(impl_model mod1 ACM-1)" = claude-sonnet-5-5 ]

# a size override applies to S only, in the same run as an M issue
setup mod2
set_override mod2 'by_size:
  S: { implementer: { model: claude-haiku-5-5 } }'
run_gate mod2
check "models: S issue gets the size override" [ "$(impl_model mod2 ACM-1)" = claude-haiku-5-5 ]
check "models: M issue in the same run keeps the default" [ "$(impl_model mod2 ACM-2)" = claude-sonnet-5-5 ]
check "models: alias is set for the subagent" [ "$(jq -r '.issues["ACM-1"].roles.implementer.alias' "$(mod_models mod2)")" = haiku ]
check "models: gate maps the haiku alias to the model" [ "$(cut -d' ' -f1 "$TMP/mod2/claude-head.env")" = claude-haiku-5-5 ]

# a different orchestrator (and effort) in the override applies on the next tick with no commit
setup mod3
out=$(run_gate mod3 --dry-run 2>&1)
check "models: before the override" grep -q -- '--model claude-sonnet-5-5)' <<< "$out"
set_override mod3 'roles:
  orchestrator: { model: claude-opus-5-5, effort: high }'
out=$(run_gate mod3 --dry-run 2>&1)
check "models: override changes the dry-run --model and --effort" grep -q -- '(--model claude-opus-5-5 --effort high)' <<< "$out"
run_gate mod3
check "models: override reaches the launch line" grep -qx -- 'claude-opus-5-5' "$TMP/mod3/claude-head.args"
check "models: effort reaches the launch line" grep -qx -- 'high' "$TMP/mod3/claude-head.args"

# bad overrides: one log line, last good config kept, no half-resolved launch
# badyaml runs the whole sequence (good tick, two bad ticks); the other cases differ only in what the validation says,
# so each runs the gate once after setup and checks the logged reason.
bad_override_once() {  # bad_override_once <name> <yaml> <expected log fragment>
  setup "$1"
  set_override "$1" "$2"
  run_gate "$1"
  check "models ($1): log says why" grep -q "models:.*$3" "$TMP/$1/logs/gate.log"
}
bad_override() {  # bad_override <name> <yaml> <expected log fragment>
  setup "$1"
  run_gate "$1"                                    # good tick first: becomes the last good config
  rm -f "$TMP/$1/claude-head.args"
  set_override "$1" "$2"
  rm -f "$TMP/$1/state/last-launch"
  run_gate "$1"; rm -f "$TMP/$1/state/last-launch"; run_gate "$1"
  check "models ($1): one log line across two ticks" [ "$(grep -c 'models:' "$TMP/$1/logs/gate.log")" = 1 ]
  check "models ($1): log says why" grep -q "models:.*$3.*keeping the last good config" "$TMP/$1/logs/gate.log"
  check "models ($1): launches with the last good model" grep -qx -- 'claude-sonnet-5-5' "$TMP/$1/claude-head.args"
}
bad_override badyaml 'roles: [unclosed' 'models.local.yaml'
bad_override_once badrole 'roles:
  janitor: { model: claude-sonnet-5-5, profile: direct }' 'unknown role janitor'
bad_override_once badmodel 'roles:
  reviewer: { model: "" }' 'role reviewer: model is empty'
bad_override_once badprofile 'roles:
  reviewer: { profile: gateway }' 'unknown profile'
bad_override_once badsize 'by_size:
  XL: { implementer: { model: claude-opus-5-5 } }' 'by_size key'

# no last good config and an invalid override: fall back to the checked-in file alone
setup modf
set_override modf 'roles:
  janitor: { model: x, profile: direct }'
run_gate modf
check "models: invalid override with no last good uses the default file" grep -q 'using factory-models.yaml alone' "$TMP/modf/logs/gate.log"
check "models: ...and still launches on the default" grep -qx -- 'claude-sonnet-5-5' "$TMP/modf/claude-head.args"

# the checked-in default itself invalid and nothing cached: no launch at all
setup modn
echo 'roles: {}' > "$TMP/modn/seed/factory-models.yaml"
git -C "$TMP/modn/seed" commit -qam bad && git -C "$TMP/modn/seed" push -q origin HEAD:main
git -C "$CHECKOUT" fetch -q origin
run_gate modn
check "models: invalid default and no last good: no launch" [ ! -f "$TMP/modn/claude-head.args" ]
check "models: ...and it is logged" grep -q 'no usable config, no run started' "$TMP/modn/logs/gate.log"

# two models in one family within one run cannot both be named by alias: refuse, don't half-resolve
setup modc
set_override modc 'by_size:
  S: { implementer: { model: claude-sonnet-4-6 } }'
run_gate modc
check "models: conflicting models for one alias: no launch" [ ! -f "$TMP/modc/claude-head.args" ]
check "models: ...and it is logged once" [ "$(grep -c 'one model per family' "$TMP/modc/logs/gate.log")" = 1 ]
cp "$TMP/no-sweep.json" "$TMP/response.json"

# no usable factory.yaml and no last good config: no run, exit 0, one log line; a good one logs the project
setup fcfg
git -C "$TMP/fcfg/seed" rm -q factory.yaml && git -C "$TMP/fcfg/seed" commit -qm nocfg && git -C "$TMP/fcfg/seed" push -q origin HEAD:main
git -C "$CHECKOUT" fetch -q origin && rm -f "$CHECKOUT/factory.yaml"   # neither origin/main nor the checkout has one
run_gate fcfg; RC=$?
check "factory config: none usable: exit 0" [ $RC = 0 ]
check "factory config: none usable: no run started" [ ! -f "$TMP/fcfg/claude-head" ]
check "factory config: none usable: one problem line" [ "$(grep -c 'factory.yaml: not found' "$TMP/fcfg/logs/gate.log")" = 1 ]
setup fcok
run_gate fcok
check "factory config: loaded project is logged" grep -q 'config: loaded project acme' "$TMP/fcok/logs/gate.log"

# prompt templates. The task prompt and the procedures are rendered per run; a template that does not
# render (unknown variable) starts no run, is logged once and notified; the previous render for the same config is used.
cat > "$TMP/work.json" <<'EOF'
{"data":{"issues":{"nodes":[{"identifier":"ACM-1","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"Ready to implement"},"labels":{"nodes":[]},"inverseRelations":{"nodes":[]}}]}}}
EOF
cp "$TMP/work.json" "$TMP/response.json"
setup tplok
run_gate tplok
check "templates: the task prompt is rendered from the config" grep -qx 'prompt Acme' "$TMP/tplok/claude-head.prompt"
check "templates: the run gets its own rendered procedures directory" [ -f "$(ls -d "$TMP"/tplok/logs/run-*.procedures | head -n 1)/sweep-task.md" ]

# a separate engine clone (Bullet Farm): the project repo has no templates and no factory-models.yaml; the engine's are used,
# a project template of the same name wins, the engine is fetched each tick, and the rendered paths point at the engine.
setup eng1
git -C "$TMP/eng1/seed" rm -q -r factory factory-models.yaml
git -C "$TMP/eng1/seed" commit -qm "engine files moved out" && git -C "$TMP/eng1/seed" push -q origin HEAD:main
git -C "$CHECKOUT" fetch -q origin
git init -q --bare -b main "$TMP/eng1/engine-origin.git"
git clone -q "$TMP/eng1/engine-origin.git" "$TMP/eng1/engine" 2>/dev/null
mkdir -p "$TMP/eng1/engine/factory/prompts"
echo 'engine prompt {{project.name}} {{derived.engine_dir}} {{derived.engine_ref}}' > "$TMP/eng1/engine/factory/prompts/sweep-task.md"
echo engine-upkeep > "$TMP/eng1/engine/factory/prompts/upkeep-task.md"
echo engine-finish > "$TMP/eng1/engine/factory/prompts/finish-task.md"
cp "$ROOT/factory-models.yaml" "$TMP/eng1/engine/factory-models.yaml"
git -C "$TMP/eng1/engine" add -A && git -C "$TMP/eng1/engine" commit -qm engine && git -C "$TMP/eng1/engine" push -q origin HEAD:main
export ACME_ENGINE="$TMP/eng1/engine"
run_gate eng1
check "engine: the run starts with the engine's templates and models" grep -qx "engine prompt Acme $TMP/eng1/engine origin/main" "$TMP/eng1/claude-head.prompt"
# the engine moves on (pushed from another clone); the next tick fetches it.
git clone -q "$TMP/eng1/engine-origin.git" "$TMP/eng1/engine2" 2>/dev/null
echo 'engine prompt v2 {{project.name}}' > "$TMP/eng1/engine2/factory/prompts/sweep-task.md"
git -C "$TMP/eng1/engine2" commit -qam "engine v2" && git -C "$TMP/eng1/engine2" push -q origin HEAD:main
rm -f "$TMP/eng1/claude-head.prompt" "$TMP/eng1/state/last-launch"
run_gate eng1
check "engine: the next tick fetches the engine clone" grep -qx 'engine prompt v2 Acme' "$TMP/eng1/claude-head.prompt"
# a template of the same name in the project's own prompts dir wins over the engine's.
mkdir -p "$TMP/eng1/seed/factory/prompts"
echo 'project prompt {{project.name}}' > "$TMP/eng1/seed/factory/prompts/sweep-task.md"
git -C "$TMP/eng1/seed" add -A && git -C "$TMP/eng1/seed" commit -qm "project override" && git -C "$TMP/eng1/seed" push -q origin HEAD:main
git -C "$CHECKOUT" fetch -q origin
rm -f "$TMP/eng1/claude-head.prompt" "$TMP/eng1/state/last-launch"
run_gate eng1
check "engine: a template in the project's own prompts dir overrides the engine's" grep -qx 'project prompt Acme' "$TMP/eng1/claude-head.prompt"
unset ACME_ENGINE

setup eng3
git -C "$TMP/eng3/seed" rm -q -r factory factory-models.yaml
git -C "$TMP/eng3/seed" commit -qm "engine files moved out" && git -C "$TMP/eng3/seed" push -q origin HEAD:main
git -C "$CHECKOUT" fetch -q origin
run_gate eng3
check "engine: no engine and nothing in the project: no run starts" [ ! -f "$TMP/eng3/claude-head" ]

setup tplbad
echo 'bad {{nope.x}}' > "$TMP/tplbad/seed/factory/prompts/bad.md"
git -C "$TMP/tplbad/seed" add -A && git -C "$TMP/tplbad/seed" commit -qm bad && git -C "$TMP/tplbad/seed" push -q origin HEAD:main
git -C "$CHECKOUT" fetch -q origin
# a notifier for these two commands only; the shared fake (OSASCRIPT_BIN, exported by the shared setup) stays for the tests after
printf '#!/bin/bash\necho notified >> "%s"\n' "$TMP/tplbad/notified" > "$TMP/tplbad-osascript"; chmod +x "$TMP/tplbad-osascript"
OSASCRIPT_BIN="$TMP/tplbad-osascript" run_gate tplbad; OSASCRIPT_BIN="$TMP/tplbad-osascript" run_gate tplbad
check "templates: an unknown variable starts no run" [ ! -f "$TMP/tplbad/claude-head" ]
check "templates: ...logged with file and line" grep -q 'template error: bad.md:1: unknown variable nope.x' "$TMP/tplbad/logs/gate.log"
check "templates: ...logged once across ticks" [ "$(grep -c 'unknown variable nope.x' "$TMP/tplbad/logs/gate.log")" = 1 ]
check "templates: ...and notified once" [ "$(wc -l < "$TMP/tplbad/notified" 2>/dev/null | tr -d ' ')" = 1 ]

# BUL-29: a template error while the installed scripts differ from origin/main: one line with the update command
setup tplout
mkdir -p "$TMP/tplout/seed/scripts"; echo '# a different render-prompt.sh' > "$TMP/tplout/seed/scripts/render-prompt.sh"
echo 'bad {{nope.x}}' > "$TMP/tplout/seed/factory/prompts/bad.md"
git -C "$TMP/tplout/seed" add -A && git -C "$TMP/tplout/seed" commit -qm "bad and new scripts" && git -C "$TMP/tplout/seed" push -q origin HEAD:main
git -C "$CHECKOUT" fetch -q origin
run_gate tplout; run_gate tplout
check "outdated scripts: the template error is logged" grep -q 'template error: bad.md:1: unknown variable nope.x' "$TMP/tplout/logs/gate.log"
check "outdated scripts: one line says which file differs and gives the update command, once across ticks" \
  [ "$(grep -c "installed scripts differ from origin/main (render-prompt.sh).*install-watcher-gate.sh" "$TMP/tplout/logs/gate.log")" = 1 ]
check "outdated scripts: the template error is kept for the doctor" grep -q 'unknown variable nope.x' "$TMP/tplout/state/render-error-seen"
# the templates are fixed: the stale error file is cleared even though the render is cached as good
git -C "$TMP/tplout/seed" rm -q factory/prompts/bad.md && git -C "$TMP/tplout/seed" commit -qm "fix" && git -C "$TMP/tplout/seed" push -q origin HEAD:main
git -C "$CHECKOUT" fetch -q origin
run_gate tplout
check "outdated scripts: a good render removes the error file" [ ! -e "$TMP/tplout/state/render-error-seen" ]
# the error comes back (cached ok marker for the earlier hash exists only for the fixed templates): a stale file is cleared on the cached path
printf 'stale:1: gone\n' > "$TMP/tplout/state/render-error-seen"
run_gate tplout
check "templates: a stale error file is cleared when the render is already known good" [ ! -e "$TMP/tplout/state/render-error-seen" ]

setup tpfb
run_gate tpfb
echo 'bad {{nope.x}}' > "$TMP/tpfb/seed/factory/prompts/bad.md"
git -C "$TMP/tpfb/seed" add -A && git -C "$TMP/tpfb/seed" commit -qm bad && git -C "$TMP/tpfb/seed" push -q origin HEAD:main
git -C "$CHECKOUT" fetch -q origin
rm -f "$TMP/tpfb/state/last-launch" "$TMP/tpfb/claude-head.prompt"
NOTIFY_BEFORE=$(grep -c '^notify ' "$EVENTS")
run_gate tpfb
check "templates: ...the failure reached the (fake) notifier" [ "$(grep -c '^notify ' "$EVENTS")" -gt "$NOTIFY_BEFORE" ]
check "templates: a failed render falls back to the previous render for the same config" grep -qx 'prompt Acme' "$TMP/tpfb/claude-head.prompt"
check "templates: ...and says so" grep -q 'using the previous render for this config' "$TMP/tpfb/logs/gate.log"

finish_tests
