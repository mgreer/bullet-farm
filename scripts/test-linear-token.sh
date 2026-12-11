#!/bin/bash
# Tests for lib-linear-token.sh through linear-write.sh and fc_gql (BUL-78). Stub `curl` and `security`; no network or Keychain.
#
#   scripts/test-linear-token.sh
set -uo pipefail
unset FACTORY_STATE_DIR FACTORY_REPO LINEAR_APP_KEYCHAIN_SERVICE LINEAR_API_URL LINEAR_TOKEN_URL
HERE="$(cd "$(dirname "$0")" && pwd)"
export FACTORY_CONFIG="$HERE/fixtures/acme.factory.yaml"
W="$HERE/linear-write.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/linear-token-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
FAILS=0
check() { if [ "$2" -eq 0 ]; then echo "ok   $1"; else echo "FAIL $1"; FAILS=$((FAILS+1)); fi; }

mkdir "$TMP/bin"
# security: items are files in $STUB_DIR/kc. `security -i` reads "add-generic-password -U -s "<svc>" ... -w "<value>"" on stdin.
cat > "$TMP/bin/security" <<'EOF2'
#!/bin/bash
printf '%s\n' "$*" >> "$STUB_DIR/security-args"
kc="$STUB_DIR/kc"
if [ "$1" = -i ]; then
  line=$(cat)
  svc=$(printf '%s' "$line" | sed -n 's/.* -s "\([^"]*\)".*/\1/p'); val=$(printf '%s' "$line" | sed -n 's/.* -w "\([^"]*\)".*/\1/p')
  [ -f "$STUB_DIR/store-fail" ] && exit 1
  printf '%s' "$val" > "$kc/$svc"; exit 0
fi
svc=""; while [ $# -gt 0 ]; do [ "$1" = -s ] && svc=$2; shift; done
[ -f "$kc/$svc" ] || exit 44
cat "$kc/$svc"; echo
EOF2
# curl: the token endpoint hands out NEWTOKEN456 (slowly, so two callers overlap); the API accepts only that token.
cat > "$TMP/bin/curl" <<'EOF2'
#!/bin/bash
in=$(cat)
printf '%s\n' "$*" >> "$STUB_DIR/curl-args"
printf '%s\n' "$in" >> "$STUB_DIR/curl-stdin"
case "$*" in
  *oauth/token*)
    echo x >> "$STUB_DIR/token-requests"; sleep 1
    [ -f "$STUB_DIR/token-deny" ] && { echo '{"error":"invalid_client"}'; exit 0; }
    echo '{"access_token":"NEWTOKEN456","token_type":"Bearer"}'; exit 0 ;;
esac
if printf '%s' "$in" | grep -q 'Bearer NEWTOKEN456'; then
  case "$*" in
    *"issue(id:"*) echo '{"data":{"issue":{"id":"uuid-issue","team":{"id":"uuid-team"}}}}' ;;
    *commentCreate*) echo '{"data":{"commentCreate":{"success":true}}}' ;;
    *) echo '{"data":{"viewer":{"id":"u"}}}' ;;
  esac
else
  echo '{"errors":[{"message":"Authentication required, not authenticated","extensions":{"type":"authentication error"}}],"data":null}'
fi
EOF2
chmod +x "$TMP/bin/curl" "$TMP/bin/security"
export STUB_DIR="$TMP" PATH="$TMP/bin:$PATH" LINEAR_APP_KEYCHAIN_SERVICE=acme-app LINEAR_TOKEN_LOCK_DIR="$TMP/locks"
mkdir -p "$TMP/locks"

