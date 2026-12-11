#!/bin/bash
# Watcher gate automation (automation.pickup and automation.merge): the gate moves eligible Spec issues to Ready to
# implement and merges eligible pull requests. Each safety condition and limit has a case where it alone stops the step.
# Part of the watcher gate tests (lib-watcher-gate-test.sh has the shared setup); runs on its own.
# The skipped-file merge cases and the notes on the issue are in test-watcher-gate-automation-notes.sh.
#
#   scripts/test-watcher-gate-automation.sh
. "$(dirname "$0")/lib-watcher-gate-test.sh"

cat > "$TMP/fake-gh2" <<'FAKE'
#!/bin/bash
echo "gh $*" >> "$EVENTS"
if [ "$1 $2" = "pr merge" ]; then
  [ -n "${FAKE_GH_MERGE_FAIL:-}" ] && { echo "Head branch was modified. Review and try the merge again."; exit 1; }
  exit 0
fi
cat "$FAKE_GH_PRS"
FAKE
chmod +x "$TMP/fake-gh2"
export GH_BIN="$TMP/fake-gh2"

NOW_E=$(date -u +%s)
iso_ago() { date -u -r $((NOW_E - $1 * 60)) '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -d "@$((NOW_E - $1 * 60))" '+%Y-%m-%dT%H:%M:%SZ'; }

# cfg <name> <yaml lines>: the fixture config plus an automation block
cfg() { { cat "$ROOT/scripts/fixtures/acme.factory.yaml"; printf '%s\n' "${@:2}"; } > "$TMP/$1.yaml"; }
ON_BOTH=(automation: "  pickup: {enabled: true}" "  merge: {enabled: true}")
agate() { # agate <case name> <config name> [gate args]: runs the gate with that config
  local n=$1 c=$2; shift 2
  FACTORY_CONFIG="$TMP/$c.yaml" run_gate "$n" "$@"
}
mutated() { grep -q "$1" "$EVENTS"; }
no_mutation() { [ "$(grep -c '^mutation' "$EVENTS")" = 0 ]; }

# ---------------- pickup ----------------
GOOD_DESC=$'## Spec\nDo the thing.\n\n### Details\n* one\n\n## Acceptance criteria\n- [ ] It works\n'
mk_spec() { # uses SPEC_DESC SPEC_AGE SPEC_LABELS SPEC_REL
  jq -n --arg d "${SPEC_DESC-$GOOD_DESC}" --arg u "$(iso_ago "${SPEC_AGE:-120}")" --arg l "${SPEC_LABELS-S}" --argjson rel "${SPEC_REL:-[]}" --argjson cm "${SPEC_COMMENTS:-[]}" \
    '{data:{issues:{nodes:[{id:"u-s1", identifier:"ACM-7", createdAt:$u, updatedAt:$u, description:$d,
       labels:{nodes:($l | split(",") | map(select(. != "") | {name: .}))}, inverseRelations:{nodes:$rel}, comments:{nodes:$cm}}]}}}' > "$TMP/autospec.json"
}
pcase() { # pcase <name> <config name> [gate args]; the spec comes from the SPEC_* variables
  setup "$1"; : > "$EVENTS"; cp "$TMP/no-sweep.json" "$TMP/response.json"; mk_spec
  agate "$1" "$2" "${@:3}"
}
moved() { mutated 'mutation:update.*"stateId": "rti-id"'; }
not_moved() { ! moved; }
why() { grep -q "ACM-7: not picked up: $1" "$GATE_LOG"; }

cfg off "automation:" "  pickup: {enabled: false}"
cfg on "${ON_BOTH[@]}"

pcase pdef off
check "pickup: switch off and no label: nothing moves" no_mutation
check "pickup: switch off and no label: no reason logged" bash -c "! grep -q 'ACM-7' '$GATE_LOG'"
pcase pdef2 on
check "pickup: moves an eligible Spec issue to Ready to implement" moved
check "pickup: comments Picked up automatically" mutated 'mutation:comment.*Picked up automatically'
check "pickup: the pickup is recorded" grep -q '^ACM-7 ' "$TMP/pdef2/state/auto-picked"
agate pdef2 on
check "pickup: an issue picked up before is not moved again" bash -c "[ \$(grep -c 'stateId.*rti-id' '$EVENTS') = 1 ]"
check "pickup: the reason is the earlier pickup" why "the gate picked it up before"

