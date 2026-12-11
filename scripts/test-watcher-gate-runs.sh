#!/bin/bash
# Watcher gate: PR upkeep, sleep gaps, the lock, stuck runs, size caps and log pruning.
# Part of the watcher gate tests (lib-watcher-gate-test.sh has the shared setup); runs on its own.
#
#   scripts/test-watcher-gate-runs.sh
. "$(dirname "$0")/lib-watcher-gate-test.sh"

cp "$TMP/no-sweep.json" "$TMP/response.json"
setup up-dry
out=$(PRS_FILE="$TMP/prs.json" run_gate up-dry --dry-run 2>&1)
check "dry run lists BEHIND, DIRTY and red PRs only" [ "$(upkeep_prs "$out")" = "#1 #2 #3 " ]
setup up-none
out=$(run_gate up-none --dry-run 2>&1)
check "no PRs: no work" [ "$out" = "no watcher work" ]

# BUL-64: a pull request from a fork starts no upkeep run, whatever its branch, merge state or checks.
cp "$TMP/no-sweep.json" "$TMP/response.json"
{ echo "["
  pr 11 dev/acm-11-fork-behind false BEHIND SUCCESS | jq -c '.isCrossRepository = true'; echo ,
  pr 12 dev/acm-12-fork-red false BLOCKED FAILURE | jq -c '.isCrossRepository = true'; echo ,
  pr 13 dev/acm-13-own false BEHIND SUCCESS | jq -c '.isCrossRepository = false'
  echo "]"; } > "$TMP/prs-fork.json"
setup up-fork
out=$(PRS_FILE="$TMP/prs-fork.json" run_gate up-fork --dry-run 2>&1)
check "fork PRs (behind or red) start no upkeep; the same-repo PR still does" [ "$(upkeep_prs "$out")" = "#13 " ]
{ echo "["; pr 11 dev/acm-11-fork-behind false BEHIND SUCCESS | jq -c '.isCrossRepository = true'; echo "]"; } > "$TMP/prs-fork-only.json"
setup up-fork2
out=$(PRS_FILE="$TMP/prs-fork-only.json" run_gate up-fork2 --dry-run 2>&1)
check "only a fork PR: no watcher work" [ "$out" = "no watcher work" ]


# BUL-33: no upkeep for a PR whose issue is claimed or waiting for a finish run.
for held in claimed pending; do
  setup up-$held; mkdir -p "$TMP/up-$held/state"
  # pending: the check that ended the claim; the tracker reply it read still shows `watcher`, and the finish run waits for the next check
  lbl='[{"id":"w1","name":"watcher"}]'
  [ $held = pending ] && echo 'ACM-1 head1' > "$TMP/up-$held/state/finish-pending"
  cat > "$TMP/response.json" <<JSON
{"data":{"issues":{"nodes":[{"id":"u1","identifier":"ACM-1","branchName":"dev/acm-1-behind","updatedAt":"$(date -u '+%Y-%m-%dT%H:%M:%S.000Z')","state":{"name":"In Review"},"labels":{"nodes":$lbl},"inverseRelations":{"nodes":[]}}]}}}
JSON
  out=$(PRS_FILE="$TMP/prs.json" run_gate up-$held --dry-run 2>&1)
  check "$held issue: no upkeep for its PR, others still get it" [ "$(upkeep_prs "$out")" = "#2 #3 " ]
done
cp "$TMP/no-sweep.json" "$TMP/response.json"

