#!/bin/bash
# Watcher gate (BUL-34): usage limits found from the run log's fields, attempts handed back after a limit stop,
# and the pause after repeated failed runs. Run logs here follow the real stream-json format, with no private data.
# Part of the watcher gate tests (lib-watcher-gate-test.sh has the shared setup); runs on its own.
#
#   scripts/test-watcher-gate-limits.sh
. "$(dirname "$0")/lib-watcher-gate-test.sh"

cp "$TMP/sweep.json" "$TMP/response.json"
NL=$'\n'
now() { date -u +%s; }
backoff_file() { echo "$TMP/$1/state/backoff-until"; }
nbackoff() { [ ! -e "$(backoff_file "$1")" ]; }
gap() { [ -z "${1:-}" ] || rm -f "$TMP/$1/state/last-launch"; }   # the gate gives each run log a free name; a later tick needs a new sweep fingerprint

# ---- detection ----
backoff_case s429 "$(result_line "Something went wrong, try later" 429)"
check "429 in the final result: back-off, whatever the message says" [ -f "$(backoff_file s429)" ]
check "429: no run started" no_run_started
backoff_case sratelimit "$(assistant_line rate_limit)${NL}$(result_line "Request failed")"
check "main-agent error rate_limit: back-off" [ -f "$(backoff_file sratelimit)" ]
backoff_case sbilling "$(assistant_line billing_error)${NL}$(result_line "Request failed")"
check "main-agent error billing_error: back-off" [ -f "$(backoff_file sbilling)" ]
backoff_case ssub "$(assistant_line rate_limit toolu_01)${NL}$(result_line "Request failed")"
check "the same error on a subagent message alone: no back-off" nbackoff ssub
backoff_case slast "$(assistant_line rate_limit)${NL}$(assistant_line other_error)${NL}$(result_line "Request failed")"
check "only the last main-agent message with an error counts" nbackoff slast
backoff_case sclean "$(rate_limit_line rejected $(( $(now) + 3600 )))${NL}$(assistant_line rate_limit)${NL}$(result_line "usage limit" 429)" "exit 0"
check "a clean exit starts no back-off, even with a rejected event" nbackoff sclean
check "a clean exit: the run starts" started
backoff_case stext "$(result_line "You've hit your usage limit")"
check "no structured sign: the pattern in the final result text starts a back-off" [ -f "$(backoff_file stext)" ]
backoff_case searlier "$(assistant_line - | jq -c '.message.content[0].text = "the usage limit is mentioned here"')${NL}$(result_line "Error: something else broke")"
check "a pattern match only in earlier lines: no back-off" nbackoff searlier
backoff_case sjunk "not json at all${NL}{broken${NL}$(result_line "x" 429)"
check "lines that are not JSON are skipped" [ -f "$(backoff_file sjunk)" ]

# ---- resume time ----
R=$(( $(now) + 5400 ))
backoff_case rok "$(rate_limit_line rejected 1)${NL}$(rate_limit_line rejected $R)${NL}$(result_line "x" 429)"
check "the back-off ends at resetsAt of the last rejected event" [ "$(cat "$(backoff_file rok)")" = "$R" ]
backoff_case rallowed "$(rate_limit_line rejected $R)${NL}$(rate_limit_line allowed_warning $(( R + 100 )))${NL}$(result_line "x" 429)"
check "events with another status are ignored" [ "$(cat "$(backoff_file rallowed)")" = "$R" ]
backoff_case rnone "$(result_line "resets 3pm" 429)"
t=$(cat "$(backoff_file rnone)"); n=$(now)
check "no resetsAt: the default back-off (clock times in the text are not read)" [ "$t" -gt $((n + 1700)) -a "$t" -le $((n + 1900)) ]
backoff_case rpast "$(rate_limit_line rejected $(( $(now) - 100 )))${NL}$(result_line "x" 429)"
t=$(cat "$(backoff_file rpast)"); n=$(now)
check "resetsAt in the past: the default back-off" [ "$t" -gt $((n + 1700)) -a "$t" -le $((n + 1900)) ]
backoff_case rfar "$(rate_limit_line rejected $(( $(now) + 90000 )))${NL}$(result_line "x" 429)"
t=$(cat "$(backoff_file rfar)"); n=$(now)
check "resetsAt too far away: the default back-off" [ "$t" -gt $((n + 1700)) -a "$t" -le $((n + 1900)) ]

# ---- a claim left by a limit stop is released ----
RUN_LOG_BODY="run w-20261106-1226-573f\n$(result_line 'Request failed' 429)\nexit 1\n" orphan_case rel429 15 "In Progress" '[]'
check "limit stop (429, other wording): the claim is released to Ready to implement" grep -q 'mutation:comment.*Released after a usage limit' "$EVENTS"
check "limit stop: not parked in Needs action" bash -c "! grep -q 'needs-action-id' '$EVENTS'"