SPEC_LABELS=S,needs-human pcase psafe1 on;   check "pickup: needs-human alone stops it" not_moved; check "pickup: ... and says why" why "it has needs-human"
SPEC_LABELS=S,agent-question pcase psafe2 on; check "pickup: agent-question alone stops it" not_moved
SPEC_REL='[{"type":"blocks","issue":{"identifier":"ACM-3","state":{"type":"started"}}}]' pcase psafe3 on
check "pickup: an open blocker alone stops it" not_moved; check "pickup: ... and names it" why "blocked by ACM-3"
SPEC_REL='[{"type":"blocks","issue":{"identifier":"ACM-3","state":{"type":"completed"}}},{"type":"blocks","issue":{"identifier":"ACM-4","state":{"type":"canceled"}}}]' pcase psafe3b on
check "pickup: completed and canceled blockers do not stop it" moved
SPEC_DESC=$'## Spec\nDo it.\n' pcase psafe4 on;  check "pickup: a missing section alone stops it" not_moved; check "pickup: ... and names it" why "section Acceptance criteria is missing"
SPEC_DESC=$'## Spec\n\n## Acceptance criteria\n- [ ] ok\n' pcase psafe5 on; check "pickup: an empty section alone stops it" not_moved; check "pickup: ... and says empty" why "section Spec is empty"
SPEC_DESC=$'## Spec\nDo it.\n\n## Acceptance criteria\nIt should work.\n- [ ]\n' pcase psafe6 on; check "pickup: Acceptance criteria without a filled checkbox alone stops it" not_moved
SPEC_AGE=5 pcase psafe7 on; check "pickup: a change inside the quiet period alone stops it" not_moved; check "pickup: ... and says why" why "changed recently; the quiet period ends at"
SPEC_DESC="🤖 Filed by planner"$'\n\n'"$GOOD_DESC" pcase psafe8 on; check "pickup: an agent-filed issue alone is not picked up" not_moved; check "pickup: ... and names the label" why "an agent filed it"
setup psafe9; : > "$EVENTS"; cp "$TMP/no-sweep.json" "$TMP/response.json"; mk_spec; mkdir -p "$TMP/psafe9/state"; echo "ACM-7 $NOW_E" > "$TMP/psafe9/state/auto-picked"
agate psafe9 on; check "pickup: an issue the gate picked up before (back in Spec) alone stops it" not_moved
SPEC_LABELS=L pcase plim1 on; check "pickup: a size outside sizes alone stops it" not_moved; check "pickup: ... and says why" why "size L is not in S, M"
SPEC_LABELS= pcase plim1b on; check "pickup: no size alone stops it" not_moved
setup plim2; : > "$EVENTS"; cp "$TMP/no-sweep.json" "$TMP/response.json"; mk_spec; mkdir -p "$TMP/plim2/state"
printf 'ACM-1 %s\nACM-2 %s\nACM-3 %s\n' "$((NOW_E - 100))" "$((NOW_E - 200))" "$((NOW_E - 300))" > "$TMP/plim2/state/auto-picked"
SPEC_LABELS=S agate plim2 on; check "note: the daily maximum is written as a reason" mutated 'mutation:comment.*Not picked up automatically:\*\* the daily maximum of 3'; check "pickup: the daily maximum alone stops it" not_moved; check "pickup: ... and says why" why "the daily maximum of 3"
SPEC_LABELS=S pcase pok on; check "pickup: a size inside sizes is fine" moved

