#!/bin/bash
# Tests for factory init and factory-detect.sh: detected defaults, the questions, the first install, init twice, settings.json merge.
# Part of the factory init and doctor tests (lib-factory-cli-test.sh has the shared setup); runs on its own.
#
#   scripts/test-factory-init.sh
. "$(dirname "$0")/lib-factory-cli-test.sh"

# ---- init with no factory.yaml: a starter is written; unfilled values stop it ----
OUT=$("$FACTORY" init --project "$REPO" --from-working-tree --name Demo --slug demo 2>&1); RC=$?
check "init: a starter factory.yaml is written, then init stops for CHANGE-ME values" "$([ $RC -eq 1 ] && [ -f "$CFG" ] && has "$OUT" 'CHANGE-ME'; echo $?)"
check "init: nothing was installed before the config was complete" "$([ ! -e "$HOME/Library/LaunchAgents" ]; echo $?)"
rm -f "$CFG"

# ---- init asks (BUL-72): detected defaults, a team list, commands guessed from the repo ----
mkfx() {  # mkfx <name>: a throwaway repo with an origin URL and a default branch
  git init -q -b main "$T/$1"; git -C "$T/$1" remote add origin "git@github.com:owner/$1.git"
  git -C "$T/$1" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
}
mkfx nodefx; echo '{"scripts":{"test":"vitest run","lint":"eslint ."}}' > "$T/nodefx/package.json"; : > "$T/nodefx/pnpm-lock.yaml"
mkfx pyfx; printf '[project]\nname="x"\n[tool.pytest.ini_options]\n[tool.ruff]\n' > "$T/pyfx/pyproject.toml"; : > "$T/pyfx/uv.lock"
mkfx emptyfx
D=$("$SCRIPTS/factory-detect.sh" --project "$T/nodefx")
check "detect: a node repo (pnpm) gives install, test and lint, the repo and the branch" "$([ "$(jq -r '[.name, .github, .default_branch, .commands.install, .commands.test, .commands.lint] | join("|")' <<< "$D")" = 'nodefx|owner/nodefx|main|pnpm install --frozen-lockfile|pnpm test|pnpm run lint' ]; echo $?)"
D=$("$SCRIPTS/factory-detect.sh" --project "$T/pyfx")
check "detect: a python repo (uv) gives install, test and lint" "$([ "$(jq -r '[.commands.install, .commands.test, .commands.lint] | join("|")' <<< "$D")" = 'uv sync|uv run pytest|uv run ruff check .' ]; echo $?)"
D=$("$SCRIPTS/factory-detect.sh" --project "$T/emptyfx")
check "detect: a repo with nothing to detect gives null commands" "$([ "$(jq -c '.commands' <<< "$D")" = '{"kind":"none","install":null,"test":null,"lint":null}' ]; echo $?)"
D=$("$SCRIPTS/factory-detect.sh" --project "$T/nodefx" --linear)
check "detect --linear: the teams and the owner come from the tracker (stubbed)" "$([ "$(jq -r '[.linear.has_key, (.linear.teams | length), .linear.owner] | join("|")' <<< "$D")" = 'true|2|' ]; echo $?)"
D=$(STUB_NOKEY="nodefx-linear nodefx-linear-app nodefx-linear-app-client" "$SCRIPTS/factory-detect.sh" --project "$T/nodefx" --linear)
check "detect --linear: with no read key there are no teams" "$([ "$(jq -r '[.linear.has_key, (.linear.teams | length)] | join("|")' <<< "$D")" = 'false|0' ]; echo $?)"
loads() { ( . "$SCRIPTS/lib-factory-cli.sh"; fc_load "$1/factory.yaml" "$1" ) >/dev/null 2>&1; }
for fx in nodefx pyfx; do
  OUT=$(printf '\n\n\n\nNDE\nPat Doe\n\n\n\n\n' | STUB_NOKEY="$fx-linear $fx-linear-app $fx-linear-app-client" FACTORY_INIT_ASK=1 "$FACTORY" init --project "$T/$fx" --from-working-tree 2>&1); RC=$?
  check "init asks ($fx): accepting every default writes a config that loads, with no CHANGE-ME" "$([ -f "$T/$fx/factory.yaml" ] && ! grep -qi CHANGE-ME "$T/$fx/factory.yaml" && loads "$T/$fx"; echo $?)"
  check "init asks ($fx): without the read key it shows how to add it, and stops there" "$([ $RC -eq 1 ] && has "$OUT" "security add-generic-password -s $fx-linear" && has "$OUT" 'Write it\?'; echo $?)"