# Launch records head + base; same pair does not relaunch.
setup up-run
PRS_FILE="$TMP/prs.json" run_gate up-run
check "upkeep run starts" logged "starting PR upkeep run for: #1 #2 #3"
check "upkeep run gets the upkeep prompt" grep -q '^upkeep-prompt' "$TMP/up-run/claude-head.prompt"
check "upkeep run is told the PR numbers" grep -q '#1 #2 #3' "$TMP/up-run/claude-head.prompt"
check "state records head and base" grep -q '^1 head1 base1 1 done$' "$TMP/up-run/state/upkeep-state"
check "upkeep leaves the sweep fingerprint alone" [ ! -f "$TMP/up-run/state/last-launch" ]
out=$(PRS_FILE="$TMP/prs.json" run_gate up-run --dry-run 2>&1)
check "same head+base does not relaunch" [ -z "$(upkeep_prs "$out")" ]
out=$(BASE_SHA_FAKE=base2 PRS_FILE="$TMP/prs.json" run_gate up-run --dry-run 2>&1)
check "new base relaunches (2nd attempt)" [ "$(upkeep_prs "$out")" = "#1 #2 #3 " ]
BASE_SHA_FAKE=base2 PRS_FILE="$TMP/prs.json" run_gate up-run
check "2nd attempt is counted" grep -q '^1 head1 base2 2 done$' "$TMP/up-run/state/upkeep-state"
out=$(BASE_SHA_FAKE=base3 PRS_FILE="$TMP/prs.json" run_gate up-run --dry-run 2>&1)
check "3rd attempt for the same head does not launch" [ -z "$(upkeep_prs "$out")" ]
sed 's/"head1"/"head1b"/' "$TMP/prs.json" > "$TMP/prs-newhead.json"
out=$(BASE_SHA_FAKE=base3 PRS_FILE="$TMP/prs-newhead.json" run_gate up-run --dry-run 2>&1)
check "a new head starts a fresh count (others stay capped)" [ "$(upkeep_prs "$out")" = "#1 " ]

# BUL-16: a run that did not finish is retried. A clean exit records "done"; anything else leaves "started".
printf '#!/bin/bash\nexit 3\n' > "$TMP/failing-claude"; chmod +x "$TMP/failing-claude"
setup up-fail
PRS_FILE="$TMP/prs.json" TEST_CLAUDE="$TMP/failing-claude" run_gate up-fail
check "failed run leaves the record as started" grep -q '^1 head1 base1 1 started$' "$TMP/up-fail/state/upkeep-state"
out=$(PRS_FILE="$TMP/prs.json" run_gate up-fail --dry-run 2>&1)
check "same head+base relaunches after a run that did not finish" [ "$(upkeep_prs "$out")" = "#1 #2 #3 " ]
PRS_FILE="$TMP/prs.json" TEST_CLAUDE="$TMP/failing-claude" run_gate up-fail
check "the retry is counted" grep -q '^1 head1 base1 2 started$' "$TMP/up-fail/state/upkeep-state"
out=$(PRS_FILE="$TMP/prs.json" run_gate up-fail --dry-run 2>&1)
check "retries stop at the attempt cap" [ -z "$(upkeep_prs "$out")" ]
setup up-old
mkdir -p "$TMP/up-old/state"; printf '1 head1 base1 1\n' > "$TMP/up-old/state/upkeep-state"
out=$(PRS_FILE="$TMP/prs.json" run_gate up-old --dry-run 2>&1)
check "an old record without an outcome counts as done" [ "$(upkeep_prs "$out")" = "#2 #3 " ]

# BUL-16: a gh call that hangs is cut off at the timeout and the tick ends cleanly.
printf '#!/bin/bash\nexec sleep 20\n' > "$TMP/hung-gh"; chmod +x "$TMP/hung-gh"
setup up-hung
start=$(date +%s)
FAKE_CLAUDE_HEAD_FILE="$TMP/up-hung/claude-head" ACME_REPO="$CHECKOUT" CLAUDE_BIN="$TMP/fake-claude" GH_BIN="$TMP/hung-gh" \
  NET_CALL_TIMEOUT_SECONDS=1 ACME_STATE_DIR="$TMP/up-hung/state" ACME_LOG_DIR="$TMP/up-hung/logs" \
  ACME_FAKE_RESPONSE="$TMP/response.json" ACME_FAKE_BASE_SHA=base1 "$GATE" >/dev/null 2>&1
check "hung gh: the tick returns within the timeout" [ $(( $(date +%s) - start )) -lt 10 ]
check "hung gh: logged, nothing started" grep -q 'gh pr list failed' "$TMP/up-hung/logs/gate.log"

# BUL-16: a long gap between ticks is logged once, and a live run is not punished for it.
setup gap1
mkdir -p "$TMP/gap1/state" "$TMP/gap1/logs"; echo $(( $(date -u +%s) - 7200 )) > "$TMP/gap1/state/last-tick"
run_gate gap1
check "sleep gap is logged" grep -q 'sleep gap: no gate tick for 120 min' "$TMP/gap1/logs/gate.log"
run_gate gap1
check "the gap is logged once" [ "$(grep -c 'sleep gap: no gate tick' "$TMP/gap1/logs/gate.log")" = 1 ]
setup gap2
mkdir -p "$TMP/gap2/state" "$TMP/gap2/logs"; echo $(( $(date -u +%s) - 120 )) > "$TMP/gap2/state/last-tick"
run_gate gap2
check "a normal tick logs no gap" bash -c "! grep -q 'sleep gap' '$TMP/gap2/logs/gate.log'"

