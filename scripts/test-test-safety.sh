#!/bin/bash
# Self-test of scripts/lib-test-safety.sh: a test file that calls osascript, or writes to $HOME/.factory/logs, must
# fail and say why; a clean one must pass; each test's HOME gets a decoy gate-owner.
set -uo pipefail
SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
for _v in $(compgen -e | grep '^FACTORY_' || true); do unset "$_v"; done
unset SHELL_TESTS_CALLS   # the runner's own record must not see this self-test's deliberate osascript calls
T=$(mktemp -d "${TMPDIR:-/tmp}/test-safety.XXXXXX"); T="$(cd "$T" && pwd -P)"
trap 'rm -rf "$T"' EXIT
FAILS=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; FAILS=$((FAILS + 1)); }

# run_case <name> <body>: a minimal test file that sources the lib, runs body, then checks and exits like a real test.
run_case() {
  local f="$T/$1.sh"
  cat > "$f" <<EOF
#!/bin/bash
FAILS=0
. "$SCRIPTS/lib-test-safety.sh"; test_safety_init "$T/$1.tmp"
$2
test_safety_check
exit \$((FAILS > 0))
EOF
  mkdir -p "$T/$1.tmp"
  # HOME is the real one here on purpose: the lib must replace it with its own throwaway.
  env -u OSASCRIPT_BIN bash "$f" > "$T/$1.out" 2>&1; echo $? > "$T/$1.rc"
}

run_case clean 'test -s "$HOME/.factory/gate-owner" || FAILS=$((FAILS+1)); case "$HOME" in "'"$T"'"/*) ;; *) FAILS=$((FAILS+1));; esac'
[ "$(cat "$T/clean.rc")" = 0 ] && ok "clean test passes, HOME is a throwaway holding a gate-owner" || { bad "clean test passes"; cat "$T/clean.out"; }

run_case osa 'osascript -e "display notification \"x\""'
if [ "$(cat "$T/osa.rc")" != 0 ] && grep -q "reached the real osascript" "$T/osa.out"; then ok "calling osascript fails and says why"; else bad "calling osascript fails and says why"; cat "$T/osa.out"; fi

run_case logs 'mkdir -p "$HOME/.factory/logs"; echo x > "$HOME/.factory/logs/gate.log"'
if [ "$(cat "$T/logs.rc")" != 0 ] && grep -q 'wrote to \$HOME/.factory/logs' "$T/logs.out"; then ok "writing to \$HOME/.factory/logs fails and says why"; else bad "writing to logs fails and says why"; cat "$T/logs.out"; fi

# The runner's own record sees calls made through the lib's recorder.
: > "$T/runner.calls"
SHELL_TESTS_CALLS="$T/runner.calls" run_case rec 'osascript -e y'
[ -s "$T/runner.calls" ] && ok "the runner's record is not shadowed" || bad "the runner's record is not shadowed"

echo "$FAILS failures"
exit $((FAILS > 0))
