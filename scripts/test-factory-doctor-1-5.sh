#!/bin/bash
# Tests for factory doctor checks 1 to 5 (tools, GitHub, config, templates, secrets): one failing case each, with a fix in the text and in --json.
# Part of the factory init and doctor tests (lib-factory-cli-test.sh has the shared setup); runs on its own.
#
#   scripts/test-factory-doctor-1-5.sh
. "$(dirname "$0")/lib-factory-cli-test.sh"

demo_ready
OUT=$("$FACTORY" doctor --config "$CFG" 2>&1); RC=$?
check "doctor: a full run passes before the cases below break one thing each" "$([ $RC -eq 0 ]; echo $?)"

mv "$HOME/.local/bin/claude" "$T/claude.moved"
fails 1 "claude is not at paths.claude_bin" --config "$CFG"
mv "$T/claude.moved" "$HOME/.local/bin/claude"

STUB_CLAUDE_LOGIN=out fails 1 "claude is signed out" --config "$CFG"
check "doctor 1: a signed-out claude says to run claude auth login" "$(has "$(STUB_CLAUDE_LOGIN=out "$FACTORY" doctor --check 1 --config "$CFG" 2>&1)" 'claude auth login'; echo $?)"
touch -t 202001010000 "$STATE/watcher-status.json" "$STATE/projects/demo/board-sync-last-run" "$STATE/board-sync-last-run"   # a slow machine: the fixtures have aged
check "doctor 9: with aged fixtures and no refresh the doctor fails (so staleness is the cause the helper removes)" "$(has "$(STUB_CLAUDE_LOGIN=in "$FACTORY" doctor --check 9 --config "$CFG" 2>&1)" '^FAIL +9 '; echo $?)"
touch -t 202001010000 "$STATE/watcher-status.json" "$STATE/projects/demo/board-sync-last-run" "$STATE/board-sync-last-run"
DOCTOR_CHECK=1 doctor_clean "doctor 1: a signed-in claude passes after aged fixtures are refreshed (the result does not depend on elapsed test time)" '^ok +1 ' STUB_CLAUDE_LOGIN=in
DOCTOR_CHECK=1 doctor_clean "doctor 1: with CLAUDE_CODE_OAUTH_TOKEN set the login is not checked and does not fail" 'OAUTH_TOKEN is set' CLAUDE_CODE_OAUTH_TOKEN=x STUB_CLAUDE_LOGIN=out

STUB_UV_MISSING=1 fails 1 "uv is missing" --config "$CFG"
check "doctor 1: a missing uv says how to install it" "$(has "$(STUB_UV_MISSING=1 "$FACTORY" doctor --check 1 --config "$CFG" 2>&1)" 'brew install uv'; echo $?)"
STUB_UV_NO_PYTHON=1 fails 1 "the pinned Python is not installed" --config "$CFG"
check "doctor 1: a missing uv has a command fix in --json" "$(jq -e '.[0].fix | .type == "command" and (.text | test("brew install uv"))' <<< "$(STUB_UV_MISSING=1 "$FACTORY" doctor --check 1 --config "$CFG" --json 2>/dev/null)" >/dev/null; echo $?)"
check "doctor 1: a signed-out claude has 'claude auth login' as its fix" "$(jq -e '.[0].fix.text | test("claude auth login")' <<< "$(STUB_CLAUDE_LOGIN=out "$FACTORY" doctor --check 1 --config "$CFG" --json 2>/dev/null)" >/dev/null; echo $?)"

STUB_GH_FAIL=auth fails 2 "gh is not logged in" --config "$CFG"
STUB_GH_FAIL=repo fails 2 "the repo is not reachable" --config "$CFG"