# Lock: upkeep never starts while a run holds it.
setup up-lock
mkdir -p "$TMP/up-lock/state/watcher.lock"
sleep 30 & holder=$!
printf '%s\t%s\t%s\n' "$holder" "$(date -u +%s)" "$(ps -o lstart= -p $holder | sed 's/^ *//')" > "$TMP/up-lock/state/watcher.lock/info"
ACME_REPO="$CHECKOUT" ACME_STATE_DIR="$TMP/up-lock/state" ACME_LOG_DIR="$TMP/up-lock/logs" \
  ACME_FAKE_RESPONSE="$TMP/response.json" ACME_FAKE_PRS="$TMP/prs.json" ACME_FAKE_BASE_SHA=base1 \
  CLAUDE_BIN="$TMP/fake-claude" FAKE_CLAUDE_HEAD_FILE="$TMP/up-lock/claude-head" "$GATE"
kill $holder 2>/dev/null; wait $holder 2>/dev/null
check "no upkeep run while a run holds the lock" [ ! -f "$TMP/up-lock/claude-head.prompt" ]
check "the holder's lock is kept" [ -d "$TMP/up-lock/state/watcher.lock" ]

# Sweep wins when both have work.
cp "$TMP/sweep.json" "$TMP/response.json"
setup up-both
PRS_FILE="$TMP/prs.json" run_gate up-both
GATE_LOG="$TMP/up-both/logs/gate.log"
check "sweep wins over upkeep" started
check "sweep gets the sweep prompt" grep -q '^prompt' "$TMP/up-both/claude-head.prompt"
check "no upkeep state when the sweep ran" [ ! -f "$TMP/up-both/state/upkeep-state" ]
out=$(PRS_FILE="$TMP/prs.json" run_gate up-both --dry-run 2>&1)
check "suppressed sweep (same work < 1h) falls through to upkeep" [ "$(upkeep_prs "$out")" = "#1 #2 #3 " ]


cp "$TMP/no-sweep.json" "$TMP/response.json"
: > "$EVENTS"
stuck_lock idle sleep old 10; P=$STUCK_PID
KILL_GRACE_SECONDS=0 run_gate idle
check "idle log, first check: only records CPU, not killed" alive $P
check "first check stores the CPU reading" [ -s "$TMP/idle/state/watcher.lock/cpu" ]
out=$(run_gate idle --dry-run 2>&1)
check "dry run says it would kill" grep -q 'looks stuck (no output for' <<< "$out"
check "dry run left the process alone" alive $P
KILL_GRACE_SECONDS=0 run_gate idle
wait $P 2>/dev/null
check "idle log and no CPU: killed" dead $P
check "log gets the killed: line as its last line" last_line_is "$TMP/idle/logs/run-20261106-120000.log" '^killed: no output for [0-9]* min$'
check "lock removed after the kill" [ ! -d "$TMP/idle/state/watcher.lock" ]
check "kill is logged" logged "killed watcher run $P after .*no output for"
check "kill sends a notification" grep -q '^notify.*killed' "$EVENTS"
check "kill makes no Linear writes" untouched
# The kill ends the tick: with a Ready issue waiting, no Claude run starts in the same tick.
cp "$TMP/sweep.json" "$TMP/response.json"
stuck_lock killnoclaude sleep old 10; P=$STUCK_PID
KILL_GRACE_SECONDS=0 run_gate killnoclaude; KILL_GRACE_SECONDS=0 run_gate killnoclaude
wait $P 2>/dev/null
check "stuck-run kill with work waiting: the run is killed" dead $P
check "stuck-run kill with work waiting: no Claude call" no_claude killnoclaude
cp "$TMP/no-sweep.json" "$TMP/response.json"

