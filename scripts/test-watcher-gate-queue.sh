#!/bin/bash
# Watcher gate: status file, queued label, shared global dir, Ready issues, dead runs, agent labels, finish runs, write errors.
# Part of the watcher gate tests (lib-watcher-gate-test.sh has the shared setup); runs on its own.
#
#   scripts/test-watcher-gate-queue.sh
. "$(dirname "$0")/lib-watcher-gate-test.sh"

# Idle and backoff write the status file; nothing else changes.
cp "$TMP/no-sweep.json" "$TMP/response.json"
setup stidle; run_gate stidle
check "idle tick writes watcher-status.json (idle)" status_is stidle idle
check "status has checked_at and next_check_at" jq -e '.checked_at and .next_check_at and .run == null' "$TMP/stidle/state/watcher-status.json"
setup stboff; mkdir -p "$TMP/stboff/state"; echo $(( $(date -u +%s) + 3600 )) > "$TMP/stboff/state/backoff-until"
run_gate stboff
check "backoff tick writes status backoff with backoff_until" bash -c "jq -e '.state == \"backoff\" and .backoff_until != null' '$TMP/stboff/state/watcher-status.json' >/dev/null"
out=$(run_gate stidle --dry-run 2>&1); rm -f "$TMP/stidle/state/watcher-status.json"; run_gate stidle --dry-run >/dev/null 2>&1
check "dry run writes no status file" [ ! -e "$TMP/stidle/state/watcher-status.json" ]

# A launch writes busy with the run's issues; the next tick (lock held) keeps it.
setup stbusy
echo '{"data":{"issues":{"nodes":[{"id":"u1","identifier":"ACM-1","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"Ready to implement"},"labels":{"nodes":[{"name":"S"}]},"inverseRelations":{"nodes":[]}}]}}}' > "$TMP/response.json"
: > "$EVENTS"
cat > "$TMP/slow-claude" <<FAKE
#!/bin/bash
# runs until the test has made its second tick (release file), at most about 10s
for _ in \$(seq 1 100); do [ -e "$TMP/stbusy/release" ] && break; sleep 0.1; done
FAKE
chmod +x "$TMP/slow-claude"
FAKE_CLAUDE_HEAD_FILE="$TMP/stbusy/h" ACME_REPO="$CHECKOUT" CLAUDE_BIN="$TMP/slow-claude" ACME_STATE_DIR="$TMP/stbusy/state" \
  ACME_LOG_DIR="$TMP/stbusy/logs" ACME_FAKE_RESPONSE="$TMP/response.json" ACME_FAKE_PRS="$TMP/prs-none.json" "$GATE"
check "launch writes status busy with run issues, kind and cap" bash -c "jq -e '.state == \"busy\" and .run.kind == \"sweep\" and .run.issues == [\"ACM-1\"] and .run.cap_min == 45 and (.run.started_at | length > 0)' '$TMP/stbusy/state/watcher-status.json' >/dev/null"
FAKE_CLAUDE_HEAD_FILE="$TMP/stbusy/h" ACME_REPO="$CHECKOUT" CLAUDE_BIN="$TMP/slow-claude" ACME_STATE_DIR="$TMP/stbusy/state" \
  ACME_LOG_DIR="$TMP/stbusy/logs" ACME_FAKE_RESPONSE="$TMP/response.json" ACME_FAKE_PRS="$TMP/prs-none.json" "$GATE"
check "second tick with the lock held stays busy" status_is stbusy busy
check "second tick starts no second run" [ "$(grep -c 'starting watcher run' "$TMP/stbusy/logs/gate.log")" = 1 ]
: > "$TMP/stbusy/release"
for _ in $(seq 1 80); do [ -d "$TMP/stbusy/state/watcher.lock" ] || break; sleep 0.1; done

