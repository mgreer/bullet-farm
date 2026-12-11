#!/bin/bash
# Watcher gate (BUL-74): the gate reads Linear with the app token (fetched from the stored client credentials on first
# use, renewed when rejected), or with the personal key as before; when the token cannot be renewed it starts no runs,
# notifies once and says how to fix it. Stub `security` and `curl`; no real Keychain or Linear.
# Part of the watcher gate tests (lib-watcher-gate-test.sh has the shared setup); runs on its own.
#
#   scripts/test-watcher-gate-credentials.sh
. "$(dirname "$0")/lib-watcher-gate-test.sh"

KC="$TMP/kc"; mkdir -p "$KC" "$TMP/stubs"
# security: items are files in $KC; `security -i` reads "add-generic-password -U -s "<svc>" ... -w "<value>"" on stdin
cat > "$TMP/stubs/security" <<'EOF2'
#!/bin/bash
printf '%s\n' "$*" >> "$KC/../security-args"
if [ "$1" = -i ]; then
  line=$(cat)
  svc=$(printf '%s' "$line" | sed -n 's/.* -s "\([^"]*\)".*/\1/p'); val=$(printf '%s' "$line" | sed -n 's/.* -w "\([^"]*\)".*/\1/p')
  printf '%s' "$val" > "$KC/$svc"; exit 0
fi
svc=""; while [ $# -gt 0 ]; do [ "$1" = -s ] && svc=$2; shift; done
[ -f "$KC/$svc" ] || exit 44
cat "$KC/$svc"; echo
EOF2
# curl: the token endpoint hands out NEWTOKEN456 (or refuses); an app token other than that one is rejected; the rest
# goes to the real curl and so to the fake API. The stdin config (the Authorization header) is recorded.
cat > "$TMP/stubs/curl" <<'EOF2'
#!/bin/bash
in=$(cat)
printf '%s\n' "$*" >> "$KC/../curl-args"
printf '%s\n' "$in" >> "$KC/../curl-stdin"
case "$*" in
  *oauth/token*)
    echo x >> "$KC/../token-requests"
    [ -f "$KC/../token-deny" ] && { echo '{"error":"invalid_client"}'; exit 0; }
    echo '{"access_token":"NEWTOKEN456","token_type":"Bearer"}'; exit 0 ;;
esac
if printf '%s' "$in" | grep -q 'Bearer ' && ! printf '%s' "$in" | grep -q 'Bearer NEWTOKEN456'; then
  echo '{"errors":[{"message":"Authentication required, not authenticated","extensions":{"type":"authentication error"}}],"data":null}'; exit 0
fi
printf '%s\n' "$in" | /usr/bin/curl "$@" --config -
EOF2
chmod +x "$TMP/stubs/security" "$TMP/stubs/curl"
export KC

reset() { rm -f "$KC"/* "$TMP/security-args" "$TMP/curl-args" "$TMP/curl-stdin" "$TMP/token-requests" "$TMP/token-deny"; : > "$EVENTS"; }
tokens() { [ -f "$TMP/token-requests" ] && wc -l < "$TMP/token-requests" | tr -d " " || echo 0; }
nnotify() { grep -c '^notify' "$EVENTS"; }
# the gate against the fake API (the main query goes out for real: no ACME_FAKE_RESPONSE)
cp "$TMP/no-sweep.json" "$TMP/reread.json"
run_live() {
  local d="$TMP/$1"
  env -u ACME_FAKE_RESPONSE -u ACME_LINEAR_KEY PATH="$TMP/stubs:$PATH" FAKE_CLAUDE_HEAD_FILE="$d/claude-head" ACME_REPO="$CHECKOUT" \
    CLAUDE_BIN="$TMP/fake-claude" ACME_STATE_DIR="$d/state" ACME_LOG_DIR="$d/logs" ACME_FAKE_PRS="$TMP/prs-none.json" \
    "$GATE" "${@:2}"
  GATE_LOG="$d/logs/gate.log"
}

# ---- new install: the client credentials alone ----
setup c1; reset
printf '%s' 'cid123:csecret456' > "$KC/acme-linear-app-client"
run_live c1
check "app credentials only: one token request" [ "$(tokens)" = 1 ]
check "app credentials only: the token is stored" [ "$(cat "$KC/acme-linear-app")" = NEWTOKEN456 ]
check "app credentials only: the read is sent as a bearer token" grep -q 'Authorization: Bearer NEWTOKEN456' "$TMP/curl-stdin"
check "app credentials only: no credentials error" bash -c "! grep -q 'credentials do not work' '$GATE_LOG'"
check "app credentials only: no secret or token in a process argument" bash -c "! grep -q 'csecret456\|cid123\|NEWTOKEN456' '$TMP/curl-args' '$TMP/security-args'"
check "app credentials only: nothing in the log" bash -c "! grep -rq 'csecret456\|NEWTOKEN456' '$TMP/c1/logs'"

# ---- an expired token is renewed ----
setup c2; reset
printf '%s' 'cid123:csecret456' > "$KC/acme-linear-app-client"; printf '%s' OLDTOKEN > "$KC/acme-linear-app"
run_live c2
check "expired token: renewed once" [ "$(tokens)" = 1 ]
check "expired token: the retry works" grep -q 'Authorization: Bearer NEWTOKEN456' "$TMP/curl-stdin"
check "expired token: no credentials error" bash -c "! grep -q 'credentials do not work' '$GATE_LOG'"

# ---- the token cannot be renewed: no runs, one notification, how to fix it ----
setup c3; reset; : > "$TMP/token-deny"
printf '%s' 'cid123:csecret456' > "$KC/acme-linear-app-client"; printf '%s' OLDTOKEN > "$KC/acme-linear-app"
cp "$TMP/sweep.json" "$TMP/reread.json"   # an issue is waiting: a run would start if the read worked
run_live c3
check "failed renewal: the log says the credentials do not work" logged "Linear credentials do not work"
check "failed renewal: the log says how to fix it" logged "acme-linear-app-client"
check "failed renewal: no run starts" no_run_started
check "failed renewal: one notification" [ "$(nnotify)" = 1 ]
run_live c3
check "failed renewal, next tick: still no notification" [ "$(nnotify)" = 1 ]
check "failed renewal: no secret in the log" bash -c "! grep -rq 'csecret456\|OLDTOKEN' '$TMP/c3/logs'"
rm -f "$TMP/token-deny"
run_live c3
check "after the fix: the notice flag is cleared" [ ! -e "$TMP/c3/state/linear-auth-notified" ]
check "after the fix: no new error" bash -c "[ \"\$(grep -c 'credentials do not work' '$GATE_LOG')\" = 2 ]"

# ---- no credentials at all ----
setup c4; reset; cp "$TMP/no-sweep.json" "$TMP/reread.json"
run_live c4
check "nothing stored: the log says how to fix it" logged "acme-linear-app-client"
check "nothing stored: one notification" [ "$(nnotify)" = 1 ]

# ---- an install with a personal key and a hand-fetched app token behaves as before ----
setup c5; reset
printf '%s' 'PERSONALKEY' > "$KC/acme-linear"; printf '%s' HANDTOKEN > "$KC/acme-linear-app"
run_live c5
check "personal key: sent as before (no Bearer)" grep -q 'Authorization: PERSONALKEY' "$TMP/curl-stdin"
check "personal key: no token request" [ "$(tokens)" = 0 ]
check "personal key: no credentials error" bash -c "! grep -q 'credentials do not work' '$GATE_LOG'"

finish_tests
