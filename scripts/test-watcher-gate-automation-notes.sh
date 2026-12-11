#!/bin/bash
# Watcher gate automation, second part: merge cases where the files a pull request changes alone stop the merge, and the
# notes on the issue and the board (why a step was not taken). Each safety condition has a case where it alone stops the step.
# Part of the watcher gate tests (lib-watcher-gate-test.sh has the shared setup); runs on its own.
#
#   scripts/test-watcher-gate-automation-notes.sh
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
# ---------------- merge: skipped tests ----------------
# skipcase <name> <config name> <path> <content>: branch with one more commit that writes <content> to <path>
skipcase() {
  mk_merge "$1"
  mkdir -p "$SEED/$(dirname "$3")"; printf '%s\n' "$4" > "$SEED/$3"
  git -C "$SEED" add -A; git -C "$SEED" commit -qm "add $3"; git -C "$SEED" push -q origin dev/acm-5-x
  HEAD_SHA=$(git -C "$SEED" rev-parse HEAD)
  mk_ready; : > "$EVENTS"; agate "$1" "$2"
}
mwhyf() { grep -qF "ACM-5: not merged: #5: $1" "$GATE_LOG"; }
cfg msk "automation:" "  merge: {enabled: true, skip_patterns: ['FIXME_skip\\b', '^\\s*it\\.later\\(']}"
sk=0
while IFS='|' read -r pat path line; do
  sk=$((sk + 1))
  skipcase "sk$sk" mon "$path" "$line"
  check "skip: a built-in pattern ($pat) in a test file stops it" not_merged
  check "skip: ... and the reason names the file and the pattern ($pat)" mwhyf "it adds a line with the skip pattern $pat in $path"