# A shared global dir (<PREFIX>_GLOBAL_DIR): the lock, the back-off and the status file live there; the rest stays in the state dir.
# Unset, the global dir is the state dir (every test above).
setup gboff; mkdir -p "$TMP/gboff/global"; echo $(( $(date -u +%s) + 3600 )) > "$TMP/gboff/global/backoff-until"
ACME_GLOBAL_DIR="$TMP/gboff/global" run_gate gboff
check "global dir: back-off is read from it and the status is written there" bash -c "jq -e '.state == \"backoff\"' '$TMP/gboff/global/watcher-status.json' >/dev/null"
check "global dir: no status file in the state dir" [ ! -e "$TMP/gboff/state/watcher-status.json" ]


# queued: label + exactly one comment across ticks.
: > "$EVENTS"
held_run qheld; QP=$STUCK_PID
q_response '[]'
run_gate qheld
check "queued: status busy while the run holds the lock" status_is qheld busy
check "queued: label added to the waiting Ready issue" grep -q 'mutation:update.*"id": "u1".*"addedLabelIds": \["queued-id"\]' "$EVENTS"
check "queued: one Queued comment naming the run's issue and latest end" grep -q 'mutation:comment.*\*\*Queued:\*\*.*ACM-102.*latest end is ~' "$EVENTS"
n=$(grep -c 'mutation:comment' "$EVENTS")
q_response '[{"id":"queued-id","name":"queued"}]' '[{"id":"u1","identifier":"ACM-1","state":{"name":"Ready to implement"},"labels":{"nodes":[{"id":"queued-id","name":"queued"}]}}]'
run_gate qheld; run_gate qheld
check "queued: later ticks add no comment" [ "$(grep -c 'mutation:comment' "$EVENTS")" = "$n" ]
check "queued: later ticks make no label change" [ "$(grep -c 'mutation:update' "$EVENTS")" = 1 ]
check "queued: no sweep or upkeep started" no_run_started
check "queued: the run was not touched" alive $QP

# queued is removed when the issue is no longer Ready (claimed, moved, blocked).
: > "$EVENTS"
echo '{"data":{"issues":{"nodes":[{"id":"u1","identifier":"ACM-1","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"In Progress"},"labels":{"nodes":[{"name":"watcher"},{"name":"queued"}]},"inverseRelations":{"nodes":[]}}]},"queued":{"nodes":[{"id":"u1","identifier":"ACM-1","state":{"name":"In Progress"},"labels":{"nodes":[{"id":"queued-id","name":"queued"}]}}]},"rfr":{"nodes":[]}}}' > "$TMP/response.json"
run_gate qheld
check "queued removed once claimed" grep -q 'mutation:update.*"id": "u1".*"removedLabelIds": \["queued-id"\]' "$EVENTS"
: > "$EVENTS"
echo '{"data":{"issues":{"nodes":[{"id":"u1","identifier":"ACM-1","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"Ready to implement"},"labels":{"nodes":[{"name":"queued"},{"name":"needs-human"}]},"inverseRelations":{"nodes":[]}}]},"queued":{"nodes":[{"id":"u1","identifier":"ACM-1","state":{"name":"Ready to implement"},"labels":{"nodes":[{"id":"queued-id","name":"queued"}]}}]},"rfr":{"nodes":[]}}}' > "$TMP/response.json"
run_gate qheld
check "queued removed when the Ready issue is no longer eligible (needs-human)" grep -q '"removedLabelIds": \["queued-id"\]' "$EVENTS"
reap $QP

# queued in back-off: label and one comment with the end time.
: > "$EVENTS"
setup qboff; mkdir -p "$TMP/qboff/state"; echo $(( $(date -u +%s) + 3600 )) > "$TMP/qboff/state/backoff-until"
q_response '[]'
run_gate qboff
check "backoff: Ready issue gets queued" grep -q 'mutation:update.*"addedLabelIds": \["queued-id"\]' "$EVENTS"
check "backoff: comment gives the back-off end time" grep -q 'mutation:comment.*\*\*Queued:\*\*.*backing off after a usage limit until [0-9][0-9]:[0-9][0-9]' "$EVENTS"
check "backoff: no run started" no_run_started

# Nothing queued when no run holds the lock (the gate launches instead).
: > "$EVENTS"
setup qfree; q_response '[]'; run_gate qfree
check "no lock, no backoff: nothing is queued" bash -c "! grep -q 'addedLabelIds' '$EVENTS'"

