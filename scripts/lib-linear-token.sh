#!/bin/bash
# The one place that sends the Linear app token (BUL-78). Source it; it only defines functions.
# Needs: curl, jq, security.
#
#   lt_token <service>                       prints the Keychain item's value; returns 1 when there is none
#   lt_post <service> <bearer|raw> <api url> <timeout seconds> <json body>
#                                            prints the response body. Returns 1 on a transport error (message on stdout).
#                                            With `bearer` (the app token): when Linear rejects the token and the Keychain
#                                            item "<service>-client" exists, it fetches a new token with the client
#                                            credentials, replaces the item and sends the request once more.
#   lt_hint <service>                        the plain "renew by hand" line
#   lt_read_mode <key service> <app service> prints which credential reads: "app" (the app token, fetched and renewed
#                                            from "<app service>-client") or "key" (the personal API key); returns 1
#                                            when there is neither (BUL-74)
#   lt_read <key service> <app service> <api url> <timeout> <json body>
#                                            lt_post with whichever credential lt_read_mode picks
#
# The app credentials are the one thing a new install stores: "<app service>-client". The token item is then made on
# first use and renewed when Linear rejects it. An install that stores only a personal key, or a personal key and a
# hand-fetched app token (no "-client" item), keeps reading with the personal key as before.
# LT_WRITE_OUT=1 makes lt_post return the HTTP status code on a last line after the body.
#
# "<service>-client" holds "<client id>:<client secret>" in one item. Secrets go to curl and security on stdin, never
# on a command line, and nothing here prints a token or a secret. One renewal at a time: a lock directory; a process
# that waited for it reads the Keychain again first and only fetches when the token is still the rejected one.
# Overrides for tests: LINEAR_TOKEN_URL (the token endpoint), LINEAR_TOKEN_LOCK_DIR.

lt_token() { local v; v=$(security find-generic-password -s "$1" -w 2>/dev/null) || return 1; [ -n "$v" ] || return 1; printf '%s' "$v"; }

lt_hint() {
  printf "store the app's <client id>:<client secret> so the factory renews the token itself (docs/factory/setup.md): security add-generic-password -U -s '%s-client' -a \"\$USER\" -w ; or renew it by hand: fetch a new token and run: security add-generic-password -U -s '%s' -a \"\$USER\" -w" "$1" "$1"
}

# lt_rejected <response>: true when Linear says the token is not accepted.
lt_rejected() {
  printf '%s' "$1" | jq -e '(.errors // []) | any(((.extensions.type // "") | test("authentication"; "i")) or ((.extensions.code // "") == "AUTHENTICATION_ERROR") or ((.message // "") | test("authentication required|not authenticated"; "i")))' >/dev/null 2>&1
}

# lt_send <token> <bearer|raw> <api url> <timeout> <body>
lt_send() {
  local hdr="Authorization: $1"
  [ "$2" = bearer ] && hdr="Authorization: Bearer $1"
  printf 'header = "%s"\n' "$hdr" | curl -sS --connect-timeout 10 --max-time "$4" --config - \
    ${LT_WRITE_OUT:+-w '\n%{http_code}'} -H 'Content-Type: application/json' --data "$5" "$3" 2>&1
}

# lt_body <response>: the response without the trailing status code line (when LT_WRITE_OUT is set)
lt_body() { if [ -n "${LT_WRITE_OUT:-}" ]; then printf '%s' "${1%$'\n'*}"; else printf '%s' "$1"; fi; }

lt_token_url() {
  if [ -n "${LINEAR_TOKEN_URL:-}" ]; then printf '%s' "$LINEAR_TOKEN_URL"; return; fi
  printf '%s' "${1%/graphql}/oauth/token"
}

lt_lock_dir() { printf '%s/linear-token-%s.lock' "${LINEAR_TOKEN_LOCK_DIR:-${TMPDIR:-/tmp}}" "$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_')"; }