done
check "init asks: the node config has the guessed commands" "$([ "$(yq '.commands.install[0]' "$T/nodefx/factory.yaml")" = 'pnpm install --frozen-lockfile' ] && [ "$(yq '.commands.packages[0].test' "$T/nodefx/factory.yaml")" = 'pnpm test' ] && [ "$(yq '.commands.packages[0].lint' "$T/nodefx/factory.yaml")" = 'pnpm run lint' ]; echo $?)"
check "init asks: the python config has the guessed commands" "$([ "$(yq '.commands.install[0]' "$T/pyfx/factory.yaml")" = 'uv sync' ] && [ "$(yq '.commands.packages[0].test' "$T/pyfx/factory.yaml")" = 'uv run pytest' ]; echo $?)"
OUT=$(printf '\n\n\n\nEMP\nPat Doe\nmake setup\n\n\n\n' | STUB_NOKEY="emptyfx-linear emptyfx-linear-app emptyfx-linear-app-client" FACTORY_INIT_ASK=1 "$FACTORY" init --project "$T/emptyfx" --from-working-tree 2>&1)
check "init asks: a repo with nothing to detect is asked for its commands" "$(has "$OUT" 'could not be guessed' && [ "$(yq '.commands.install[0]' "$T/emptyfx/factory.yaml")" = 'make setup' ] && [ "$(yq '.commands.packages' "$T/emptyfx/factory.yaml")" = null ] && ! grep -qi CHANGE-ME "$T/emptyfx/factory.yaml"; echo $?)"
mkfx teamfx
OUT=$(printf '\n\n\n\n2\nPat Doe\n\n\n\nn\n' | FACTORY_INIT_ASK=1 "$FACTORY" init --project "$T/teamfx" --from-working-tree 2>&1); RC=$?
check "init asks: with the key it lists the workspace's teams, asks for the owner (it is not guessed from the viewer), and writes nothing on 'n'" "$([ $RC -eq 1 ] && has "$OUT" '2\. OTH' && has "$OUT" 'Owner name: ' && has "$OUT" 'team_key: OTH' && [ ! -e "$T/teamfx/factory.yaml" ]; echo $?)"
mkfx flagfx
OUT=$("$FACTORY" init --project "$T/flagfx" --from-working-tree --name Flag --slug flagfx < /dev/null 2>&1); RC=$?
check "init: with flags and no terminal it does not ask and leaves CHANGE-ME as before" "$([ $RC -eq 1 ] && has "$OUT" 'CHANGE-ME' && ! has "$OUT" 'Press Enter' && grep -q 'CHANGE-ME' "$T/flagfx/factory.yaml" && ! grep -q '^commands' "$T/flagfx/factory.yaml"; echo $?)"
# YAML-special values, a repo with only a feature branch, weak python evidence, an ssh:// remote
git init -q -b feature-x "$T/oddfx"; git -C "$T/oddfx" remote add origin "ssh://git@github.com/owner/oddfx.git"
printf '[tool.black]\n# pytest is mentioned here only\n' > "$T/oddfx/pyproject.toml"
D=$("$SCRIPTS/factory-detect.sh" --project "$T/oddfx")
check "detect: no origin/HEAD and only a feature branch leaves the branch empty" "$([ "$(jq -r '.default_branch' <<< "$D")" = null ]; echo $?)"
check "detect: a ssh:// remote gives owner/repo" "$([ "$(jq -r '.github' <<< "$D")" = 'owner/oddfx' ]; echo $?)"
check "detect: python without a build section or declared pytest offers no commands" "$([ "$(jq -c '[.commands.install, .commands.test]' <<< "$D")" = '[null,null]' ]; echo $?)"
printf '[project]\nname="x"\n' > "$T/oddfx/pyproject.toml"
check "detect: pip install -e . only with a [project] or [build-system] table" "$([ "$("$SCRIPTS/factory-detect.sh" --project "$T/oddfx" | jq -r '.commands.install')" = 'pip install -e .' ]; echo $?)"
OUT=$(printf 'My: App\noddfx\n\nmain\nOTH\nPat "Q" Doe\n\n\n\n\n\n' | STUB_NOKEY="oddfx-linear oddfx-linear-app oddfx-linear-app-client" FACTORY_INIT_ASK=1 "$FACTORY" init --project "$T/oddfx" --from-working-tree 2>&1)
check "init asks: a name like 'My: App' is written as YAML and read back as is" "$([ "$(yq '.project.name' "$T/oddfx/factory.yaml" 2>/dev/null)" = 'My: App' ]; echo $?)"
rm -rf "$T/oddfx"
rm -rf "$T/nodefx" "$T/pyfx" "$T/emptyfx" "$T/teamfx" "$T/flagfx"