# a Ready issue whose PR head has a failed CI OK goes back to In Review, once.
ready_case() {  # ready_case <name> <PR json>
  setup "$1"; : > "$EVENTS"
  echo '{"data":{"issues":{"nodes":[{"id":"uuid-9","identifier":"ACM-9","branchName":"dev/acm-9-x","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"Ready"},"labels":{"nodes":[]},"inverseRelations":{"nodes":[]}}]}}}' > "$TMP/response.json"
  echo "$2" > "$FAKE_GH_PRS"
  run_gate "$1"
}
ready_case rdred '[{"number":7,"headRefOid":"abcdef1234567","statusCheckRollup":[{"name":"Web","conclusion":"FAILURE"},{"name":"CI OK","conclusion":"FAILURE"}]}]'
check "Ready + red CI OK: moved to In Review" grep -q 'mutation:update.*"stateId": "in-review-id"' "$EVENTS"
check "Ready + red CI OK: one comment naming the sha" bash -c "[ \$(grep -c 'mutation:comment.*CI went red after Ready.*abcdef1' '$EVENTS') = 1 ]"
ready_case rdfork '[{"number":7,"headRefOid":"abcdef1234567","isCrossRepository":true,"statusCheckRollup":[{"name":"CI OK","conclusion":"FAILURE"}]}]'
check "Ready + a fork's red CI OK on the same branch name: untouched" untouched
ready_case rdgreen '[{"number":7,"headRefOid":"abcdef1234567","statusCheckRollup":[{"name":"CI OK","conclusion":"SUCCESS"}]}]'
check "Ready + green CI OK: untouched" untouched
ready_case rdpend '[{"number":7,"headRefOid":"abcdef1234567","statusCheckRollup":[{"name":"CI OK","conclusion":null,"status":"IN_PROGRESS"}]}]'
check "Ready + pending CI OK: untouched" untouched
ready_case rdnone '[]'
check "Ready + no open PR: untouched" untouched

# Orphan recovery, In Review + watcher + open PR + no live run: watcher removed, not ready.
# One scenario for the whole group (a missing agent label is tolerated, and a finish run is queued with the PR head).
RUN_LOG_BODY="run w-20261106-1226-573f\ntail of the old run\nexit 1\n" orphan_case dead_review 15 "In Review" '[{"number":7,"headRefOid":"headaaa"}]'
check "dead run in review: watcher removed" grep -q 'mutation:update.*"removedLabelIds": \["id-watcher"\]' "$EVENTS"
check "dead run in review: issue remembered with the PR head" grep -qx 'ACM-9 headaaa' "$TMP/dead_review/state/finish-pending"
check "dead run in review: Run ended comment with the log tail" grep -q 'mutation:comment.*Run ended before finishing.*tail of the old run' "$EVENTS"
check "dead run in review: no label added" bash -c "! grep -q 'addedLabelIds\": \[\"' '$EVENTS'"
check "dead run in review: not moved to Needs action" bash -c "! grep -q 'needs-action-id' '$EVENTS'"
orphan_case young_review 5 "In Review" '[{"number":7}]'
check "In Review claim under the grace period (hand/cloud run): untouched" untouched
# BUL-33: a claim from a run this gate started (its log names the run ID) ends on the next check, grace period or not.
OWN_LOG="run w-20261106-1226-573f\ntail of the claiming run\nexit 1\n"
RUN_LOG_BODY=$OWN_LOG OTHER_LOG_BODY="another project's run\nother tail\n" orphan_case own_ended 2 "In Review" '[{"number":7,"headRefOid":"headbbb"}]'
check "own ended run, claim 2 min old: watcher removed" grep -q 'mutation:update.*"removedLabelIds": \["id-watcher"\]' "$EVENTS"
check "own ended run: issue remembered for a finish run" grep -qx 'ACM-9 headbbb' "$TMP/own_ended/state/finish-pending"
check "comment quotes the log of the run that held the claim" grep -q 'mutation:comment.*Run ended before finishing.*tail of the claiming run' "$EVENTS"
check "comment does not quote the last log by name" bash -c "! grep -q 'other tail' '$EVENTS'"
# A later run (a finish or upkeep run reads the claim comment) can name the same ID: the earliest log is the claim's own.
RUN_LOG_BODY=$OWN_LOG OTHER_LOG_BODY="finish run reading w-20261106-1226-573f\nlater run tail\n" orphan_case own_later_log 2 "In Review" '[{"number":7,"headRefOid":"headddd"}]'
check "two logs name the run ID: comment quotes the earlier log" grep -q 'mutation:comment.*Run ended before finishing.*tail of the claiming run' "$EVENTS"
check "two logs name the run ID: the later log is not quoted" bash -c "! grep -q 'later run tail' '$EVENTS'"
# A claim from a run the gate cannot match to its own keeps the grace period (log names another run).
RUN_LOG_BODY="run w-20261106-9999-aaaa\nsomeone else\n" orphan_case foreign_young 2 "In Review" '[{"number":7}]'
check "claim from a run the gate did not start: left alone under the grace period" untouched
# Only the claiming run's comments restart the grace period: a later upkeep report does not.
EXTRA_COMMENT_MIN=1 EXTRA_COMMENT_BODY="🤖 Upkeep u-20261106-1230-abcd: merged main at abc1234. PR: x." orphan_case upkeep_cm 15 "In Review" '[{"number":7,"headRefOid":"headccc"}]'
check "a later upkeep comment does not delay ending the claim" grep -q 'mutation:update.*"removedLabelIds": \["id-watcher"\]' "$EVENTS"
EXTRA_COMMENT_MIN=1 EXTRA_COMMENT_BODY="🤖 w-20261106-1226-573f stage: review" orphan_case own_cm 15 "In Review" '[{"number":7}]'
check "a recent comment of the claiming run keeps the grace period" untouched
orphan_case dead_review_lock 15 "In Review" '[{"number":7}]' lock
check "live run holds the lock: In Review claim left alone" untouched
orphan_case dead_progress_pr 15 "In Progress" '[{"number":7}]'
check "In Progress with an open PR is still left to the sweep" untouched