# labels
SPEC_LABELS=S,auto-pickup,no-auto-pickup pcase plab1 on;   check "pickup: no-auto-pickup beats auto-pickup" not_moved
SPEC_LABELS=S,no-auto-pickup pcase plab2 on;               check "pickup: no-auto-pickup beats the switch" not_moved
SPEC_LABELS=S,auto-pickup pcase plab3 off;                 check "pickup: auto-pickup beats a switch that is off" moved
SPEC_LABELS=L,auto-pickup pcase plab4 off;                 check "pickup: auto-pickup lifts the size limit" moved
setup plab5; : > "$EVENTS"; cp "$TMP/no-sweep.json" "$TMP/response.json"; SPEC_LABELS=S,auto-pickup mk_spec; mkdir -p "$TMP/plab5/state"
printf 'ACM-1 %s\nACM-2 %s\nACM-3 %s\n' "$((NOW_E - 100))" "$((NOW_E - 200))" "$((NOW_E - 300))" > "$TMP/plab5/state/auto-picked"
SPEC_LABELS=S,auto-pickup agate plab5 on;                  check "pickup: auto-pickup lifts the daily maximum" moved
SPEC_LABELS=auto-pickup,needs-human pcase plab6 on;        check "pickup: auto-pickup does not lift needs-human" not_moved
SPEC_LABELS=auto-pickup SPEC_REL='[{"type":"blocks","issue":{"identifier":"ACM-3","state":{"type":"started"}}}]' pcase plab7 on; check "pickup: auto-pickup does not lift a blocker" not_moved
SPEC_LABELS=auto-pickup SPEC_DESC=$'## Spec\nx\n' pcase plab8 on; check "pickup: auto-pickup does not lift a missing section" not_moved
SPEC_LABELS=auto-pickup SPEC_AGE=2 pcase plab9 on;         check "pickup: auto-pickup does not lift the quiet period" not_moved
SPEC_LABELS=S,auto-pickup SPEC_DESC="🤖 Filed by planner"$'\n\n'"$GOOD_DESC" pcase plab10 on; check "pickup: auto-pickup lets an agent-filed issue through" moved
pcase pdry on --dry-run > "$TMP/pdry.out"
check "pickup: dry run changes nothing" no_mutation
check "pickup: dry run says what it would do" grep -q "ACM-7: would pick up" "$TMP/pdry.out"
check "pickup: dry run records nothing" [ ! -e "$TMP/pdry/state/auto-picked" ]
SPEC_LABELS=L pcase pdry2 on --dry-run > "$TMP/pdry2.out"
check "pickup: dry run says what stops an issue" grep -q "ACM-7: not picked up: size L" "$TMP/pdry2.out"
check "pickup: dry run writes no comment" no_mutation
# a reason is logged once
SPEC_AGE=5 pcase ponce on; agate ponce on; agate ponce on
check "pickup: a reason is logged once until it changes" bash -c "[ \$(grep -c 'ACM-7: not picked up' '$TMP/ponce/logs/gate.log') = 1 ]"
# an invalid automation block
cfg bad "automation:" "  pickup: {enabled: yes_please, sizes: [S, XL]}"
pcase pbad bad
check "config: an invalid automation block is reported" grep -q 'config: automation.pickup.enabled: expected bool' "$TMP/pbad/logs/gate.log"
check "config: ... and turns nothing on" no_mutation

