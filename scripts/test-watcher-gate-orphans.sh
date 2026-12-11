#!/bin/bash
# Watcher gate: keeping the checkout's main up to date, the change marker, orphaned claims and usage-limit back-off.
# Part of the watcher gate tests (lib-watcher-gate-test.sh has the shared setup); runs on its own.
#
#   scripts/test-watcher-gate-orphans.sh
. "$(dirname "$0")/lib-watcher-gate-test.sh"

# file_mtime must print one integer on both BSD and GNU stat.
eval "$(grep '^file_mtime()' "$GATE")"
mtime_is_int() { [[ "$(file_mtime "$GATE")" =~ ^[0-9]+$ ]] && [ "$(file_mtime "$TMP/nonexistent")" = 0 ]; }
check "file_mtime prints a single integer (0 for a missing file)" mtime_is_int

# 1. Clean checkout on main, behind origin: fast-forwarded.
setup clean
run_gate clean
check "clean main is fast-forwarded to origin/main" head_is main "$ORIGIN_MAIN"
check "fast-forward is logged" logged "fast-forwarded checkout main"
check "run still starts" started
check "claude starts on origin/main (fast-forward ran before launch)" claude_started_at clean "$ORIGIN_MAIN"

# a finished run leaves one line in runs.jsonl (the fake claude writes no result event).
check "runs.jsonl has one line after the run" [ "$(wc -l < "$TMP/clean/state/runs.jsonl" 2>/dev/null | tr -d ' ')" = 1 ]
check "runs.jsonl line: sweep, exit 0, null cost, models from the models file" \
  [ "$(jq -c '[.kind, .exit, .cost_usd, (.models.orchestrator != null)]' "$TMP/clean/state/runs.jsonl" 2>/dev/null)" = '["sweep",0,null,true]' ]

# 2. Already up to date: nothing logged about the checkout.
rm -f "$TMP/clean/state/last-launch"  # let the same work relaunch
run_gate clean
check "second run starts" [ "$(grep -c 'starting watcher run' "$GATE_LOG")" = 2 ]
check "up-to-date main stays put" head_is main "$ORIGIN_MAIN"
check "fast-forward logged only once" [ "$(grep -c 'fast-forwarded' "$GATE_LOG")" = 1 ]

# 3. Checkout on a feature branch: untouched.
setup feature
git -C "$CHECKOUT" checkout -qb feature
before=$(git -C "$CHECKOUT" rev-parse main)
run_gate feature
check "feature branch stays checked out" [ "$(git -C "$CHECKOUT" symbolic-ref --short HEAD)" = feature ]
check "local main not moved while on a feature branch" head_is main "$before"
check "feature branch is logged" logged "checkout is on feature, not main; left as is"
check "run still starts (feature)" started

# 4. Detached HEAD: untouched.
setup detached
git -C "$CHECKOUT" checkout -q --detach
before=$(git -C "$CHECKOUT" rev-parse HEAD)
run_gate detached
check "detached HEAD not moved" head_is HEAD "$before"
check "detached HEAD is logged" logged "checkout is on a detached HEAD, not main"

# 5. Unstaged edit to a tracked file: untouched, edit kept.
setup dirty
echo local > "$CHECKOUT/file.txt"
before=$(git -C "$CHECKOUT" rev-parse HEAD)
run_gate dirty
check "dirty main not moved" head_is HEAD "$before"
check "unstaged edit kept" [ "$(cat "$CHECKOUT/file.txt")" = local ]
check "dirty checkout is logged" logged "checkout main has uncommitted changes; left as is"
check "run still starts (dirty)" started

# 6. Staged change: untouched.
setup staged
echo new > "$CHECKOUT/new.txt"
git -C "$CHECKOUT" add new.txt
before=$(git -C "$CHECKOUT" rev-parse HEAD)
run_gate staged
check "staged main not moved" head_is HEAD "$before"
check "staged file still staged" [ -n "$(git -C "$CHECKOUT" diff --cached --name-only)" ]

# 7. Untracked files only: still fast-forwarded (they aren't tracked changes).
setup untracked
echo scratch > "$CHECKOUT/scratch.txt"
run_gate untracked
check "main with only untracked files is fast-forwarded" head_is main "$ORIGIN_MAIN"
check "untracked file kept" [ -f "$CHECKOUT/scratch.txt" ]

# 8. Local main has its own commit (diverged): untouched, error logged.
setup diverged
echo mine > "$CHECKOUT/mine.txt"
git -C "$CHECKOUT" add mine.txt && git -C "$CHECKOUT" commit -qm mine
before=$(git -C "$CHECKOUT" rev-parse HEAD)
run_gate diverged
check "diverged main not moved" head_is main "$before"
check "diverged main is logged" logged "couldn't fast-forward checkout main"
check "run still starts (diverged)" started