# agent:* role labels go wherever watcher goes, and strays are swept.
EXTRA_LABEL=agent:reviewer orphan_case agent_park 15 "In Progress" '[]'
check "agent label: removed together with watcher when parking" grep -q 'mutation:update.*needs-action-id.*"removedLabelIds": \["id-watcher", "id-agent:reviewer"\]' "$EVENTS"
EXTRA_LABEL=agent:verifier orphan_case agent_unfinish 15 "In Review" '[{"number":7}]'
check "agent label: removed together with watcher when the run ended" grep -q 'mutation:update.*"removedLabelIds": \["id-watcher", "id-agent:verifier"\]' "$EVENTS"

: > "$EVENTS"
setup agl
cat > "$TMP/response.json" <<'JSON'
{"data":{"issues":{"nodes":[]},"queued":{"nodes":[]},"rfr":{"nodes":[]},"agl":{"nodes":[
{"id":"u1","identifier":"ACM-1","state":{"name":"In Review"},"labels":{"nodes":[{"id":"w1","name":"watcher"},{"id":"a1","name":"agent:reviewer"}]}},
{"id":"u2","identifier":"ACM-2","state":{"name":"In Review"},"labels":{"nodes":[{"id":"a2","name":"agent:upkeep"}]}},
{"id":"u3","identifier":"ACM-3","state":{"name":"Done"},"labels":{"nodes":[{"id":"w3","name":"watcher"},{"id":"a3","name":"agent:implementer"}]}},
{"id":"u4","identifier":"ACM-4","state":{"name":"Ready"},"labels":{"nodes":[{"id":"a4","name":"agent:upkeep"}]}}]}}}
JSON
run_gate agl
check "stray agent label (no watcher, no live run) removed" grep -q 'mutation:update.*"id": "u2".*"removedLabelIds": \["a2"\]' "$EVENTS"
check "agent label kept while watcher is on and In Review" bash -c "! grep -q '\"u1\"' '$EVENTS'"
check "agent label removed from an issue that left review" grep -q 'mutation:update.*"id": "u3".*"removedLabelIds": \["a3"\]' "$EVENTS"
check "no live run: agent:upkeep on a Ready issue removed" grep -q 'mutation:update.*"id": "u4".*"removedLabelIds": \["a4"\]' "$EVENTS"
: > "$EVENTS"
held_run agl2; AG_PID=$STUCK_PID
run_gate agl2
check "live run: agent:upkeep (no watcher) kept" bash -c "! grep -q '\"u2\"' '$EVENTS'"
check "live run: agent:upkeep on a Ready issue kept" bash -c "! grep -q '\"u4\"' '$EVENTS'"
kill $AG_PID 2>/dev/null

