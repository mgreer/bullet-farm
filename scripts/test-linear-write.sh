#!/bin/bash
# Tests for linear-write.sh. Stub `curl` and `security`; no network or Keychain.
#
#   scripts/test-linear-write.sh
set -uo pipefail
export FACTORY_CONFIG="$(cd "$(dirname "$0")" && pwd)/fixtures/acme.factory.yaml"

W="$(cd "$(dirname "$0")" && pwd)/linear-write.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/linear-write-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
FAILS=0
check() { if [ "$2" -eq 0 ]; then echo "ok   $1"; else echo "FAIL $1"; FAILS=$((FAILS+1)); fi; }

mkdir "$TMP/bin"
# curl stub: logs args (the request bodies) and stdin (the auth config); answers by query kind.
cat > "$TMP/bin/curl" <<'EOF2'
#!/bin/bash
cat >> "$STUB_DIR/curl-stdin"
printf '%s\n' "$*" >> "$STUB_DIR/curl-args"
[ -f "$STUB_DIR/curl-fail" ] && { echo "curl: (6) Could not resolve host" >&2; exit 6; }
ARGS="$*"
if [ -f "$STUB_DIR/gql-error" ]; then echo '{"errors":[{"message":"Forbidden"}],"data":null}'; exit 0; fi
HIT='{"id":"uuid-x"}'; [ -f "$STUB_DIR/no-match" ] && HIT=''
[ -f "$STUB_DIR/multi-match" ] && HIT='{"id":"uuid-x"},{"id":"uuid-y"}'
case "$ARGS" in
  *"issue(id:"*) echo '{"data":{"issue":{"id":"uuid-issue","team":{"id":"uuid-team"}}}}' ;;
  *workflowStates*) echo "{\"data\":{\"workflowStates\":{\"nodes\":[${HIT//uuid-x/uuid-state}]}}}" ;;
  *issueLabels*) echo "{\"data\":{\"issueLabels\":{\"nodes\":[${HIT//uuid-x/uuid-label}]}}}" ;;
  *"users(filter"*) echo "{\"data\":{\"users\":{\"nodes\":[${HIT//uuid-x/uuid-user}]}}}" ;;
  *commentCreate*) echo '{"data":{"commentCreate":{"success":true}}}' ;;
  *issueAddLabel*) echo '{"data":{"issueAddLabel":{"success":true}}}' ;;
  *issueRemoveLabel*) echo '{"data":{"issueRemoveLabel":{"success":true}}}' ;;
  *issueUpdate*) echo '{"data":{"issueUpdate":{"success":true}}}' ;;
  *) echo '{"data":null}' ;;
esac
EOF2
cat > "$TMP/bin/security" <<'EOF2'
#!/bin/bash
[ -f "$STUB_DIR/no-key" ] && exit 44
echo SECRETTOKEN123
EOF2
chmod +x "$TMP/bin/curl" "$TMP/bin/security"
export STUB_DIR="$TMP" PATH="$TMP/bin:$PATH"

reset() { rm -f "$TMP"/curl-stdin "$TMP"/curl-args "$TMP"/curl-fail "$TMP"/gql-error "$TMP"/no-key "$TMP"/no-match "$TMP"/multi-match; }
run() { OUT=$("$W" "$@" 2>"$TMP/err" </dev/null); RC=$?; ERR=$(cat "$TMP/err"); }

reset; run comment ACM-9 "🤖 hello \"quoted\""
[ $RC -eq 0 ]; check "comment exits 0" $?
grep -q 'commentCreate' "$TMP/curl-args" && grep -q 'uuid-issue' "$TMP/curl-args" && grep -q 'hello' "$TMP/curl-args"; check "comment sends commentCreate with body and issue id" $?
grep -q 'Bearer SECRETTOKEN123' "$TMP/curl-stdin"; check "token sent as Bearer on stdin" $?
! grep -q SECRETTOKEN123 "$TMP/curl-args"; check "token not on curl command line" $?
! printf '%s%s' "$OUT" "$ERR" | grep -q SECRETTOKEN123; check "token not printed" $?