# ---------------- merge ----------------
# mk_merge <name>: a repo with branch dev/acm-5-x one commit ahead of main; sets HEAD_SHA
mk_merge() {
  : > "$EVENTS"
  if [ -z "${SKIP_SETUP:-}" ]; then setup_merge "$1"; return 0; fi   # the branch is part of the copied fixture
  local s="$TMP/$1/seed"
  git -C "$s" checkout -q -b dev/acm-5-x
  echo change > "$s/feature.txt"; git -C "$s" add -A; git -C "$s" commit -qm feature; git -C "$s" push -q origin dev/acm-5-x
  HEAD_SHA=$(git -C "$s" rev-parse HEAD); SEED=$s
}
# mk_ready: autoready.json, response.json and gh-prs.json from R_* variables and an optional jq edit of the PR
mk_ready() { # mk_ready [jq expression editing the PR list]
  local ready_at; ready_at=$(iso_ago "${R_AGE:-120}")
  jq -n --arg l "${R_LABELS:-S}" --arg r "$ready_at" --arg rec "$(iso_ago $((${R_AGE:-120} + 1)))" --arg sha "${R_SHA:-$HEAD_SHA}" --argjson extra "${R_COMMENTS:-[]}" --arg record "${R_RECORD-Auto-merge: yes ${R_SHA:-$HEAD_SHA}}" '
    {data:{issues:{nodes:[{id:"u-r5", identifier:"ACM-5", branchName:"dev/acm-5-x", updatedAt:$r,
      labels:{nodes:($l | split(",") | map(select(. != "") | {name: .}))},
      history:{nodes:[{createdAt:$r, toState:{name:"Ready"}}]},
      comments:{nodes:([{body:("🤖 Ready for your review.\n" + $record), createdAt:$rec}] + $extra)}}]}}}' > "$TMP/autoready.json"
  jq '{data:{issues:{nodes:[.data.issues.nodes[0] | {id, identifier, branchName, updatedAt, state:{name:"Ready"}, labels, inverseRelations:{nodes:[]}}]}}}' "$TMP/autoready.json" > "$TMP/response.json"
  jq -n --arg h "${PR_HEAD:-$HEAD_SHA}" '[{number:5, headRefOid:$h, headRefName:"dev/acm-5-x", baseRefName:"main", isDraft:false, isCrossRepository:false,
    mergeable:"MERGEABLE", reviewDecision:"", latestReviews:[], reviews:[], comments:[],
    statusCheckRollup:[{__typename:"CheckRun", name:"CI OK", status:"COMPLETED", conclusion:"SUCCESS"}],
    files:[{path:"src/a.txt", additions:10, deletions:2}], changedFiles:1, additions:10, deletions:2}]' | jq "${1:-.}" > "$TMP/gh-prs.json"
}
mcase() { # mcase <name> <config name> [jq PR edit] [gate args]
  mk_merge "$1"; mk_ready "${3:-.}"; : > "$EVENTS"; rm -f "$EVENTS.queries"; agate "$1" "$2" "${@:4}"
}
merged() { mutated "gh pr merge 5 --squash --match-head-commit $HEAD_SHA"; }
not_merged() { ! mutated 'gh pr merge'; }
mwhy() { grep -q "ACM-5: not merged: .*$1" "$GATE_LOG"; }

cfg moff "automation:" "  merge: {enabled: false}"
cfg mon "automation:" "  merge: {enabled: true}"

mcase m0 moff
check "merge: switch off and no label: nothing merges" not_merged
check "merge: switch off and no label: no query, no mutation" bash -c "! grep -q AutoReady '$EVENTS.queries' 2>/dev/null && ! grep -q '^mutation' '$EVENTS'"
mcase m1 mon
check "merge: an eligible pull request is merged at its checked commit" merged
check "merge: the comment says Merged automatically with the commit" mutated "mutation:comment.*Merged automatically.*${HEAD_SHA:0:7}"
check "merge: a notification is sent" mutated 'notify .*merged automatically'
check "merge: the gh call does not use --auto" bash -c "! grep -q -e '--auto' '$EVENTS'"
agate m1 mon
check "merge: a merged issue is not merged again" bash -c "[ \$(grep -c 'gh pr merge' '$EVENTS') = 1 ]"