# ---- attempts ----
printf '#!/bin/bash\n%s\nexit 1\n' "echo '$(result_line "Request failed" 429)'" > "$TMP/limit-claude"; chmod +x "$TMP/limit-claude"
printf '#!/bin/bash\nexit 3\n' > "$TMP/failing-claude"; chmod +x "$TMP/failing-claude"

# finish: three limit stops never use up the 2 attempts
fin_response "In Review" '[]'
fin_setup flim
TEST_CLAUDE="$TMP/limit-claude" run_gate flim
check "finish: the run is counted at launch" grep -qx 'ACM-1 head1 1' "$TMP/flim/state/finish-state"
for i in 1 2 3; do
  gap; run_gate flim
  check "finish: limit stop $i is handed back" grep -qx 'ACM-1 head1 0' "$TMP/flim/state/finish-state"
  check "finish: back-off after limit stop $i" [ -f "$(backoff_file flim)" ]
  echo 1 > "$(backoff_file flim)"
  gap; TEST_CLAUDE="$TMP/limit-claude" run_gate flim
  check "finish: it starts again after the back-off ($i)" grep -qx 'ACM-1 head1 1' "$TMP/flim/state/finish-state"
done
check "finish: the issue never moves to Needs action" bash -c "! grep -q 'needs-action-id' '$EVENTS'"
check "finish: no failure streak from limit stops" [ ! -e "$TMP/flim/state/fail-streak" ]

# finish: a run that fails for another reason counts
fin_setup ffail
TEST_CLAUDE="$TMP/failing-claude" run_gate ffail
gap; TEST_CLAUDE="$TMP/failing-claude" run_gate ffail
check "finish: a failed run keeps its attempt" grep -qx 'ACM-1 head1 2' "$TMP/ffail/state/finish-state"

# upkeep: a limit stop leaves the count alone and it starts again after the back-off
cp "$TMP/no-sweep.json" "$TMP/response.json"
setup ulim
PRS_FILE="$TMP/prs.json" TEST_CLAUDE="$TMP/limit-claude" run_gate ulim
check "upkeep: the run is counted at launch" grep -q '^1 head1 base1 1 started$' "$TMP/ulim/state/upkeep-state"
gap; PRS_FILE="$TMP/prs.json" run_gate ulim
check "upkeep: the limit stop is handed back" grep -q '^1 head1 base1 0 started$' "$TMP/ulim/state/upkeep-state"
check "upkeep: the other PRs too" grep -q '^3 head3 base1 0 started$' "$TMP/ulim/state/upkeep-state"
check "upkeep: back-off after the limit stop" [ -f "$(backoff_file ulim)" ]
echo 1 > "$(backoff_file ulim)"
gap; PRS_FILE="$TMP/prs.json" TEST_CLAUDE="$TMP/limit-claude" run_gate ulim
check "upkeep: it starts again after the back-off" grep -q '^1 head1 base1 1 started$' "$TMP/ulim/state/upkeep-state"

# upkeep: another failure counts
setup ufail
PRS_FILE="$TMP/prs.json" TEST_CLAUDE="$TMP/failing-claude" run_gate ufail
gap; PRS_FILE="$TMP/prs.json" TEST_CLAUDE="$TMP/failing-claude" run_gate ufail
check "upkeep: a failed run keeps its attempt" grep -q '^1 head1 base1 2 started$' "$TMP/ufail/state/upkeep-state"