# A stuck run is recorded in the project that started it (the lock's meta names its state dir), not in the one whose gate kills it.
stuck_lock killfor sleep old 10; P=$STUCK_PID
mkdir -p "$TMP/killfor-owner"
printf '{"id":"x","kind":"sweep","project":"other","state":"%s","issues":[]}\n' "$TMP/killfor-owner" > "$TMP/killfor/state/watcher.lock/meta"
KILL_GRACE_SECONDS=0 run_gate killfor
KILL_GRACE_SECONDS=0 run_gate killfor
wait $P 2>/dev/null
check "another project's stuck run is killed too" dead $P
check "its summary goes to the state dir of the project that started it" [ -s "$TMP/killfor-owner/runs.jsonl" ]
check "...and not to the killing gate's" [ ! -e "$TMP/killfor/state/runs.jsonl" ]

stuck_lock busy busy old 10; P=$STUCK_PID
KILL_GRACE_SECONDS=0 run_gate busy; sleep 1
KILL_GRACE_SECONDS=0 run_gate busy
check "idle log but busy CPU: not killed" alive $P
check "busy run keeps its lock" [ -d "$TMP/busy/state/watcher.lock" ]
reap $P

stuck_lock recent sleep new 10; P=$STUCK_PID
KILL_GRACE_SECONDS=0 run_gate recent; KILL_GRACE_SECONDS=0 run_gate recent
check "recent log and no CPU: not killed" alive $P
reap $P

# BUL-16: sleep time does not count against a live run. The run is 100 min in with a 90 min cap, but 30 min of
# that was a sleep (slept file) so it has used 70; and a log silent since before the wake gets a fresh idle window.
stuck_lock slept sleep new 100 '90\tM'; P=$STUCK_PID
echo 1800 > "$TMP/slept/state/watcher.lock/slept"
KILL_GRACE_SECONDS=0 run_gate slept
check "slept time is given back to the size cap" alive $P
reap $P
stuck_lock wake sleep old 10; P=$STUCK_PID
date -u +%s > "$TMP/wake/state/last-wake"
KILL_GRACE_SECONDS=0 run_gate wake; KILL_GRACE_SECONDS=0 run_gate wake
check "log silent only because of a sleep: not killed" alive $P
reap $P

# Size caps (recent log, so only the cap can kill).
cap_case() {  # cap_case <name> <minutes since start> <cap line or empty> <killed|alive>
  stuck_lock "$1" sleep new "$2" "$3"; local p=$STUCK_PID
  KILL_GRACE_SECONDS=0 run_gate "$1"
  if [ "$4" = killed ]; then wait $p 2>/dev/null; check "$1: killed" dead $p
  else check "$1: not killed" alive $p; reap $p; fi
}
cap_case capS 50 '45\tS' killed
check "size S: killed: line names the limit and size" last_line_is "$TMP/capS/logs/run-20261106-120000.log" '^killed: over the 45 min limit for size S$'
cap_case capSok 40 '45\tS' alive
cap_case capNone 140 '' alive
cap_case capNone2 155 '' killed
check "no size known: 150 min cap" last_line_is "$TMP/capNone2/logs/run-20261106-120000.log" 'over the 150 min limit'

# The cap is recorded at launch from the largest size label of the run's issues.
size_case() {  # size_case <name> <expected log text> <labels json for ACM-1> [labels json for ACM-2]
  setup "$1"
  cat > "$TMP/response.json" <<JSON
{"data":{"issues":{"nodes":[{"identifier":"ACM-1","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"Ready to implement"},"labels":{"nodes":$3},"inverseRelations":{"nodes":[]}},{"identifier":"ACM-2","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"Ready to implement"},"labels":{"nodes":${4:-[]}},"inverseRelations":{"nodes":[]}}]}}}
JSON
  run_gate "$1"
  check "launch records $2" logged "$2"
}
# the cap is the sum of the per-issue caps (S 45, M 90, L 150, none 150), at most 240.
size_case szS "cap 90 min, size S" '[{"name":"S"},{"name":"web"}]' '[{"name":"S"}]'
size_case szS1 "cap 195 min, size S" '[{"name":"S"}]'
size_case szNone "cap 240 min, size unknown" '[{"name":"web"}]'
cp "$TMP/no-sweep.json" "$TMP/response.json"
setup szUp; PRS_FILE="$TMP/prs.json" run_gate szUp
check "upkeep launch records 150 min" logged "cap 150 min, size upkeep"
check "runs are started with stream-json and verbose" bash -c "grep -qx -- stream-json '$TMP/szUp/claude-head.args' && grep -qx -- --verbose '$TMP/szUp/claude-head.args'"