# ---- init needs the Linear read key first ----
OUT=$(STUB_NOKEY="demo-linear demo-linear-app demo-linear-app-client" "$FACTORY" init --project "$REPO" --from-working-tree --name Demo --slug demo --team-key DMO --owner "Pat Doe" --github owner/demo 2>&1); RC=$?
check "init: no read key in the Keychain stops it with the command to add one" "$([ $RC -eq 1 ] && has "$OUT" 'security add-generic-password -s demo-linear'; echo $?)"
[ $RC -eq 1 ] || echo "$OUT" | sed "s/^/     /"
check "init: ... before any launchd job was installed" "$([ ! -e "$HOME/Library/LaunchAgents" ]; echo $?)"

# ---- init, no terminal and no --yes: it lists the missing statuses and labels and creates none ----
# The gate install also installs the dashboard job. Its port is Mac-wide, from the registry's global: block: a free one here,
# so the test never depends on what is listening on the default port.
# BUL-41: with no gate on the Mac the first project gets the neutral factory dir, not its own state dir.
init_demo
OUT=$OUT1; RC=$RC1
check "init: a first run succeeds on a clean HOME" $RC
[ $RC -eq 0 ] || echo "$OUT" | sed "s/^/     /"
check "init: it lists the missing status and label" "$(has "$OUT" 'status: Needs action' && has "$OUT" 'label:  agent:upkeep'; echo $?)"
check "init: without --yes and a terminal it creates nothing" "$NOCREATE1"
OUT=$OUT2; RC=$RC2
check "init --yes with the app credentials alone (no personal key): works, lists what to create by hand, creates nothing" "$([ $RC -eq 0 ] && has "$OUT" 'status: Needs action' && has "$OUT" 'Create the ones listed above in Linear by hand' && [ "$NOCREATE2" -eq 0 ]; echo $?)"
OUT=$OUT3; RC=$RC3
check "init --yes: creates the missing status and label" "$([ $RC -eq 0 ] && grep -qx 'Needs action' "$STUB/states" && grep -qx 'agent:upkeep' "$STUB/labels"; echo $?)"