R_LABELS=S,watcher mcase ms1 mon;            check "merge: a watcher label alone stops it" not_merged
R_LABELS=S,agent:upkeep mcase ms2 mon;       check "merge: an agent label alone stops it" not_merged
R_LABELS=S,needs-human mcase ms3 mon;        check "merge: needs-human alone stops it" not_merged
R_LABELS=S,agent-question mcase ms4 mon;     check "merge: agent-question alone stops it" not_merged
R_RECORD="" mcase ms5 mon;                   check "merge: no Auto-merge record alone stops it" not_merged; check "merge: ... and says why" mwhy "no Auto-merge line"
R_RECORD="Auto-merge: no — a user-visible change was not verified" mcase ms6 mon
check "merge: a recorded Auto-merge: no alone stops it" not_merged; check "merge: ... and quotes the reason" mwhy "not verified"
R_COMMENTS="[{\"body\":\"looks odd to me\",\"createdAt\":\"$(iso_ago 60)\"}]" mcase ms7 mon
check "merge: an owner comment on the issue since Ready alone stops it" not_merged
R_COMMENTS="[{\"body\":\"earlier note\",\"createdAt\":\"$(iso_ago 300)\"}]" mcase ms7b mon
check "merge: an owner comment from before Ready does not stop it" merged
R_COMMENTS="[{\"body\":\"🤖 fyi\",\"createdAt\":\"$(iso_ago 60)\"}]" mcase ms7c mon
check "merge: an agent comment does not stop it" merged
R_AGE=5 mcase ms8 mon;                       check "merge: the wait period alone stops it" not_merged; check "merge: ... and says waiting" mwhy "waiting"
mcase ms9 mon '.[0].isDraft = true';         check "merge: a draft alone stops it" not_merged
mcase ms10 mon '.[0].isCrossRepository = true'; check "merge: a pull request from a fork alone stops it" not_merged
mcase ms11 mon '.[0].headRefName = "other/x"'; check "merge: a branch off the prefix alone stops it" not_merged
mcase ms12 mon '.[0].baseRefName = "dev"';   check "merge: a base other than the default branch alone stops it" not_merged
mcase ms13 mon '.[0].statusCheckRollup = []'; check "merge: a missing required check alone stops it" not_merged
mcase ms14 mon '.[0].statusCheckRollup[0].conclusion = "FAILURE"'; check "merge: a failed required check alone stops it" not_merged
mcase ms15 mon '.[0].statusCheckRollup[0].status = "IN_PROGRESS"'; check "merge: a pending required check alone stops it" not_merged
mcase ms16 mon '.[0].statusCheckRollup += [{__typename:"CheckRun", name:"web", status:"COMPLETED", conclusion:"FAILURE"}]'
check "merge: another failed check alone stops it" not_merged; check "merge: ... and names it" mwhy "check web is failure"
mcase ms17 mon '.[0].statusCheckRollup += [{__typename:"CheckRun", name:"web", status:"QUEUED", conclusion:null}]'
check "merge: another pending check alone stops it" not_merged
mcase ms18 mon '.[0].mergeable = "CONFLICTING"'; check "merge: conflicts alone stop it" not_merged
mcase ms19 mon '.[0].reviewDecision = "CHANGES_REQUESTED"'; check "merge: a review requesting changes alone stops it" not_merged
mcase ms20 mon ".[0].comments = [{body:\"hold on\", createdAt:\"$(iso_ago 60)\"}]"; check "merge: an owner comment on the pull request since Ready alone stops it" not_merged
mcase ms21 mon '.[0].files = [{path:".github/workflows/ci.yml", additions:1, deletions:0}]'; check "merge: a protected path (.github/) alone stops it" not_merged; check "merge: ... and names it" mwhy "protected path .github/workflows/ci.yml"
mcase ms22 mon '.[0].files = [{path:"factory.yaml", additions:1, deletions:0}]'; check "merge: factory.yaml alone stops it" not_merged
mcase ms23 mon '.[0].files = [{path:"factory/prompts/rules.md", additions:1, deletions:0}]'; check "merge: the prompt templates directory alone stops it" not_merged
mcase ms24 mon '.[0].files = [{path:".claude/settings.json", additions:1, deletions:0}]'; check "merge: .claude/ alone stops it" not_merged
mcase ms25 mon '.[0].changedFiles = 300'; check "merge: too many files to check alone stops it" not_merged
cfg mprot "automation:" "  merge: {enabled: true, protected_paths: [src/secret]}"
mcase ms26 mprot '.[0].files = [{path:"src/secret/key.txt", additions:1, deletions:0}]'; check "merge: a configured protected path alone stops it" not_merged
R_LABELS=L mcase ml1 mon;                    check "merge: a size outside sizes alone stops it" not_merged; check "merge: ... and says why" mwhy "size L"
mcase ml2 mon '.[0].additions = 450';       check "merge: more than max_changed_lines alone stops it" not_merged; check "merge: ... and says why" mwhy "changed lines; the limit is 400"
mcase ml3 mon '.[0].additions = 300 | .[0].deletions = 99'; check "merge: exactly under the line limit merges" merged