# 9. Change marker for the board job.
marker() { cat "$TMP/marker/state/linear-changed" 2>/dev/null; }
setup marker
cat > "$TMP/response.json" <<'EOF'
{"data":{"issues":{"nodes":[]},"latest":{"nodes":[{"updatedAt":"2026-02-02T00:00:00.000Z"}]}}}
EOF
run_gate marker
check "marker written from the response" [ "$(marker)" = "2026-02-02T00:00:00.000Z" ]
touch -t 202001010000 "$TMP/marker/state/linear-changed"
touch -t 202001010001 "$TMP/marker/ref"
run_gate marker
check "unchanged marker is not rewritten" [ ! "$TMP/marker/state/linear-changed" -nt "$TMP/marker/ref" ]
cat > "$TMP/response.json" <<'EOF'
{"data":{"issues":{"nodes":[]},"latest":{"nodes":[{"updatedAt":"2026-03-03T00:00:00.000Z"}]}}}
EOF
run_gate marker
check "changed marker is rewritten" [ "$(marker)" = "2026-03-03T00:00:00.000Z" ]
echo '{"errors":[{"message":"boom"}]}' > "$TMP/response.json"
run_gate marker
check "failed call leaves the marker alone" [ "$(marker)" = "2026-03-03T00:00:00.000Z" ]

# 10. Orphaned claims and usage-limit back-off.
orphan_case orphan 15 "In Progress" '[]'
check "orphan: update sent (Needs action, Alex, watcher removed)" grep -q 'mutation:update.*needs-action-id.*owner-id.*id-watcher' "$EVENTS"
check "orphan: comment posted with the rescue result" grep -q 'mutation:comment.*WIP pushed to dev/acm-9-x (2 files)' "$EVENTS"
check "orphan: comment has the action, options and run ID" grep -q 'mutation:comment.*What you need to do.*Options.*w-20261106-1226-573f' "$EVENTS"
check "orphan: comment includes the run log tail" grep -q 'mutation:comment.*tail of the old run' "$EVENTS"
check "orphan: rescue runs before any Linear write" [ "$(grep -n -m1 '^rescue' "$EVENTS" | cut -d: -f1)" -lt "$(grep -n -m1 '^mutation' "$EVENTS" | cut -d: -f1)" ]
check "orphan: rescue got the branch and run ID" grep -q '^rescue dev/acm-9-x w-20261106-1226-573f' "$EVENTS"
check "orphan: notification sent" grep -q '^notify' "$EVENTS"
check "orphan: parking is logged" logged "parked orphaned claim ACM-9"
check "orphan: no Claude started for recovery" no_claude orphan
check "orphan: no sweep started" no_run_started

orphan_case lockheld 15 "In Progress" '[]' lock
check "lock held: issue untouched" untouched
orphan_case young 5 "In Progress" '[]'
check "claim under 10 minutes: issue untouched" untouched
orphan_case haspr 15 "In Progress" '[{"number":7}]'
check "open PR: issue untouched" untouched
check "open PR: gh asked about the Linear branch" grep -q 'gh pr list --head dev/acm-9-x' "$EVENTS"
orphan_case forkpr 15 "In Progress" '[{"number":7,"isCrossRepository":true}]'
check "only a fork's PR on the branch: not the issue's PR, parked" grep -q 'mutation:update' "$EVENTS"
# Alex moved it to Spec, or removed the label, after the check: the re-read sees it.
orphan_case moved 15 "In Progress" '[]'
: > "$EVENTS"; reread_json "Spec" watcher; run_gate moved
check "state changed since the check: issue untouched" untouched
check "state change is logged" logged "state or labels changed"
: > "$EVENTS"; reread_json "In Progress"; run_gate moved
check "watcher label removed since the check: issue untouched" untouched

# No run ID in the claim comment: no rescue call, and the comment says so.
CLAIM_BODY="🤖 Claimed — session unknown, branch dev/acm-9-x" orphan_case norun 15 "In Progress" '[]'
check "no run ID: rescue not called" bash -c "! grep -q '^rescue' \"$EVENTS\""
check "no run ID: comment says rescue skipped" grep -q 'mutation:comment.*run ID not found, rescue skipped' "$EVENTS"
check "no run ID: issue still parked" grep -q 'mutation:update' "$EVENTS"
# gh must run inside the repo (launchd's cwd is not the checkout); comments fetched only per candidate.
check "gh runs in the repo checkout" grep -q 'gh pr list' "$EVENTS"
orphan_case nocomments 15 "In Progress" '[{"number":7}]'
check "open PR: no comments query" bash -c "! grep -q '^comments' \"$EVENTS\""