check "init: the factory dir, the project's state dir and the log dir exist" "$([ -d "$STATE" ] && [ -d "$STATE/projects/demo" ] && [ -d "$HOME/Library/Logs/demo-watcher" ]; echo $?)"
check "init: nothing is created in the project's own configured state dir" "$([ ! -e "$HOME/Library/Application Support/demo" ]; echo $?)"
check "init: the gate (named for no project) and board sync plists exist" "$([ -f "$HOME/Library/LaunchAgents/com.bulletfarm.watcher-gate.plist" ] && [ ! -e "$HOME/Library/LaunchAgents/com.demo.watcher-gate.plist" ] && [ -f "$HOME/Library/LaunchAgents/com.demo.board-sync.plist" ]; echo $?)"
check "init: the installed gate is the driver" "$([ -f "$STATE/factory-gate.sh" ] && [ -f "$STATE/watcher-gate.sh" ]; echo $?)"
check "init: the registry has the project with the default state dir" "$([ "$(yq '.projects[0].slug' "$STATE/projects.yaml")" = demo ] && [ "$(yq '.projects[0].state_dir' "$STATE/projects.yaml")" = null ]; echo $?)"
check "init: hook scripts are in the project" "$([ -x "$REPO/.claude/hooks/block-main-push.sh" ] && [ -x "$REPO/.claude/hooks/block-main-push.py" ] && [ -x "$REPO/.claude/hooks/stop-run-tests.sh" ]; echo $?)"
check "init: a new settings.json has the hook entries" "$(jq -e '.hooks.PreToolUse[0].hooks[0].command | test("block-main-push\\.sh$")' "$REPO/.claude/settings.json" >/dev/null; echo $?)"
engine_clone

# ---- doctor passes on a fresh init ----
tick    # stands in for a gate tick and a board sync run
OUT=$("$FACTORY" doctor --config "$CFG" 2>&1); RC=$?
check "doctor: exit 0 after init" "$([ $RC -eq 0 ]; echo $?)"
check "doctor: one line per check, thirteen checks" "$([ "$(grep -cE '^(ok|FAIL) +[0-9]+ ' <<< "$OUT")" -eq 13 ]; echo $?)"
JSON_OUT=$("$FACTORY" doctor --config "$CFG" --json 2>/dev/null); RC=$?
check "doctor --json: exit status is the same and the output is one valid array" "$([ $RC -eq 0 ] && jq -e 'type == "array"' <<< "$JSON_OUT" >/dev/null; echo $?)"
check "doctor --json: every check 1..13 is there with number, name, result, message and fix" "$(jq -e '[.[].number] == [range(1;14)] and all(.[]; (.name|length) > 0 and .result == "ok" and (.message|length) > 0 and has("fix") and .fix == null)' <<< "$JSON_OUT" >/dev/null; echo $?)"
check "doctor: no secret in the text or the JSON (the stub Keychain hands out key-for-<service>)" "$(! has "$OUT$JSON_OUT" 'key-for-'; echo $?)"
check "doctor 13: a Linear connector in Claude Code passes" "$(has "$OUT" '^ok +13 connector'; echo $?)"
[ $RC -eq 0 ] || echo "$OUT" | sed 's/^/     /'
# BUL-74: doctor says which credentials are in use (the stub Keychain has the client item, so the app credentials)
check "doctor 5: says the app credentials are in use and that they work" "$(has "$OUT" "ok +5 secrets.*using the app credentials 'demo-linear-app-client'"; echo $?)"
OUT5=$(STUB_NOKEY="demo-linear-app-client" "$FACTORY" doctor --config "$CFG" 2>&1)
check "doctor 5: a personal key with an app token (no client item) says so and still works" "$(has "$OUT5" "ok +5 secrets.*using the personal key 'demo-linear' for reads"; echo $?)"
OUT5=$(STUB_NOKEY="demo-linear" "$FACTORY" doctor --config "$CFG" 2>&1)
check "doctor 5: the app credentials alone (no personal key) pass, statuses and labels present" "$(has "$OUT5" "ok +5 secrets" && has "$OUT5" "ok +6 tracker"; echo $?)"

# ---- init twice changes nothing ----
snapshot() { { find "$HOME" "$REPO" -path "$REPO/.git" -prune -o -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256; cat "$STUB/states" "$STUB/labels"; wc -l < "$STUB/launchctl.log"; } 2>/dev/null; }
BEFORE=$(snapshot)
OUT=$("$FACTORY" init --project "$REPO" --from-working-tree --yes 2>&1); RC=$?
AFTER=$(snapshot)
check "init twice: the second run exits 0" $RC
check "init twice: no file, tracker item or launchd call changed" "$([ "$BEFORE" = "$AFTER" ]; echo $?)"
check "init twice: it says the jobs are already installed" "$(has "$OUT" 'already installed'; echo $?)"