# After a kill the orphan recovery parks the issue and the comment carries the kill reason.
: > "$EVENTS"
stuck_lock parked sleep old 10; P=$STUCK_PID
mk_response 15 "In Progress"; echo '[]' > "$FAKE_GH_PRS"; reread_json "In Progress" watcher
KILL_GRACE_SECONDS=0 run_gate parked; KILL_GRACE_SECONDS=0 run_gate parked; wait $P 2>/dev/null
run_gate parked
check "kill then orphan recovery: issue parked" grep -q 'mutation:update' "$EVENTS"
check "parking comment includes the kill reason" grep -q 'mutation:comment.*killed: no output for' "$EVENTS"
check "parking comment names the gate kill as the cause" grep -q 'mutation:comment.*The gate killed the run' "$EVENTS"
cp "$TMP/no-sweep.json" "$TMP/response.json"

# Run log pruning: older than 14 days goes, newest 50 stay.
setup prune; mkdir -p "$TMP/prune/logs"
for i in $(seq 1 60); do f="$TMP/prune/logs/run-20261001-$(printf '%06d' $i).log"; echo x > "$f"; done
echo x > "$TMP/prune/logs/run-20200101-000000.log"; touch -t 202001010000 "$TMP/prune/logs/run-20200101-000000.log"
out=$(run_gate prune --dry-run 2>&1)
check "dry run prunes nothing" [ "$(ls "$TMP/prune/logs"/run-*.log | wc -l | tr -d " ")" = 61 ]
run_gate prune
check "log older than 14 days removed" [ ! -e "$TMP/prune/logs/run-20200101-000000.log" ]
check "newest 50 run logs kept" [ "$(ls "$TMP/prune/logs"/run-*.log | wc -l | tr -d " ")" = 50 ]

# BUL-30: a git fetch that hangs is cut off by the hard time limit (not only by the low-speed settings).
mkdir -p "$TMP/hungbin"
printf '#!/bin/bash\ncase " $* " in *" fetch "*) exec sleep 20 ;; esac\nexec %s "$@"\n' "$(command -v git)" > "$TMP/hungbin/git"
chmod +x "$TMP/hungbin/git"
cp "$TMP/sweep.json" "$TMP/response.json"
setup fetch-hung
start=$(date +%s)
PATH="$TMP/hungbin:$PATH" GIT_FETCH_HARD_SECONDS=1 run_gate fetch-hung
check "hung git fetch: the tick returns within the hard limit" [ $(( $(date +%s) - start )) -lt 15 ]
check "hung git fetch: logged, no run started" grep -q 'git fetch failed or timed out after 1s' "$TMP/fetch-hung/logs/gate.log"
check "hung git fetch: nothing was started" [ ! -f "$TMP/fetch-hung/claude-head" ]

# BUL-30: with limits.keep_awake_during_run on (the default) a run starts under caffeinate; with it off, it does not.
mkdir -p "$TMP/awakebin"
cat > "$TMP/awakebin/caffeinate" <<'EOS'
#!/bin/bash
echo "$*" >> "$CAFFEINATE_LOG"
[ "$1" = -i ] && shift
exec "$@"
EOS
chmod +x "$TMP/awakebin/caffeinate"
export CAFFEINATE_LOG="$TMP/caffeinate.log"
cp "$TMP/sweep.json" "$TMP/response.json"
setup awake-on
: > "$CAFFEINATE_LOG"
PATH="$TMP/awakebin:$PATH" run_gate awake-on
check "keep awake on: the run is started and fake claude ran" [ -f "$TMP/awake-on/claude-head" ]
check "keep awake on: the run starts under caffeinate -i" grep -q "^-i .*fake-claude" "$CAFFEINATE_LOG"
setup awake-off
yq -i '.limits.keep_awake_during_run = false' "$TMP/awake-off/seed/factory.yaml"
git -C "$TMP/awake-off/seed" commit -qam "keep awake off" && git -C "$TMP/awake-off/seed" push -q origin HEAD:main
git -C "$CHECKOUT" fetch -q origin   # the gate reads factory.yaml from the checkout's origin/main
: > "$CAFFEINATE_LOG"
PATH="$TMP/awakebin:$PATH" run_gate awake-off
check "keep awake off: the run is started" [ -f "$TMP/awake-off/claude-head" ]
check "keep awake off: caffeinate is not used" [ ! -s "$CAFFEINATE_LOG" ]

finish_tests