# Rescue failure is reported, not hidden.
FAKE_RESCUE_FAIL=1 orphan_case rescuefail 15 "In Progress" '[]'
check "rescue failure appears in the comment" grep -q 'mutation:comment.*rescue FAILED (exit 1): push rejected' "$EVENTS"
check "rescue failure still parks the issue" grep -q 'mutation:update' "$EVENTS"

# Dry run prints what it would do and writes nothing.
setup dry; : > "$EVENTS"; mk_response 15 "In Progress"; echo '[]' > "$FAKE_GH_PRS"
out=$(ACME_STATE_DIR="$TMP/dry/state" ACME_LOG_DIR="$TMP/dry/logs" ACME_REPO="$CHECKOUT" \
  ACME_FAKE_RESPONSE="$TMP/response.json" CLAUDE_BIN="$TMP/fake-claude" "$GATE" --dry-run)
check "dry run: says it would park the orphan" grep -q 'would park orphaned claim ACM-9' <<< "$out"
check "dry run: no rescue, no writes" bash -c "! grep -Eq '^(rescue|mutation)' \"$EVENTS\""

backoff_case limit "$(result_line "You've hit your monthly spend limit")"
check "usage limit: no run started" no_run_started
check "usage limit: back-off logged once" [ "$(grep -c 'usage limit hit' "$GATE_LOG")" = 1 ]
check "usage limit: backoff-until is about 30 minutes ahead" [ "$(( $(cat "$TMP/limit/state/backoff-until") - $(date -u +%s) ))" -gt 1700 ]
check "usage limit: notification sent" grep -q '^notify' "$EVENTS"
run_gate limit
check "still backing off on the next check, nothing re-logged" [ "$(grep -c 'usage limit hit' "$GATE_LOG")" = 1 ]
check "still no run" no_run_started
echo 1 > "$TMP/limit/state/backoff-until"
run_gate limit
check "back-off over: resume is logged" logged "back-off over; resuming"
check "back-off over: run starts" started
RESET_AT=$(( $(date -u +%s) + 7200 )); backoff_case reset "$(rate_limit_line rejected $RESET_AT)"$'\n'"$(result_line "Usage limit reached" 429)"
check "reset time from the rejected event is used" [ "$(cat "$TMP/reset/state/backoff-until")" = "$RESET_AT" ]
backoff_case resetpast "$(rate_limit_line rejected $(( $(date -u +%s) - 7200 )))"$'\n'"$(result_line "Usage limit reached" 429)"
t=$(cat "$TMP/resetpast/state/backoff-until"); n=$(date -u +%s)
check "reset time in the past: 30 minute default" bash -c "[ $t -gt $((n + 1700)) ] && [ $t -le $((n + 1900)) ]"
backoff_case plainfail "Error: something else broke"
check "normal failure: run starts" started
check "normal failure: no back-off file" [ ! -e "$TMP/plainfail/state/backoff-until" ]
backoff_case limitexit0 "$(result_line 'usage limit')" "exit 0"
check "limit message but a clean exit: not a back-off" [ ! -e "$TMP/limitexit0/state/backoff-until" ]
ACME_NOTIFY=0 backoff_case quiet "$(result_line "rate limit exceeded")"
check "ACME_NOTIFY=0 silences notifications" [ ! -s "$EVENTS" ]
# Back-off still runs the orphan check; a limit death releases the claim instead of parking (BUL-13).
RUN_LOG_BODY="run w-20261106-1226-573f\n$(result_line 'You hit your usage limit')\nexit 1\n" orphan_case backoff_orphan 15 "In Progress" '[]'
check "limit death: issue goes back to Ready to implement" grep -q 'mutation:update.*"stateId": "rti-id"' "$EVENTS"
check "limit death: watcher removed" grep -q 'mutation:update.*"removedLabelIds": \["id-watcher"\]' "$EVENTS"
check "limit death: nobody is assigned" bash -c "! grep -q 'assigneeId\|owner-id\|needs-action-id' '$EVENTS'"
check "limit death: exactly one comment" [ "$(grep -c '^mutation:comment' "$EVENTS")" = 1 ]
check "limit death: the comment says the run hit a limit" grep -q 'mutation:comment.*Released after a usage limit' "$EVENTS"
check "limit death: release is logged" logged "released claim on ACM-9 after a usage limit"
check "limit death: no park" bash -c "! grep -q 'parked orphaned' '$GATE_LOG'"

