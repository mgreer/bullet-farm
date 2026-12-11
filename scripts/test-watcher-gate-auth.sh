#!/bin/bash
# Watcher gate (BUL-58): a run that fails to sign in stops the gate from starting runs, with one notification;
# the gate resumes by itself after the owner signs in; the failed run costs no attempt and is no failure for the streak.
# Part of the watcher gate tests (lib-watcher-gate-test.sh has the shared setup); runs on its own.
#
#   scripts/test-watcher-gate-auth.sh
. "$(dirname "$0")/lib-watcher-gate-test.sh"

cp "$TMP/sweep.json" "$TMP/response.json"
gap() { [ -z "${1:-}" ] || rm -f "$TMP/$1/state/last-launch"; }   # the gate gives each run log a free name, so no wait is needed
pause_file() { echo "$TMP/$1/state/auth-pause"; }
nstarts() { cat "$GATE_LOG" 2>/dev/null | grep -c "starting watcher run"; }
nnotify() { grep -c '^notify' "$EVENTS"; }

# A stubbed claude: `auth status` answers from $TMP/login (in|out); a run fails to authenticate when signed out.
LOGIN="$TMP/login"
{
  printf '#!/bin/bash\n'
  printf 'if [ "$1" = auth ]; then\n'
  printf '  if [ "$(cat "%s")" = out ]; then echo %q; exit 1; fi\n' "$LOGIN" '{"loggedIn": false, "authMethod": "none"}'
  printf '  echo %q; exit 0\nfi\n' '{"loggedIn": true}'
  printf 'if [ "$(cat "%s")" = out ]; then\n' "$LOGIN"
  printf '  echo %q\n' "$(assistant_line authentication_failed)"
  printf '  echo %q\n  exit 1\nfi\nexit 0\n' "$(result_line "Failed to authenticate: this login reached its time limit and cannot be renewed")"
} > "$TMP/auth-claude"
chmod +x "$TMP/auth-claude"
echo out > "$LOGIN"

# ---- one failed run, then the gate notices on the next tick ----
setup aauth; : > "$EVENTS"
TEST_CLAUDE="$TMP/auth-claude" run_gate aauth
check "the first run starts" [ "$(nstarts)" = 1 ]
gap; TEST_CLAUDE="$TMP/auth-claude" run_gate aauth
check "the next tick: the pause file is written" [ -f "$(pause_file aauth)" ]
check "the next tick: the log names the cause" logged "Claude login failed"
check "the next tick: the log says how to sign in" logged "claude auth login"
check "the next tick: one notification" [ "$(nnotify)" = 1 ]
check "the next tick: no run starts" [ "$(nstarts)" = 1 ]
check "the failed run is no failure for the streak" [ ! -e "$TMP/aauth/state/fail-streak" ]
check "no failure pause" [ ! -e "$TMP/aauth/state/fail-pause-until" ]
check "no usage-limit back-off" [ ! -e "$TMP/aauth/state/backoff-until" ]
check "status is backoff" bash -c "jq -e '.state == \"backoff\"' '$TMP/aauth/state/watcher-status.json' >/dev/null"
for _ in 1 2 3; do gap; TEST_CLAUDE="$TMP/auth-claude" run_gate aauth; done
check "while signed out: still no run" [ "$(nstarts)" = 1 ]
check "while signed out: no more notifications" [ "$(nnotify)" = 1 ]
out=$(TEST_CLAUDE="$TMP/auth-claude" run_gate aauth --dry-run 2>&1)
check "the status message names the fix" grep -q "claude auth login" <<< "$out"

# ---- the owner signs in: the waiting issue is picked up with nothing else to do ----
echo in > "$LOGIN"
gap; TEST_CLAUDE="$TMP/auth-claude" run_gate aauth
check "after sign-in: logged" logged "Claude login works again; resuming"
check "after sign-in: the pause file is gone" [ ! -e "$(pause_file aauth)" ]
check "after sign-in: the waiting issue starts at once" [ "$(nstarts)" = 2 ]
check "after sign-in: still one notification" [ "$(nnotify)" = 1 ]

# ---- a token: the login status is not asked; the pause ends on its own time ----
echo out > "$LOGIN"
setup atok; : > "$EVENTS"; mkdir -p "$TMP/atok/state"
printf '%s\n' $(( $(date -u +%s) + 900 )) > "$(pause_file atok)"
n=0   # a fresh project: its own gate log
CLAUDE_CODE_OAUTH_TOKEN=x TEST_CLAUDE="$TMP/auth-claude" run_gate atok
check "token: paused until its time, whatever the status says" [ "$(nstarts)" = "$n" ]
printf '1\n' > "$(pause_file atok)"
CLAUDE_CODE_OAUTH_TOKEN=x TEST_CLAUDE="$TMP/auth-claude" run_gate atok
check "token: after its time the gate tries again" [ "$(nstarts)" = $((n + 1)) ]

# ---- a token that stays bad: the pause lapses, the retry fails; still one notification for the episode ----
echo out > "$LOGIN"
setup arep; : > "$EVENTS"
export CLAUDE_CODE_OAUTH_TOKEN=x
TEST_CLAUDE="$TMP/auth-claude" run_gate arep
gap arep; TEST_CLAUDE="$TMP/auth-claude" run_gate arep
check "repeat: the first failure notifies" [ "$(nnotify)" = 1 ]
n=$(nstarts); printf '1\n' > "$(pause_file arep)"
gap arep; TEST_CLAUDE="$TMP/auth-claude" run_gate arep   # the pause lapsed: a retry starts
check "repeat: the retry started" [ "$(nstarts)" = $((n + 1)) ]
gap arep; TEST_CLAUDE="$TMP/auth-claude" run_gate arep   # the retry failed
check "repeat: the pause is back" [ -f "$(pause_file arep)" ]
check "repeat: no second notification" [ "$(nnotify)" = 1 ]
unset CLAUDE_CODE_OAUTH_TOKEN

# ---- attempts: a finish run that could not sign in is handed back ----
echo out > "$LOGIN"
fin_response "In Review" '[]'
fin_setup fauth
TEST_CLAUDE="$TMP/auth-claude" run_gate fauth
check "finish: the run is counted at launch" grep -qx 'ACM-1 head1 1' "$TMP/fauth/state/finish-state"
gap; TEST_CLAUDE="$TMP/auth-claude" run_gate fauth
check "finish: the sign-in failure is handed back" grep -qx 'ACM-1 head1 0' "$TMP/fauth/state/finish-state"
check "finish: the issue never moves to Needs action" bash -c "! grep -q 'needs-action-id' '$EVENTS'"

# ---- an earlier run that failed another way still counts toward the streak ----
cp "$TMP/sweep.json" "$TMP/response.json"
setup aother; mkdir -p "$TMP/aother/logs"
printf 'Error: boom\nexit 1\n' > "$TMP/aother/logs/run-20261106-120000.log"
run_gate aother
check "another failure: no pause file" [ ! -e "$(pause_file aother)" ]
check "another failure: the streak counts" [ "$(cat "$TMP/aother/state/fail-streak" 2>/dev/null)" = 1 ]

finish_tests