done <<'LIST'
.skip(|web/app.test.js|describe.skip("x", () => {})
.only(|web/app.spec.ts|it.only("x", () => {})
.todo(|tests/a.js|test.todo("x")
xit(|tests/b.js|xit("x", () => {})
xdescribe(|tests/c.js|xdescribe("x", () => {})
xtest(|tests/d.js|xtest("x", () => {})
@unittest.skip|tests/test_a.py|@unittest.skip("no")
skipTest(|tests/test_b.py|    self.skipTest("no")
pytest.skip(|tests/test_c.py|    pytest.skip("no")
pytest.mark.skip|tests/test_d.py|@pytest.mark.skip(reason="x")
pytest.mark.xfail|tests/test_e.py|@pytest.mark.xfail
t.Skip|pkg/a_test.go|	t.Skip("no")
#[ignore|src/tests/a.rs|#[ignore]
@Disabled|src/test/java/A.java|@Disabled("no")
@Ignore|src/test/kotlin/A.kt|@Ignore
LIST
R_LABELS=S,auto-merge mk_merge sklab
mkdir -p "$SEED/web"; echo 'it.only("x", () => {})' > "$SEED/web/app.test.js"; git -C "$SEED" add -A; git -C "$SEED" commit -qm t; git -C "$SEED" push -q origin dev/acm-5-x
HEAD_SHA=$(git -C "$SEED" rev-parse HEAD); R_LABELS=S,auto-merge mk_ready; : > "$EVENTS"; agate sklab mon
check "skip: the auto-merge label does not lift it" not_merged
# not stopped
skipcase sko mon "src/app.js" 'describe.skip("x", () => {})'
check "skip: a matching line outside test files does not stop it" merged
skipcase skx mon "tests/a.js" 'exit(1); // not a skip'
check "skip: exit( is not xit(" merged
# removing a skip: main has the skip, the branch removes it
mk_merge skrm
git -C "$SEED" checkout -q main; mkdir -p "$SEED/tests"; echo 'it.skip("x")' > "$SEED/tests/r.test.js"; git -C "$SEED" add -A; git -C "$SEED" commit -qm "main has a skip"; git -C "$SEED" push -q origin main
git -C "$SEED" checkout -q dev/acm-5-x; git -C "$SEED" merge -q --no-edit main 2>/dev/null
echo 'it("x")' > "$SEED/tests/r.test.js"; git -C "$SEED" add -A; git -C "$SEED" commit -qm "unskip"; git -C "$SEED" push -q origin dev/acm-5-x
HEAD_SHA=$(git -C "$SEED" rev-parse HEAD); mk_ready; : > "$EVENTS"; agate skrm mon
check "skip: removing a skip does not stop it" merged
# a pattern from the config
skipcase skc1 msk "tests/a.js" '// FIXME_skip this'
check "skip: a configured pattern stops it" not_merged; check "skip: ... and the reason names it and the file" mwhyf 'it adds a line with the skip pattern FIXME_skip\b in tests/a.js'
skipcase skc2 msk "tests/a.js" '  it.later("x")'
check "skip: an anchored configured pattern stops it" not_merged
skipcase skc3 msk "tests/a.js" 'it("fine")'
check "skip: a configured pattern leaves other lines alone" merged
skipcase skc4 msk "src/a.js" '// FIXME_skip this'
check "skip: a configured pattern is checked in test files only" merged
# an invalid value or regular expression is a config error and the condition is not turned off
cfg mbadre "automation:" "  merge: {enabled: true, skip_patterns: ['(unclosed']}"
skipcase skb1 mbadre "tests/a.js" 'it.skip("x")'
check "skip: an invalid regular expression is reported" grep -q 'config: automation.merge.skip_patterns: not a valid extended regular expression: (unclosed' "$TMP/skb1/logs/gate.log"
check "skip: ... and nothing merges" not_merged
cfg mbadty "automation:" "  merge: {enabled: true, skip_patterns: 'x'}"
skipcase skb2 mbadty "tests/a.js" 'it.skip("x")'
check "skip: a skip_patterns value that is not a list is reported" grep -q 'config: automation.merge.skip_patterns' "$TMP/skb2/logs/gate.log"
check "skip: ... and nothing merges" not_merged
cfg mbadem "automation:" "  merge: {enabled: true, skip_patterns: ['']}"
skipcase skb3 mbadem "tests/a.js" 'it("x")'
check "skip: an empty pattern is reported" grep -q 'config: automation.merge.skip_patterns: a pattern must not be empty' "$TMP/skb3/logs/gate.log"
# a diff that cannot be read stops it
mkdir -p "$TMP/gitshim"; REAL_GIT=$(command -v git)
printf '#!/bin/bash\nfor a in "$@"; do [ "$a" = diff ] && [ -n "${FAKE_GIT_DIFF_FAIL:-}" ] && exit 128; done\nexec %s "$@"\n' "$REAL_GIT" > "$TMP/gitshim/git"; chmod +x "$TMP/gitshim/git"
mk_merge skd; mk_ready; : > "$EVENTS"; PATH="$TMP/gitshim:$PATH" FAKE_GIT_DIFF_FAIL=1 agate skd mon
check "skip: a diff that cannot be read stops it" not_merged; check "skip: ... and says why" mwhy "could not read the diff"
# dry run
skipcase skdry mon "web/app.test.js" 'it.only("x")'
agate skdry mon --dry-run > "$TMP/skdry.out"
check "skip: dry run shows the reason" grep -qF "ACM-5: not merged: #5: it adds a line with the skip pattern .only( in web/app.test.js" "$TMP/skdry.out"
check "skip: the reason is kept for the board" bash -c "jq -e '.[\"ACM-5\"] | test(\"skip pattern\")' '$TMP/skdry/state/auto-merge-reasons.json' >/dev/null"

# ---------------- notes on the issue and the board: why a step was not taken ----------------
epoch_clock() { date -u -r "$1" '+%Y-%m-%d %H:%M UTC' 2>/dev/null || date -u -d "@$1" '+%Y-%m-%d %H:%M UTC'; }
gate_note() { # gate_note <id> <label> <reason> <age in min>: a comment object, as the gate writes it
  jq -nc --arg id "$1" --arg b "🤖 **$2 automatically:** $3" --arg t "$(iso_ago "$4")" '{id:$id, body:$b, createdAt:$t, updatedAt:$t}'
}
edited() { mutated "mutation:edit.*$1"; }
commented() { mutated "mutation:comment.*$1"; }
no_comment_write() { ! grep -q '^mutation:\(comment\|edit\)' "$EVENTS"; }
no_new_comment() { ! grep -q '^mutation:comment' "$EVENTS"; }

# pickup: a reason gets one comment, with the time the quiet period ends
rm -f "$TMP/autoready.json"   # no Ready issue from the merge tests
SPEC_AGE=5 pcase pn1 on
QEND=$(epoch_clock $((NOW_E - 5 * 60 + 30 * 60)))
check "note: a Spec issue left alone gets a gate comment with the reason" commented "Not picked up automatically:\*\* changed recently; the quiet period ends at $QEND"
check "note: the Spec reason is kept for the board" bash -c "jq -e '.[\"ACM-7\"] | test(\"quiet period ends at\")' '$TMP/pn1/state/auto-pickup-reasons.json' >/dev/null"
SPEC_AGE=5 SPEC_COMMENTS="[$(gate_note c-p1 'Not picked up' "changed recently; the quiet period ends at $QEND" 4)]" pcase pn2 on
check "note: an unchanged reason writes nothing while the quiet period counts down" no_comment_write
check "note: ... and the log has one line for it" bash -c "[ \$(grep -c 'ACM-7: not picked up' '$TMP/pn2/logs/gate.log') = 1 ]"
SPEC_AGE=5 SPEC_COMMENTS="[$(gate_note c-p2 'Not picked up' 'it has needs-human' 4)]" pcase pn3 on
check "note: a changed reason edits the existing comment" edited '"c-p2"'
check "note: ... and adds no new comment" no_new_comment
SPEC_LABELS=L SPEC_COMMENTS="[$(gate_note c-p3 'Not picked up' 'size L is not in S, M' 50)]" pcase pn4 on
check "note: a size reason that is already written is left alone" no_comment_write
# the gate's own comment does not restart the quiet period (a 29-minute age needs a fresh clock: the cases above take minutes)
NOW_E=$(date -u +%s)
SPEC_AGE=29 SPEC_COMMENTS="[$(gate_note c-p4 'Not picked up' 'changed recently; the quiet period ends at x' 29)]" pcase pn5 on
check "note: with no recorded change time the comment counts as the last change" not_moved
setup pn6; : > "$EVENTS"; cp "$TMP/no-sweep.json" "$TMP/response.json"
SPEC_AGE=29 SPEC_COMMENTS="[$(gate_note c-p5 'Not picked up' 'changed recently; the quiet period ends at x' 29)]" mk_spec
mkdir -p "$TMP/pn6/state"; echo "ACM-7 $((NOW_E - 35 * 60))" > "$TMP/pn6/state/auto-quiet-base"
agate pn6 on
check "note: an issue is picked up after its quiet period although the gate commented on it" moved
check "note: ... the gate comment becomes the pickup comment" edited 'Picked up automatically'
check "note: ... with no second comment" no_new_comment
setup pn7; : > "$EVENTS"; cp "$TMP/no-sweep.json" "$TMP/response.json"
SPEC_AGE=29 SPEC_COMMENTS="[$(gate_note c-p6 'Not picked up' 'changed recently; the quiet period ends at x' 29)]" mk_spec
mkdir -p "$TMP/pn7/state"; echo "ACM-7 $((NOW_E - 10 * 60))" > "$TMP/pn7/state/auto-quiet-base"
agate pn7 on
check "note: a change before the gate comment still counts for the quiet period" not_moved
SPEC_AGE=3 SPEC_COMMENTS="[$(gate_note c-p7 'Not picked up' 'changed recently; the quiet period ends at x' 20)]" pcase pn8 on
check "note: an edit after the gate comment restarts the quiet period" not_moved
# the daily maximum, failures, switches and dry run
setup pn10; : > "$EVENTS"; cp "$TMP/no-sweep.json" "$TMP/response.json"; SPEC_AGE=5 mk_spec; : > "$EVENTS.failcomment"
agate pn10 on; rm -f "$EVENTS.failcomment"
check "note: a failed comment write is logged" grep -q 'could not write the "Not picked up automatically" comment' "$TMP/pn10/logs/gate.log"
: > "$EVENTS"; agate pn10 on
check "note: ... and tried again on the next tick" commented 'Not picked up automatically'
setup pn11; : > "$EVENTS"; cp "$TMP/no-sweep.json" "$TMP/response.json"; mk_spec; : > "$EVENTS.failcomment"
agate pn11 on; rm -f "$EVENTS.failcomment"
check "note: a failed comment write does not stop a pickup" moved
SPEC_AGE=5 pcase pn12 off
check "note: a switch that is off and no label writes no comment" no_mutation
SPEC_AGE=5 SPEC_LABELS=S,auto-pickup pcase pn13 off
check "note: the auto-pickup label alone turns the note on" commented 'Not picked up automatically'
SPEC_AGE=5 pcase pn14 on --dry-run > /dev/null
check "note: a dry run writes no comment" no_mutation

# merge
DRAFT_WHY="#5: the pull request is a draft"
mcase mn1 mon '.[0].isDraft = true'
check "note: a Ready issue that is not merged gets a gate comment with the reason" commented "Not merged automatically:\*\* $DRAFT_WHY"
R_COMMENTS="[$(gate_note c-m1 'Not merged' "$DRAFT_WHY" 60)]" mcase mn2 mon '.[0].isDraft = true'
check "note: an unchanged merge reason writes nothing (the gate comment is not an owner comment)" no_comment_write
R_COMMENTS="[$(gate_note c-m2 'Not merged' 'a review requests changes' 60)]" mcase mn3 mon '.[0].isDraft = true'
check "note: a changed merge reason edits the existing comment" edited '"c-m2"'
check "note: ... and adds no new comment" no_new_comment
R_AGE=5 mcase mn4 mon
WEND=$(epoch_clock $((NOW_E - 5 * 60 + 30 * 60)))
check "note: the wait period is written with the time it ends" commented "Not merged automatically:\*\* waiting: the wait of 30 min after Ready ends at $WEND"
R_AGE=5 R_COMMENTS="[$(gate_note c-m3 'Not merged' "waiting: the wait of 30 min after Ready ends at $WEND" 4)]" mcase mn5 mon
check "note: ... and is not rewritten while the wait runs" no_comment_write
check "note: ... and is not logged again" bash -c "[ \$(grep -c 'ACM-5: not merged' '$TMP/mn5/logs/gate.log') = 1 ]"
R_COMMENTS="[$(gate_note c-m4 'Not merged' 'the Auto-merge: yes line names no commit' 60)]" mcase mn6 mon
check "note: the gate comment is not taken for the finishing run's Auto-merge record" merged
check "note: ... and becomes the merge comment" edited 'Merged automatically'
check "note: ... with no second comment" no_new_comment
mcase mn7 mon '.[0].isDraft = true' --dry-run > /dev/null
check "note: a dry run writes no merge comment" no_mutation
mcase mn8 moff
check "note: a switch that is off and no label writes no merge comment" no_mutation
R_LABELS=S,auto-merge mcase mn9 moff '.[0].isDraft = true'
check "note: the auto-merge label alone turns the note on" commented 'Not merged automatically'
mk_merge mn10; mk_ready; : > "$EVENTS"; : > "$EVENTS.failcomment"; agate mn10 mon; rm -f "$EVENTS.failcomment"
check "note: a failed comment write does not stop a merge" merged
mk_merge mn11; mk_ready '.[0].isDraft = true'; : > "$EVENTS"; : > "$EVENTS.failcomment"; agate mn11 mon; rm -f "$EVENTS.failcomment"
check "note: a failed merge comment write is logged" grep -q 'could not write the "Not merged automatically" comment' "$TMP/mn11/logs/gate.log"
: > "$EVENTS"; agate mn11 mon
check "note: ... and tried again on the next tick" commented 'Not merged automatically'
# an issue skipped only because the gate merged another pull request in the same tick
mk_merge mn12; mk_ready
jq '.data.issues.nodes += [(.data.issues.nodes[0] | .id = "u-r6" | .identifier = "ACM-6" | .branchName = "dev/acm-6-x")]' "$TMP/autoready.json" > "$TMP/autoready2.json" && mv "$TMP/autoready2.json" "$TMP/autoready.json"
: > "$EVENTS"; agate mn12 mon
check "note: an issue skipped only because another was merged in the tick gets a reason" commented 'Not merged automatically:\*\* the gate merged ACM-5 in this tick'
check "note: ... and the board file has it" bash -c "jq -e '.[\"ACM-6\"] | test(\"merged ACM-5\")' '$TMP/mn12/state/auto-merge-reasons.json' >/dev/null"
# a refusal is written as the reason, once, and stays the reason on later ticks
mk_merge mn13; mk_ready; : > "$EVENTS"; FAKE_GH_MERGE_FAIL=1 agate mn13 mon
check "note: a refused merge is written as the reason" commented 'Not merged automatically:\*\* GitHub refused the merge of #5 at .*Head branch was modified'
REFUSE_BODY=$(grep '^mutation:comment' "$EVENTS" | head -1 | sed 's/^mutation:comment://' | jq -r '.input.body')
R_COMMENTS="[$(jq -nc --arg b "$REFUSE_BODY" --arg t "$(iso_ago 1)" '{id:"c-m5", body:$b, createdAt:$t, updatedAt:$t}')]" mk_ready; : > "$EVENTS"; agate mn13 mon
check "note: ... and the next tick keeps it without writing again" no_comment_write

finish_tests
