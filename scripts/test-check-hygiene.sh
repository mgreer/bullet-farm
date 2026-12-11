#!/bin/bash
# Tests for check-hygiene.sh: passes on a clean repo, fails on a forbidden term, ignores exempt files.
#
#   scripts/test-check-hygiene.sh
set -uo pipefail
S="$(cd "$(dirname "$0")" && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/hygiene-test.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
FAILS=0
check() { local d=$1; shift; if "$@"; then echo "ok   $d"; else echo "FAIL $d"; FAILS=$((FAILS+1)); fi; }
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "$TMP/r/scripts"; cp "$S/check-hygiene.sh" "$TMP/r/scripts/"
git -C "$TMP/r" init -q; echo clean > "$TMP/r/a.txt"; git -C "$TMP/r" add -A
check "clean repo passes" "$TMP/r/scripts/check-hygiene.sh" >/dev/null
echo "see /Users/someone/x" > "$TMP/r/b.txt"; git -C "$TMP/r" add b.txt
check "home directory path fails" bash -c "! '$TMP/r/scripts/check-hygiene.sh' >/dev/null 2>&1"
# private terms: read from an untracked file, never from the script
printf '# comment\n\nsecretname\n' > "$TMP/private-terms"
echo "mentions SecretName" > "$TMP/r/b.txt"; git -C "$TMP/r" add b.txt
check "no private terms file: neutral terms only, passes" "$TMP/r/scripts/check-hygiene.sh" >/dev/null
check "private term from HYGIENE_PRIVATE_TERMS_FILE fails (case-insensitive)" bash -c "! HYGIENE_PRIVATE_TERMS_FILE='$TMP/private-terms' '$TMP/r/scripts/check-hygiene.sh' >/dev/null 2>&1"
check "--list does not print private terms" bash -c "! HYGIENE_PRIVATE_TERMS_FILE='$TMP/private-terms' '$TMP/r/scripts/check-hygiene.sh' --list | grep -qi secretname"
printf 'secretname\n' > "$TMP/r/.hygiene-private-terms"
check "private terms in .hygiene-private-terms in the repo root fail" bash -c "! '$TMP/r/scripts/check-hygiene.sh' >/dev/null 2>&1"
rm "$TMP/r/.hygiene-private-terms"
git -C "$TMP/r" rm -qf b.txt
check "removing the file passes again" "$TMP/r/scripts/check-hygiene.sh" >/dev/null
echo "the real repo is clean:"; check "this repo passes" "$S/check-hygiene.sh"
exit $((FAILS > 0))