reset; echo "from stdin" | "$W" comment ACM-9 - >/dev/null 2>&1
grep -q 'from stdin' "$TMP/curl-args"; check "comment body '-' reads stdin" $?

reset; run set-state ACM-9 "In Review"
[ $RC -eq 0 ] && grep -q 'stateId' "$TMP/curl-args" && grep -q 'uuid-state' "$TMP/curl-args"; check "set-state resolves state and updates issue" $?

reset; run add-label ACM-9 watcher
[ $RC -eq 0 ] && grep -q 'issueAddLabel' "$TMP/curl-args" && grep -q 'uuid-label' "$TMP/curl-args"; check "add-label" $?

reset; run remove-label ACM-9 watcher
[ $RC -eq 0 ] && grep -q 'issueRemoveLabel' "$TMP/curl-args"; check "remove-label" $?

reset; run assign ACM-9 "Alex Example"
[ $RC -eq 0 ] && grep -q 'assigneeId' "$TMP/curl-args" && grep -q 'uuid-user' "$TMP/curl-args"; check "assign" $?

reset; touch "$TMP/no-key"; run comment ACM-9 hi
[ $RC -eq 3 ] && echo "$ERR" | grep -q 'no token'; check "missing token: exit 3 with clear message" $?
[ ! -f "$TMP/curl-args" ]; check "missing token: no request made" $?

reset; touch "$TMP/no-match"; run set-state ACM-9 Nope
[ $RC -eq 1 ] && echo "$ERR" | grep -q 'not found'; check "unknown status fails" $?
reset; touch "$TMP/no-match"; run add-label ACM-9 nope
[ $RC -eq 1 ]; check "unknown label fails" $?
reset; touch "$TMP/multi-match"; run add-label ACM-9 watcher
[ $RC -eq 1 ] && echo "$ERR" | grep -q 'need exactly 1' && ! grep -q issueAddLabel "$TMP/curl-args"; check "ambiguous label fails, no mutation" $?
reset; run set-state ACM-9 "Ready to Implement"
[ $RC -eq 2 ] && echo "$ERR" | grep -q 'refusing' && ! grep -q stateId "$TMP/curl-args"; check "set-state refuses Ready to implement (case-insensitive)" $?
for L in auto-pickup no-auto-pickup auto-merge no-auto-merge; do
  for C in add-label remove-label; do
    reset; run "$C" ACM-9 "$L"
    [ $RC -eq 2 ] && echo "$ERR" | grep -q 'refusing' && [ ! -f "$TMP/curl-args" ]; check "$C refuses $L, no request made" $?
  done
done
reset; run add-label ACM-9 AUTO-MERGE
[ $RC -eq 2 ]; check "the automation labels are refused whatever the case" $?
reset; touch "$TMP/no-match"; run assign ACM-9 nobody
[ $RC -eq 1 ]; check "unknown user fails" $?

reset; touch "$TMP/gql-error"; run comment ACM-9 hi
[ $RC -eq 1 ] && echo "$ERR" | grep -q 'Forbidden'; check "GraphQL error: exit 1 with message" $?
reset; touch "$TMP/curl-fail"; run comment ACM-9 hi
[ $RC -eq 1 ] && echo "$ERR" | grep -q 'request failed'; check "transport failure: exit 1" $?

reset; run bogus ACM-9 x; [ $RC -eq 2 ]; check "unknown subcommand: exit 2" $?
reset; run comment 9 x; [ $RC -eq 2 ]; check "bad issue id: exit 2" $?
reset; run comment ACM-9; [ $RC -eq 2 ]; check "missing value: exit 2" $?

[ $FAILS -eq 0 ] && echo "all passed" || { echo "$FAILS failed"; exit 1; }