fin_response "In Review" '[]'
fin_setup finA
run_gate finA
check "unfinished In Review issue starts a finish run" fin_started
check "finish run gets the finish prompt" grep -q '^finish-prompt' "$TMP/finA/claude-head.prompt"
check "finish prompt names the issue" grep -q 'ACM-1' "$TMP/finA/claude-head.prompt"
check "finish state counts attempt 1 for the head" grep -qx 'ACM-1 head1 1' "$TMP/finA/state/finish-state"
check "launched issue stays pending until the run ends it (a run that exits unclaimed is retried)" grep -qx 'ACM-1 head1' "$TMP/finA/state/finish-pending"
check "finish run leaves the sweep fingerprint alone" [ ! -f "$TMP/finA/state/last-launch" ]
check "finish cap: no size label is 150 min" logged "cap 150 min, size unknown"
# The run exited without ever claiming the issue (no unfinish_issue): attempt 2, then no third.
rm -f "$TMP/finA/claude-head.prompt"
run_gate finA
check "same head: second attempt starts" grep -qx 'ACM-1 head1 2' "$TMP/finA/state/finish-state"
rm -f "$TMP/finA/claude-head.prompt"; : > "$EVENTS"
run_gate finA
check "same head: no third finish run" no_prompt finA
check "after 2 attempts the issue goes to Needs action" grep -q 'mutation:update.*u1.*needs-action-id.*owner-id' "$EVENTS"
check "Needs action comment has the options" grep -q 'mutation:comment.*What you need to do.*Options' "$EVENTS"
check "given-up issue leaves the pending list" [ ! -s "$TMP/finA/state/finish-pending" ]
echo 'ACM-1 head2' > "$TMP/finA/state/finish-pending"
run_gate finA
check "a new head starts a fresh count" grep -qx 'ACM-1 head2 1' "$TMP/finA/state/finish-state"

fin_response "Ready" '[]'
fin_setup finR
run_gate finR
check "a Ready issue is never picked" no_prompt finR
check "a Ready issue is forgotten" [ ! -s "$TMP/finR/state/finish-pending" ]
fin_response "In Review" '[{"id":"w1","name":"watcher"}]'
fin_setup finW
run_gate finW
check "an issue claimed by a run again is not picked" no_prompt finW
check "...and stays pending" [ -s "$TMP/finW/state/finish-pending" ]

# Priority: sweep, then finish, then upkeep.
cat > "$TMP/response.json" <<'JSON'
{"data":{"issues":{"nodes":[{"id":"u1","identifier":"ACM-1","branchName":"dev/acm-1-x","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"In Review"},"labels":{"nodes":[]},"inverseRelations":{"nodes":[]}},{"id":"u2","identifier":"ACM-2","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"Ready to implement"},"labels":{"nodes":[]},"inverseRelations":{"nodes":[]}}]}}}
JSON
fin_setup finS
run_gate finS
check "sweep wins over finish" logged "starting watcher run for: ACM-2"
check "finish stays pending behind the sweep" [ -s "$TMP/finS/state/finish-pending" ]
fin_response "In Review" '[]'
fin_setup finU
PRS_FILE="$TMP/prs.json" run_gate finU
check "finish wins over upkeep" fin_started
check "no upkeep state when finish ran" [ ! -f "$TMP/finU/state/upkeep-state" ]
fin_setup finD
out=$(run_gate finD --dry-run 2>&1)
check "dry run says it would start a finish run" grep -q 'would start a finish run for: ACM-1' <<< "$out"
check "dry run leaves the pending list alone" [ -s "$TMP/finD/state/finish-pending" ]
cp "$TMP/no-sweep.json" "$TMP/response.json"