variant nokey 'del(.people)'
fails 3 "a required key is missing" --config "$T/nokey.yaml"
OUT=$("$FACTORY" doctor --config "$T/nokey.yaml" 2>&1)
check "doctor 3: the other checks say they were not checked" "$(has "$OUT" 'not checked: the config is invalid'; echo $?)"
variant unk '.bogus = 1'
DOCTOR_CHECK=3 DOCTOR_CFG="$T/unk.yaml" doctor_clean "doctor 3: unknown keys are listed and do not fail" 'unknown keys.*bogus'

variant notpl '.prompts.dir = "no/such/dir"'
fails 4 "no templates" --config "$T/notpl.yaml"
# an empty, absolute or escaping prompts.dir must copy nothing and leave no doctor-templates.* behind
SMALL="$T/small-tmp"; mkdir -p "$SMALL"
for bad in '/' '../..' '/etc'; do
  variant badtpl ".prompts.dir = \"$bad\""
  OUT=$(TMPDIR="$SMALL" "$FACTORY" doctor --check 4 --config "$T/badtpl.yaml" 2>&1); RC=$?
  check "doctor 4: prompts.dir '$bad' reaches the guard, fails and copies nothing" "$([ $RC -eq 1 ] && has "$OUT" '^FAIL +4 ' && [ -z "$(ls -A "$SMALL")" ]; echo $?)"
done
variant badtpl '.prompts.dir = ""'
OUT=$(TMPDIR="$SMALL" "$FACTORY" doctor --check 4 --config "$T/badtpl.yaml" 2>&1); RC=$?
check "doctor 4: an empty prompts.dir fails (config or templates check) and copies nothing" "$([ $RC -eq 1 ] && { has "$OUT" '^FAIL +4 ' || has "$OUT" '^FAIL +3 '; } && [ -z "$(ls -A "$SMALL")" ]; echo $?)"
# the temp dir is removed when the script is killed mid-render
mkdir -p "$T/killbin"
cat > "$T/killbin/find" <<'STUB'
#!/bin/bash
case "$*" in *'*.md'*) echo "$PPID" > "$KILL_MARK"; echo "$$" > "$KILL_MARK.find"; exec sleep 30 ;; esac
exec /usr/bin/find "$@"
STUB
chmod +x "$T/killbin/find"
KILL_MARK="$T/kill.mark" PATH="$T/killbin:$PATH" TMPDIR="$SMALL" "$FACTORY" doctor --check 4 --config "$CFG" >/dev/null 2>&1 &
KP=$!
for _ in $(seq 1 100); do [ -s "$T/kill.mark.find" ] && break; sleep 0.1; done
SAW=$([ -n "$(ls -A "$SMALL")" ]; echo $?)
kill -TERM "$KP" 2>/dev/null; kill "$(cat "$T/kill.mark.find" 2>/dev/null)" 2>/dev/null
wait "$KP" 2>/dev/null; sleep 0.3
check "doctor 4: the temp dir existed mid-render and is gone after the script is killed" "$([ "$SAW" = 0 ] && [ -z "$(ls -A "$SMALL")" ]; echo $?)"
OUT=$(TMPDIR="$SMALL" "$FACTORY" doctor --check 4 --config "$CFG" 2>&1)
check "doctor 4: a normal run leaves no doctor-templates.* behind" "$([ -z "$(ls -A "$SMALL")" ]; echo $?)"
mkdir -p "$REPO/factory/prompts"; printf 'Hello {{no.such.variable}}\n' > "$REPO/factory/prompts/zz-broken.md"
fails 4 "a template that does not render" --config "$CFG"
rm -rf "$REPO/factory"

STUB_NOKEY="demo-linear-app demo-linear-app-client" fails 5 "no app token in the Keychain" --config "$CFG"
STUB_NOKEY="demo-linear demo-linear-app demo-linear-app-client" fails 5 "no Linear credentials in the Keychain" --config "$CFG"
STUB_TEAM_FAIL=1 fails 5 "the read key cannot query the team" --config "$CFG"
STUB_USERS=0 fails 5 "the owner does not resolve" --config "$CFG"
finish_tests