# ---- doctor changes nothing ----
BEFORE=$(snapshot); "$FACTORY" doctor --config "$CFG" >/dev/null 2>&1; AFTER=$(snapshot)
check "doctor is read-only" "$([ "$BEFORE" = "$AFTER" ]; echo $?)"

# ---- an existing settings.json is never changed ----
printf '{"permissions":{"allow":["Bash(ls)"]}}\n' > "$REPO/.claude/settings.json"
BEFORE=$(shasum "$REPO/.claude/settings.json")
OUT=$("$FACTORY" init --project "$REPO" --from-working-tree --yes 2>&1)
check "init: an existing settings.json is left as it is" "$([ "$BEFORE" = "$(shasum "$REPO/.claude/settings.json")" ]; echo $?)"
check "init: ... and the diff it would make is printed" "$(has "$OUT" '^ *\+.*block-main-push'; echo $?)"
rm -f "$REPO/.claude/settings.json"; "$FACTORY" init --project "$REPO" --from-working-tree --yes >/dev/null 2>&1

# ---- BUL-54: the merged settings replace the old push guard entry ----
merged() { printf '%s' "$1" > "$T/m54.json"; ( . "$SCRIPTS/lib-factory-cli.sh"; fc_settings_merged "$T/m54.json" "$(fc_settings_want)" ); }
GD='"\"$CLAUDE_PROJECT_DIR\"/.claude/hooks/block-main-push'
M=$(merged '{"hooks":{"PreToolUse":[{"matcher":"Bash","extra":1,"hooks":[{"type":"command","command":'"$GD"'.py","timeout":5},{"type":"command","command":"other"}]}]}}')
check "merge: an old .py entry becomes the .sh command" "$(jq -e '[.hooks.PreToolUse[].hooks[].command | select(test("block-main-push"))] == ["\"$CLAUDE_PROJECT_DIR\"/.claude/hooks/block-main-push.sh"]' <<< "$M" >/dev/null; echo $?)"
check "merge: ... its other fields and hooks stay" "$(jq -e '(.hooks.PreToolUse | length) == 1 and .hooks.PreToolUse[0].extra == 1 and .hooks.PreToolUse[0].matcher == "Bash" and .hooks.PreToolUse[0].hooks[0].timeout == 5 and .hooks.PreToolUse[0].hooks[1].command == "other"' <<< "$M" >/dev/null; echo $?)"
M=$(merged '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":'"$GD"'.py"}]},{"matcher":"Bash","hooks":[{"type":"command","command":'"$GD"'.sh"}]}]}}')
check "merge: with both entries only the .sh one is left, and the emptied matcher entry is gone" "$(jq -e '(.hooks.PreToolUse | length) == 1 and ([.. | .command? // empty | select(test("block-main-push"))] | length) == 1 and ([.. | .command? // empty | select(test("\\.py"))] | length) == 0' <<< "$M" >/dev/null; echo $?)"
GOOD=$(merged '{}')
check "merge: a file with the .sh entry and no .py entry is unchanged" "$([ "$(jq -S . <<< "$(merged "$GOOD")")" = "$(jq -S . <<< "$GOOD")" ]; echo $?)"
M=$(merged '{"hooks":{"PreToolUse":[{"matcher":"Write","hooks":[{"type":"command","command":"keep-me"}]},{"matcher":"Bash","hooks":[{"type":"command","command":'"$GD"'.py"}]}]}}')
check "merge: unrelated hooks are unchanged" "$(jq -e '.hooks.PreToolUse[0] == {"matcher":"Write","hooks":[{"type":"command","command":"keep-me"}]} and (.hooks.PreToolUse | length) == 2' <<< "$M" >/dev/null; echo $?)"

OUT=$("$FACTORY" bogus 2>&1); check "factory: an unknown command exits 2" "$([ $? -eq 2 ]; echo $?)"
ln -s "$FACTORY" "$T/bin/factory"
OUT=$(factory doctor --help 2>&1); check "factory: works through a symlink on PATH" "$(has "$OUT" 'factory doctor'; echo $?)"
finish_tests