# labels
R_LABELS=S,auto-merge,no-auto-merge mcase mb1 mon;  check "merge: no-auto-merge beats auto-merge" not_merged
R_LABELS=S,no-auto-merge mcase mb2 mon;             check "merge: no-auto-merge beats the switch" not_merged
R_LABELS=S,auto-merge mcase mb3 moff;               check "merge: auto-merge beats a switch that is off" merged
R_LABELS=L,auto-merge mcase mb4 mon '.[0].additions = 5000'; check "merge: auto-merge lifts the size and line limits" merged
R_LABELS=S,auto-merge mcase mb5 mon '.[0].files = [{path:".github/x", additions:1, deletions:0}]'; check "merge: auto-merge does not lift a protected path" not_merged
R_LABELS=S,auto-merge,needs-human mcase mb6 mon;    check "merge: auto-merge does not lift needs-human" not_merged
R_LABELS=S,auto-merge R_AGE=5 mcase mb7 mon;        check "merge: auto-merge does not lift the wait period" not_merged
R_LABELS=S,auto-merge mcase mb8 mon '.[0].statusCheckRollup[0].conclusion = "FAILURE"'; check "merge: auto-merge does not lift a failed check" not_merged

# the head commit
# a commit after the checked one stops it
mk_merge mh1; echo more > "$SEED/more.txt"; git -C "$SEED" add -A; git -C "$SEED" commit -qm more; git -C "$SEED" push -q origin dev/acm-5-x
NEWHEAD=$(git -C "$SEED" rev-parse HEAD); CHECKED=$HEAD_SHA
HEAD_SHA=$CHECKED R_SHA=$CHECKED PR_HEAD=$NEWHEAD mk_ready; : > "$EVENTS"; agate mh1 mon
check "merge: a head with a commit after the checked one alone stops it" not_merged; check "merge: ... and says why" mwhy "has changes after the checked commit"
# the branch is behind main
mk_merge mh2
git -C "$SEED" checkout -q main; echo m2 > "$SEED/m2.txt"; git -C "$SEED" add -A; git -C "$SEED" commit -qm "main moves"; git -C "$SEED" push -q origin main
mk_ready; : > "$EVENTS"; agate mh2 mon
check "merge: a branch that lacks the latest default branch alone stops it" not_merged; check "merge: ... and says why" mwhy "does not contain the latest main"
# a conflict-free merge of main after the checked commit is fine
mk_merge mh3; CHECKED=$HEAD_SHA
git -C "$SEED" checkout -q main; echo m3 > "$SEED/m3.txt"; git -C "$SEED" add -A; git -C "$SEED" commit -qm "main moves"; git -C "$SEED" push -q origin main
git -C "$SEED" checkout -q dev/acm-5-x; git -C "$SEED" merge -q --no-edit main 2>/dev/null; git -C "$SEED" push -q origin dev/acm-5-x
NEWHEAD=$(git -C "$SEED" rev-parse HEAD); HEAD_SHA=$CHECKED R_SHA=$CHECKED PR_HEAD=$NEWHEAD mk_ready; : > "$EVENTS"; agate mh3 mon
check "merge: a head that only merges main on top of the checked commit is merged (pinned to that head)" mutated "gh pr merge 5 --squash --match-head-commit $NEWHEAD"
# a "merge of main" with extra changes in it is not fine
mk_merge mh4; CHECKED=$HEAD_SHA
git -C "$SEED" checkout -q main; echo m4 > "$SEED/m4.txt"; git -C "$SEED" add -A; git -C "$SEED" commit -qm "main moves"; git -C "$SEED" push -q origin main
git -C "$SEED" checkout -q dev/acm-5-x; git -C "$SEED" merge -q --no-commit --no-ff main 2>/dev/null; echo sneaky > "$SEED/sneaky.txt"; git -C "$SEED" add -A; git -C "$SEED" commit -qm "merge main"
git -C "$SEED" push -q origin dev/acm-5-x
NEWHEAD=$(git -C "$SEED" rev-parse HEAD); HEAD_SHA=$CHECKED R_SHA=$CHECKED PR_HEAD=$NEWHEAD mk_ready; : > "$EVENTS"; agate mh4 mon
check "merge: a merge of main that carries other changes alone stops it" not_merged; check "merge: ... and says why" mwhy "has conflicts or changes of its own"
# the head moves between the check and the merge: GitHub refuses, the issue stays in Ready, one comment
mk_merge mh5; mk_ready; : > "$EVENTS"; FAKE_GH_MERGE_FAIL=1 agate mh5 mon; FAKE_GH_MERGE_FAIL=1 agate mh5 mon
check "merge: a head change during the merge fails safely (the merge was pinned to the checked head)" mutated "gh pr merge 5 --squash --match-head-commit $HEAD_SHA"
check "merge: ... the issue is not moved" bash -c "! grep -q 'mutation:update' '$EVENTS'"
check "merge: ... a comment gives the reason" mutated 'mutation:comment.*Not merged automatically.*Head branch was modified'
check "merge: ... and the same head is not tried again" bash -c "[ \$(grep -c 'gh pr merge' '$EVENTS') = 1 ]"
check "merge: ... no notification of a merge" bash -c "! grep -q 'notify .*merged automatically' '$EVENTS'"
# one merge per tick
mk_merge m2prs; mk_ready
jq '.data.issues.nodes += [(.data.issues.nodes[0] | .id = "u-r6" | .identifier = "ACM-6" | .branchName = "dev/acm-6-x")]' "$TMP/autoready.json" > "$TMP/autoready2.json" && mv "$TMP/autoready2.json" "$TMP/autoready.json"
: > "$EVENTS"; agate m2prs mon
check "merge: at most one pull request per tick" bash -c "[ \$(grep -c 'gh pr merge' '$EVENTS') = 1 ]"
# an upkeep run holds the lock
stuck_lock mup sleep new 5; printf '{"id":"x","kind":"upkeep","issues":[]}\n' > "$TMP/mup/state/watcher.lock/meta"
SKIP_SETUP=1 mk_merge mup; mk_ready; : > "$EVENTS"; agate mup mon
check "merge: an active upkeep run alone stops it" not_merged; check "merge: ... and says why" mwhy "upkeep run is active"
reap "$STUCK_PID"
# dry run
mcase mdry mon . --dry-run > "$TMP/mdry.out"
check "merge: dry run merges nothing and changes nothing" bash -c "! grep -q 'gh pr merge' '$EVENTS' && ! grep -q '^mutation' '$EVENTS'"
check "merge: dry run says what it would merge" grep -q "ACM-5: would merge #5" "$TMP/mdry.out"
mcase mdry2 mon '.[0].isDraft = true' --dry-run > "$TMP/mdry2.out"
check "merge: dry run says what stops a pull request" grep -q "ACM-5: not merged: #5: the pull request is a draft" "$TMP/mdry2.out"
# the board shows the reason
mcase mbd mon '.[0].isDraft = true'
check "merge: the reason for a Ready issue is kept for the board" bash -c "jq -e '.[\"ACM-5\"] | test(\"draft\")' '$TMP/mbd/state/auto-merge-reasons.json' >/dev/null"
mcase mbd2 mon
check "merge: a merged issue has no reason on the board" bash -c "jq -e 'has(\"ACM-5\") | not' '$TMP/mbd2/state/auto-merge-reasons.json' >/dev/null"
# the same reason is logged once
mcase monce mon '.[0].isDraft = true'; agate monce mon
check "merge: a reason is logged once until it changes" bash -c "[ \$(grep -c 'ACM-5: not merged' '$TMP/monce/logs/gate.log') = 1 ]"

finish_tests