# A limit in the last log is not this claim's death: no run ID, or no log with its ID, parks (BUL-13).
CLAIM_BODY="🤖 Claimed — session unknown, branch dev/acm-9-x" RUN_LOG_BODY="$(result_line 'You hit your usage limit')\nexit 1\n" orphan_case limitnoid 15 "In Progress" '[]'
check "limit log but no run ID: parked, not released" grep -q 'mutation:update.*needs-action-id' "$EVENTS"
check "limit log but no run ID: not released" bash -c "! grep -q 'Released after a usage limit' '$EVENTS'"
RUN_LOG_BODY="$(result_line 'You hit your usage limit')\nexit 1\n" orphan_case limitnolog 15 "In Progress" '[]'
check "limit log without the claim's run ID: parked, not released" grep -q 'mutation:update.*needs-action-id' "$EVENTS"
check "limit log without the claim's run ID: no release" bash -c "! grep -q 'Released after a usage limit' '$EVENTS'"

# A failing park write: the log says why, the gate stops after 3 attempts, notifies once, the board lists it (BUL-13).
: > "$EVENTS.fail"
orphan_case parkfail 15 "In Progress" '[]'
check "failed park: HTTP status and Linear's message are logged" logged 'Linear update failed \[HTTP 400: Forbidden'
check "failed park: the key is never logged" bash -c "! grep -q test-key '$GATE_LOG'"
run_gate parkfail; run_gate parkfail
check "failed park: three attempts" [ "$(grep -c '^reread' "$EVENTS")" = 3 ]
check "failed park: one notification at the limit" [ "$(grep -c '^notify' "$EVENTS")" = 1 ]
check "failed park: the issue is listed as stuck" grep -qx ACM-9 "$TMP/parkfail/state/park-stuck"
run_gate parkfail; run_gate parkfail
check "failed park: no further attempts during the pause" [ "$(grep -c '^reread' "$EVENTS")" = 3 ]
check "failed park: still one notification" [ "$(grep -c '^notify' "$EVENTS")" = 1 ]
# the pause ends: it tries again, without a second notification
sed -i.bak 's/^ACM-9 \([0-9]*\) [0-9]* /ACM-9 \1 1 /' "$TMP/parkfail/state/park-failures"
run_gate parkfail
check "failed park: retries after the pause" [ "$(grep -c '^reread' "$EVENTS")" = 4 ]
check "failed park: still one notification after the retry" [ "$(grep -c '^notify' "$EVENTS")" = 1 ]
# a success clears the record
rm -f "$EVENTS.fail"; sed -i.bak 's/^ACM-9 \([0-9]*\) [0-9]* /ACM-9 \1 1 /' "$TMP/parkfail/state/park-failures"
run_gate parkfail
check "park success clears the failure record" [ ! -s "$TMP/parkfail/state/park-failures" ]
check "park success clears the stuck list" [ ! -s "$TMP/parkfail/state/park-stuck" ]

# A dead claim does not block the sweep: the gate lists it for the run (BUL-13).
: > "$EVENTS.fail"
orphan_case deadclaim 15 "In Progress" '[]'
jq '.data.issues.nodes += [{"identifier":"ACM-1","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"Ready to implement"},"labels":{"nodes":[]},"inverseRelations":{"nodes":[]}}]' "$TMP/response.json" > "$TMP/response.json.new" && mv "$TMP/response.json.new" "$TMP/response.json"
run_gate deadclaim
rm -f "$EVENTS.fail"
check "dead claim: the sweep still starts for the Ready issue" started
check "dead claim: the run's procedures list the dead claim" grep -qx ACM-9 "$(ls -d "$TMP"/deadclaim/logs/run-*.procedures | head -n 1)/dead-claims.txt"
check "dead claim: the claim is not itself picked as stale work" bash -c "! grep -q 'starting watcher run for:.*ACM-9' '$TMP/deadclaim/logs/gate.log'"

# Back-off still triggers on a stream-json log that ends with a limit message.
echo '{"data":{"issues":{"nodes":[{"identifier":"ACM-1","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"Ready to implement"},"labels":{"nodes":[]},"inverseRelations":{"nodes":[]}}]}}}' > "$TMP/response.json"
backoff_case streamjson '{"type":"system","subtype":"init"}
{"type":"result","subtype":"success","is_error":true,"result":"You'"'"'ve hit your monthly spend limit"}'
check "stream-json log ending in a limit message: back-off starts" [ -f "$TMP/streamjson/state/backoff-until" ]
check "stream-json back-off: no run started" no_run_started

finish_tests