# a failing write logs Linear's status and message (not secrets), once per hour.
: > "$EVENTS"; touch "$EVENTS.fail"
held_run qfail; QP_FAIL=$STUCK_PID
q_response '[]'
run_gate qfail; run_gate qfail
check "write failure: log has the HTTP status and Linear's message" grep -q "couldn't add queued \[HTTP 400: Forbidden: x" "$TMP/qfail/logs/gate.log"
check "write failure: message trimmed to about 200 characters" bash -c "! grep -q 'x\{201\}' '$TMP/qfail/logs/gate.log'"
check "write failure: no key in the log" bash -c "! grep -qi 'authorization\|${ACME_LINEAR_KEY:-fake-key-unset}' '$TMP/qfail/logs/gate.log'"
check "write failure: logged once across ticks within the hour" [ "$(grep -c "couldn't add queued" "$TMP/qfail/logs/gate.log")" = 1 ]
sed -i.bak 's/^\(ACM-1:add-queued\) .*/\1 1/' "$TMP/qfail/state/write-errors"
run_gate qfail
check "write failure: logged again after an hour" [ "$(grep -c "couldn't add queued" "$TMP/qfail/logs/gate.log")" = 2 ]
rm -f "$EVENTS.fail"
kill $QP_FAIL 2>/dev/null

# Pick order: priority (Urgent..Low, then none), oldest created, lowest number as a number; blockers completed/canceled pass, open ones do not.
setup stord
nd() { # id number priority createdAt [blockerStateType]
  local b='[]'; [ -n "${5:-}" ] && b="[{\"type\":\"blocks\",\"issue\":{\"identifier\":\"ACM-99\",\"state\":{\"type\":\"$5\"}}}]"
  printf '{"id":"u%s","identifier":"ACM-%s","priority":%s,"createdAt":"%s","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"Ready to implement"},"labels":{"nodes":[{"name":"S"}]},"inverseRelations":{"nodes":%s}}' "$1" "$2" "$3" "$4" "$b"
}
{ echo '{"data":{"issues":{"nodes":['
  nd 1 100 0 2026-01-01T00:00:00.000Z; echo ,
  nd 2 20 2 2026-03-01T00:00:00.000Z; echo ,
  nd 3 3 3 2026-01-01T00:00:00.000Z; echo ,
  nd 4 4 4 2026-01-01T00:00:00.000Z; echo ,
  nd 5 9 1 2026-05-01T00:00:00.000Z; echo ,
  nd 6 10 2 2026-03-01T00:00:00.000Z; echo ,
  nd 7 11 2 2026-03-01T00:00:00.000Z canceled; echo ,
  nd 8 12 1 2026-06-01T00:00:00.000Z started; echo ,
  nd 9 13 3 2025-01-01T00:00:00.000Z completed
  echo ']}}}'; } > "$TMP/response.json"
: > "$EVENTS"
FAKE_CLAUDE_HEAD_FILE="$TMP/stord/h" ACME_REPO="$CHECKOUT" CLAUDE_BIN="$TMP/slow-claude" ACME_STATE_DIR="$TMP/stord/state" \
  ACME_LOG_DIR="$TMP/stord/logs" ACME_FAKE_RESPONSE="$TMP/response.json" ACME_FAKE_PRS="$TMP/prs-none.json" "$GATE"
WANT='["ACM-9","ACM-10","ACM-11","ACM-20","ACM-13","ACM-3","ACM-4","ACM-100"]'
check "order: urgent, then High before older Medium, ties by age then number, none last; open blocker skipped" bash -c "jq -e '.run.issues == $WANT' '$TMP/stord/state/watcher-status.json' >/dev/null"
check "order: the sweep gets the same list in pick-order.txt" bash -c "[ \"\$(tr '\n' ' ' < \"\$(ls -d '$TMP'/stord/logs/run-*.procedures | head -n 1)/pick-order.txt\")\" = 'ACM-9 ACM-10 ACM-11 ACM-20 ACM-13 ACM-3 ACM-4 ACM-100 ' ]"

finish_tests