# ---- the pause after repeated failed runs ----
cp "$TMP/sweep.json" "$TMP/response.json"
fail_case() {  # fail_case <name>: one old failed run, then the gate with a failing claude
  setup "$1"; : > "$EVENTS"; mkdir -p "$TMP/$1/logs"
  printf 'Error: boom\nexit 1\n' > "$TMP/$1/logs/run-20261106-120000.log"
  TEST_CLAUDE="$TMP/failing-claude" run_gate "$1"
}
fail_case pf
check "one failed run: no pause" [ ! -e "$TMP/pf/state/fail-pause-until" ]
check "one failed run: the next run started" started
gap; TEST_CLAUDE="$TMP/failing-claude" run_gate pf
check "2 failed runs in a row: the pause starts" [ -f "$TMP/pf/state/fail-pause-until" ]
check "the pause is the default back-off long" [ "$(( $(cat "$TMP/pf/state/fail-pause-until") - $(now) ))" -gt 1700 ]
check "the pause: the log says runs failed" logged "run failures: 2 runs in a row"
check "the pause: the log does not call it a usage limit" bash -c "! grep -q 'usage limit' '$GATE_LOG'"
check "the pause: the owner is notified once" [ "$(grep -c '^notify' "$EVENTS")" = 1 ]
check "the pause: no usage limit in the notification" bash -c "! grep '^notify' '$EVENTS' | grep -qi 'usage limit'"
check "the pause: no back-off file" [ ! -e "$(backoff_file pf)" ]
check "the pause: status is backoff" bash -c "jq -e '.state == \"backoff\"' '$TMP/pf/state/watcher-status.json' >/dev/null"
n=$(grep -c 'starting watcher run' "$GATE_LOG")
gap; TEST_CLAUDE="$TMP/failing-claude" run_gate pf
check "during the pause no run starts" [ "$(grep -c 'starting watcher run' "$GATE_LOG")" = "$n" ]
out=$(TEST_CLAUDE="$TMP/failing-claude" run_gate pf --dry-run 2>&1)
check "the pause: the status message says failed runs" grep -q 'paused after repeated failed runs' <<< "$out"
check "the pause: the status message does not say usage limit" bash -c "! grep -qi 'usage limit' <<< '$out'"
# a Ready issue waiting during the pause gets a comment that says runs failed
q_response '[]'; : > "$EVENTS"
run_gate pf
check "the pause: the Queued comment says runs failed" grep -q 'mutation:comment.*Queued.*paused after repeated failed runs' "$EVENTS"
check "the pause: the Queued comment does not say usage limit" bash -c "! grep 'mutation:comment' '$EVENTS' | grep -qi 'usage limit'"
cp "$TMP/sweep.json" "$TMP/response.json"
# the pause ends; a third failure pauses again without a new notification
echo 1 > "$TMP/pf/state/fail-pause-until"; : > "$EVENTS"
gap pf; TEST_CLAUDE="$TMP/failing-claude" run_gate pf
check "pause over: logged" logged "run failures: pause over; resuming"
check "pause over: a run starts" [ "$(grep -c 'starting watcher run' "$GATE_LOG")" = $((n + 1)) ]
gap pf; TEST_CLAUDE="$TMP/failing-claude" run_gate pf
check "a third failure pauses again" [ "$(( $(cat "$TMP/pf/state/fail-pause-until") - $(now) ))" -gt 1700 ]
check "a third failure: no new notification" [ "$(grep -c '^notify' "$EVENTS")" = 0 ]
check "the streak keeps counting" [ "$(cat "$TMP/pf/state/fail-streak")" = 3 ]

# a clean run ends the streak
setup pc; mkdir -p "$TMP/pc/logs"; printf 'Error: boom\nexit 1\n' > "$TMP/pc/logs/run-20261106-120000.log"
run_gate pc
check "streak 1 after a failed run" [ "$(cat "$TMP/pc/state/fail-streak")" = 1 ]
gap pc; TEST_CLAUDE="$TMP/failing-claude" run_gate pc
check "a clean run ends the streak" [ ! -e "$TMP/pc/state/fail-streak" ]
gap pc; run_gate pc
check "after a clean run one failure does not pause" [ ! -e "$TMP/pc/state/fail-pause-until" -a "$(cat "$TMP/pc/state/fail-streak")" = 1 ]

# a limit stop does not add to the streak, and does not end it
setup pl; mkdir -p "$TMP/pl/state" "$TMP/pl/logs"; echo 1 > "$TMP/pl/state/fail-streak"
result_line "Request failed" 429 > "$TMP/pl/logs/run-20261106-120000.log"; echo "exit 1" >> "$TMP/pl/logs/run-20261106-120000.log"
run_gate pl
check "a limit stop: the streak is unchanged" [ "$(cat "$TMP/pl/state/fail-streak")" = 1 ]
check "a limit stop: no failure pause" [ ! -e "$TMP/pl/state/fail-pause-until" ]
check "a limit stop: the usage-limit back-off starts" [ -f "$(backoff_file pl)" ]

# a killed run or one that died without an exit line is a failed run
setup pk; mkdir -p "$TMP/pk/logs"; printf 'working\nkilled: over the 45 min limit for size S\nexit 143\n' > "$TMP/pk/logs/run-20261106-120000.log"
TEST_CLAUDE="$TMP/failing-claude" run_gate pk
check "a killed run counts as failed" [ "$(cat "$TMP/pk/state/fail-streak")" = 1 ]
setup pd; mkdir -p "$TMP/pd/logs" "$TMP/pd/state"; echo 1 > "$TMP/pd/state/fail-streak"; printf 'working\n' > "$TMP/pd/logs/run-20261106-120000.log"
run_gate pd
check "a run that died without an exit line counts as failed" [ -f "$TMP/pd/state/fail-pause-until" ]

# all projects share the count and the pause: it lives in the shared dir
setup pg; mkdir -p "$TMP/pg/global" "$TMP/pg/logs"; printf 'Error: boom\nexit 1\n' > "$TMP/pg/logs/run-20261106-120000.log"
echo 1 > "$TMP/pg/global/fail-streak"
ACME_GLOBAL_DIR="$TMP/pg/global" run_gate pg
check "the streak and pause are kept in the global dir" [ -f "$TMP/pg/global/fail-pause-until" -a ! -e "$TMP/pg/state/fail-streak" ]

finish_tests