reset() {
  rm -rf "$TMP/kc" "$TMP"/curl-args "$TMP"/curl-stdin "$TMP"/security-args "$TMP"/token-requests "$TMP"/token-deny "$TMP"/store-fail "$TMP"/locks/*
  mkdir "$TMP/kc"; printf 'OLDTOKEN123' > "$TMP/kc/acme-app"
}
with_client() { printf 'client-id-1:SECRETVALUE789' > "$TMP/kc/acme-app-client"; }
run() { OUT=$("$W" "$@" 2>"$TMP/err" </dev/null); RC=$?; ERR=$(cat "$TMP/err"); }
tokens() { [ -f "$TMP/token-requests" ] && wc -l < "$TMP/token-requests" | tr -d ' ' || echo 0; }
leaks() { cat "$TMP/curl-args" "$TMP/security-args" "$TMP/err" 2>/dev/null; echo "$OUT"; }

reset; with_client; run comment ACM-9 "🤖 hi"
[ $RC -eq 0 ]; check "rejected token is renewed and the write succeeds" $?
[ "$(cat "$TMP/kc/acme-app")" = NEWTOKEN456 ]; check "the token item is replaced" $?
[ "$(tokens)" = 1 ]; check "one token request" $?
grep -q 'scope=read%2Cwrite%2Ccomments%3Acreate' "$TMP/curl-stdin" && grep -q 'client_id=client-id-1' "$TMP/curl-stdin"; check "client credentials and scopes sent on stdin" $?
! leaks | grep -q 'SECRETVALUE789\|NEWTOKEN456\|OLDTOKEN123'; check "no secret or token in process arguments, output or logs" $?

reset; with_client
( "$W" comment ACM-9 "🤖 one" >/dev/null 2>&1 ) & ( "$W" comment ACM-9 "🤖 two" >/dev/null 2>&1 ) & wait
[ "$(tokens)" = 1 ]; check "two rejected processes make one token request" $?
[ "$(cat "$TMP/kc/acme-app")" = NEWTOKEN456 ]; check "both finished with the new token" $?
ls "$TMP"/locks | grep -q lock; [ $? -ne 0 ]; check "the lock is released" $?

reset; run comment ACM-9 "🤖 hi"
[ $RC -eq 1 ] && echo "$ERR" | grep -q 'Authentication required' && echo "$ERR" | grep -q 'renew it by hand' && [ "$(tokens)" = 0 ]; check "no stored client item: exit 1 as before, hint to renew by hand" $?

reset; with_client; touch "$TMP/token-deny"; run comment ACM-9 "🤖 hi"
[ $RC -eq 1 ] && echo "$ERR" | grep -q 'could not be renewed' && echo "$ERR" | grep -q 'renew it by hand' && [ "$(cat "$TMP/kc/acme-app")" = OLDTOKEN123 ]; check "failed renewal: exit 1, token kept, hint" $?
! leaks | grep -q 'SECRETVALUE789'; check "failed renewal prints no secret" $?

reset; with_client; touch "$TMP/store-fail"; run comment ACM-9 "🤖 hi"
[ $RC -eq 1 ] && echo "$ERR" | grep -q 'could not store'; check "Keychain write failure: exit 1 with reason" $?

reset; rm "$TMP/kc/acme-app"; with_client; run comment ACM-9 "🤖 hi"
[ $RC -eq 3 ]; check "no token item: exit 3 as before" $?

# fc_gql (factory doctor, check 5) uses the same helper
reset; with_client
OUT=$(bash -c '. "$1/lib-factory-cli.sh"; FC_JSON='"'"'{"tracker":{"api_url":"https://example.test/graphql"},"limits":{"tracker_read_timeout_seconds":5}}'"'"'; fc_gql acme-app bearer "query { viewer { id } }" "{}"' _ "$HERE" 2>"$TMP/err"); RC=$?
[ $RC -eq 0 ] && [ "$OUT" = '{"viewer":{"id":"u"}}' ] && [ "$(cat "$TMP/kc/acme-app")" = NEWTOKEN456 ]; check "fc_gql renews a rejected app token" $?
reset; with_client
OUT=$(bash -c '. "$1/lib-factory-cli.sh"; FC_JSON='"'"'{"tracker":{"api_url":"https://example.test/graphql"},"limits":{"tracker_read_timeout_seconds":5}}'"'"'; fc_gql acme-app raw "query { viewer { id } }" "{}"' _ "$HERE" 2>"$TMP/err"); RC=$?
[ $RC -eq 1 ] && [ "$(tokens)" = 0 ]; check "fc_gql with the read key (raw) never renews" $?

# ---- BUL-74: one credential. The client credentials alone give a first token; reads use the app token. ----
CFGJ='{"tracker":{"api_url":"https://example.test/graphql","key_keychain_service":"acme-key","app_keychain_service":"acme-app"},"limits":{"tracker_read_timeout_seconds":5}}'
fc() { bash -c '. "$1/lib-factory-cli.sh"; FC_JSON=$2; fc_gql "$3" "$4" "query { viewer { id } }" "{}"' _ "$HERE" "$CFGJ" "$1" "$2" 2>"$TMP/err"; }
reset; rm "$TMP/kc/acme-app"; with_client
OUT=$(fc acme-app bearer); RC=$?
[ $RC -eq 0 ] && [ "$OUT" = '{"viewer":{"id":"u"}}' ] && [ "$(cat "$TMP/kc/acme-app")" = NEWTOKEN456 ] && [ "$(tokens)" = 1 ]; check "first fetch: no token item, client credentials stored: the token is fetched, stored and used" $?
! leaks | grep -q 'SECRETVALUE789\|NEWTOKEN456'; check "first fetch: no secret or token in process arguments" $?
OUT=$(fc acme-app bearer); [ "$(tokens)" = 1 ]; check "use: the stored token is used without another token request" $?
reset; rm "$TMP/kc/acme-app"; with_client; touch "$TMP/token-deny"
OUT=$(fc acme-app bearer); RC=$?
[ $RC -eq 1 ] && grep -q 'could not fetch the app token' "$TMP/err" && grep -q "acme-app-client" "$TMP/err" && [ ! -f "$TMP/kc/acme-app" ]; check "failed first fetch: exit 1, says how to fix it" $?
reset; rm "$TMP/kc/acme-app"
OUT=$(fc acme-app bearer); RC=$?
[ $RC -eq 1 ]; check "no token and no client item: fails as before" $?
# read mode: the app when its client credentials are stored, else the personal key, else a hand-fetched app token
rd() { bash -c '. "$1/lib-linear-token.sh"; lt_read_mode acme-key acme-app' _ "$HERE" 2>/dev/null; }
reset; printf 'k' > "$TMP/kc/acme-key"; with_client
[ "$(rd)" = app ]; check "read mode: client credentials beat a personal key" $?
reset; printf 'k' > "$TMP/kc/acme-key"
[ "$(rd)" = key ]; check "read mode: a personal key with a hand-fetched app token (no client item) reads with the key as before" $?
reset
[ "$(rd)" = app ]; check "read mode: a hand-fetched app token alone reads with it" $?
reset; rm "$TMP/kc/acme-app"
rd >/dev/null; [ $? -ne 0 ]; check "read mode: nothing stored" $?
reset; printf 'k' > "$TMP/kc/acme-key"; with_client; rm "$TMP/kc/acme-app"
OUT=$(fc - read); RC=$?
[ $RC -eq 0 ] && [ "$(cat "$TMP/kc/acme-app")" = NEWTOKEN456 ] && grep -q 'Bearer NEWTOKEN456' "$TMP/curl-stdin"; check "fc_gql read: the app credentials read, with a first fetch" $?
reset; printf 'KEY999' > "$TMP/kc/acme-key"
OUT=$(fc - read); RC=$?
grep -q 'Authorization: KEY999' "$TMP/curl-stdin" && ! grep -q 'Bearer' "$TMP/curl-stdin"; check "fc_gql read: the personal key alone is sent as before" $?

[ $FAILS -eq 0 ] && echo "all passed" || { echo "$FAILS failed"; exit 1; }