# lt_fetch <service> <api url> <timeout>: asks for a new token and stores it. Returns 1 with a reason on stdout.
lt_fetch() {
  local svc=$1 api=$2 to=$3 item cid sec resp tok url
  item=$(lt_token "$svc-client") || { echo "no Keychain item '$svc-client'"; return 1; }
  cid=${item%%:*}; sec=${item#*:}; item=""
  { [ -n "$cid" ] && [ -n "$sec" ] && [ "$cid" != "$sec" ]; } || { echo "the item '$svc-client' is not <client id>:<client secret>"; return 1; }
  url=$(lt_token_url "$api")
  # values go through the environment to jq (not argv) and out to curl on stdin
  resp=$(LT_ID="$cid" LT_SEC="$sec" jq -rn '"data = \"grant_type=client_credentials&client_id=\(env.LT_ID | @uri)&client_secret=\(env.LT_SEC | @uri)&scope=read%2Cwrite%2Ccomments%3Acreate\""' \
    | curl -sS --connect-timeout 10 --max-time "$to" --config - -X POST "$url" 2>&1) || { cid=""; sec=""; echo "token request failed"; return 1; }
  cid=""; sec=""
  tok=$(printf '%s' "$resp" | jq -r '.access_token // empty' 2>/dev/null)
  resp=""
  [ -n "$tok" ] || { echo "Linear gave no token (check the client ID and secret, and that client credentials tokens are on)"; return 1; }
  case "$tok" in *[!A-Za-z0-9._~+/=-]*) tok=""; echo "unexpected token format"; return 1 ;; esac
  # security -i reads its command from stdin, so the token is not in any process argument
  printf 'add-generic-password -U -s "%s" -a "%s" -w "%s"\n' "$svc" "${USER:-factory}" "$tok" | security -i >/dev/null 2>&1 \
    || { tok=""; echo "could not store the new token in the Keychain"; return 1; }
  tok=""
  return 0
}

# lt_renew <service> <api url> <timeout> <rejected token>: returns 0 when the Keychain has a token other than the
# rejected one (renewed here or by a process we waited for). Reason on stdout when 1.
lt_renew() {
  local svc=$1 dir waited=0 cur rc=1 why
  security find-generic-password -s "$svc-client" >/dev/null 2>&1 || { echo "no Keychain item '$svc-client'"; return 1; }
  dir=$(lt_lock_dir "$svc")
  until mkdir "$dir" 2>/dev/null; do
    # a lock older than two minutes belongs to a dead process
    if [ -n "$(find "$dir" -maxdepth 0 -mmin +2 2>/dev/null)" ]; then rmdir "$dir" 2>/dev/null; continue; fi
    sleep 0.2; waited=$((waited + 1))
    [ "$waited" -le 300 ] || { echo "timed out waiting for another renewal"; return 1; }
  done
  cur=$(lt_token "$svc") || cur=""
  if [ -n "$cur" ] && [ "$cur" != "$4" ]; then rc=0   # renewed while we waited
  elif why=$(lt_fetch "$svc" "$2" "$3"); then rc=0
  else echo "$why"; fi
  rmdir "$dir" 2>/dev/null
  return $rc
}

lt_post() {
  local svc=$1 mode=$2 api=$3 to=$4 body=$5 tok resp why
  if ! tok=$(lt_token "$svc"); then
    # first use: no token item yet, but the client credentials are stored: fetch the first token (BUL-74)
    tok=""
    if [ "$mode" = bearer ] && security find-generic-password -s "$svc-client" >/dev/null 2>&1; then
      if why=$(lt_renew "$svc" "$api" "$to" ""); then tok=$(lt_token "$svc") || tok=""; else
        echo "linear: no app token yet and could not fetch one ($why); $(lt_hint "$svc")" >&2
        echo "could not fetch the app token ($why)"; return 1
      fi
    fi
    [ -n "$tok" ] || { echo "no Keychain item '$svc'"; return 1; }
  fi
  resp=$(lt_send "$tok" "$mode" "$api" "$to" "$body") || { echo "request failed: $(printf '%s' "${resp:0:80}" | tr '\n' ' ')"; tok=""; return 1; }
  if [ "$mode" = bearer ] && lt_rejected "$(lt_body "$resp")"; then
    if why=$(lt_renew "$svc" "$api" "$to" "$tok"); then
      tok=$(lt_token "$svc") || tok=""
      [ -n "$tok" ] || { echo "no Keychain item '$svc'"; return 1; }
      resp=$(lt_send "$tok" "$mode" "$api" "$to" "$body") || { echo "request failed: $(printf '%s' "${resp:0:80}" | tr '\n' ' ')"; tok=""; return 1; }
    else
      echo "linear: the app token was rejected and could not be renewed ($why); $(lt_hint "$svc")" >&2
    fi
  fi
  tok=""
  printf '%s' "$resp"
}

# lt_read_mode <key service> <app service>
lt_read_mode() {
  if security find-generic-password -s "$2-client" >/dev/null 2>&1; then echo app
  elif security find-generic-password -s "$1" >/dev/null 2>&1; then echo key
  elif security find-generic-password -s "$2" >/dev/null 2>&1; then echo app
  else return 1; fi
}

# lt_read <key service> <app service> <api url> <timeout> <json body>
lt_read() {
  local mode
  mode=$(lt_read_mode "$1" "$2") || { echo "no Keychain item '$2-client' (the app's client ID and secret) and no item '$1'"; return 1; }
  if [ "$mode" = app ]; then lt_post "$2" bearer "$3" "$4" "$5"; else lt_post "$1" raw "$3" "$4" "$5"; fi
}
