#!/bin/bash
# Tests for scripts/check.sh: which steps run, which are skipped and why, --quick, and the exit code. It runs a copy of
# check.sh in a throwaway tree whose hygiene check and shell-test runner are stubs, with a PATH holding only stub tools
# (uv, yq, jq, node, npm) and the few system tools check.sh itself needs, so the result does not depend on this machine.
#
#   scripts/test-check.sh
set -uo pipefail
SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/check-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
FAILS=0
check() { local desc=$1; shift; if "$@"; then echo "ok   $desc"; else echo "FAIL $desc"; FAILS=$((FAILS + 1)); fi; }
has() { grep -q -- "$1" "$TMP/out"; }
not() { ! "$@"; }

TREE="$TMP/tree"; BIN="$TMP/bin"; LOG="$TMP/calls"
mkdir -p "$TREE/scripts" "$BIN"
cp "$SCRIPTS/check.sh" "$TREE/scripts/check.sh"
mkdir -p "$TREE/scripts/dashboard/web"
stub() {  # stub <name> <body>: an executable in the stub bin that logs its call
  printf '#!/bin/bash\necho "%s $*" >> "%s"\n%s\n' "$1" "$LOG" "${2:-exit 0}" > "$BIN/$1"; chmod +x "$BIN/$1"
}
# The system tools check.sh needs, linked in so that PATH holds nothing else.
for t in bash dirname grep uname env; do ln -s "$(command -v "$t")" "$BIN/$t"; done
printf '#!/bin/bash\necho "hygiene" >> "%s"\nexit "${STUB_HYGIENE_RC:-0}"\n' "$LOG" > "$TREE/scripts/check-hygiene.sh"
printf '#!/bin/bash\necho "shell-tests" >> "%s"\nexit "${STUB_SHELL_RC:-0}"\n' "$LOG" > "$TREE/scripts/run-shell-tests.sh"

run() {  # run <args...>: output in $TMP/out, exit code in $RC, calls in $LOG
  : > "$LOG"
  env -i PATH="$BIN" HOME="$TMP" FACTORY_STATE_DIR="$TMP/leak" "$@" > "$TMP/out" 2>&1
  RC=$?
}
CHECK=(bash "$TREE/scripts/check.sh")

# No uv: hook tests are skipped with a message, the rest runs, and the run still passes.
run "${CHECK[@]}"
check "no uv: exit 0" [ "$RC" = 0 ]
check "no uv: hook tests skipped with the reason" has "hook tests: skipped, uv is not installed"
check "no uv: hygiene still ran" grep -q '^hygiene' "$LOG"

# uv present, --quick: hygiene and hook tests only; the other steps are skipped, not run.
stub uv
run "${CHECK[@]}" --quick
check "--quick: exit 0" [ "$RC" = 0 ]
check "--quick: hook tests ran through uv" grep -q '^uv run python -m unittest discover -s .claude/hooks' "$LOG"
check "--quick: shell tests not run" not grep -q '^shell-tests' "$LOG"
check "--quick: shell tests skipped" has "shell tests: skipped, --quick"
check "--quick: dashboard page skipped" has "dashboard page: skipped, --quick"

# Full run: missing yq/jq skips the shell tests with the reason; no node skips the dashboard page.
run "${CHECK[@]}"
check "full, no yq/jq: exit 0" [ "$RC" = 0 ]
check "full, no yq/jq: shell tests not run" not grep -q '^shell-tests' "$LOG"
check "full, no yq/jq: names the missing tools" has "yq is not installed; jq is not installed"
check "full, no node: dashboard page skipped" has "dashboard page: skipped, needs Node 24 and npm, found no node"

# Wrong Node major: skipped and says which one it found.
stub node 'echo 20'
stub npm
run "${CHECK[@]}"
check "node 20: dashboard page skipped, naming node 20" has "found node 20"

# Everything present: shell tests run (on a Mac; elsewhere they are skipped for the platform).
stub yq; stub jq; stub node 'echo 24'
run "${CHECK[@]}"
if [ "$(uname -s)" = Darwin ]; then
  check "all present: shell tests ran" grep -q '^shell-tests' "$LOG"
  check "all present: npm ci ran for the dashboard page" grep -q '^npm ci --ignore-scripts' "$LOG"
  check "all present: exit 0" [ "$RC" = 0 ]
else
  check "non-Mac: shell tests skipped for the platform" has "needs macOS"
fi

# Exit code: a failing step that ran fails the whole run, and the summary names it; later steps still run.
run env STUB_HYGIENE_RC=1 "${CHECK[@]}" --quick
check "failing hygiene: exit 1" [ "$RC" = 1 ]
check "failing hygiene: summary names it" has "FAILED:  hygiene"
check "failing hygiene: hook tests still ran" grep -q '^uv run' "$LOG"
if [ "$(uname -s)" = Darwin ]; then
  run env STUB_SHELL_RC=1 "${CHECK[@]}"
  check "failing shell tests: exit 1" [ "$RC" = 1 ]
  check "failing shell tests: summary names them" has "FAILED:  shell tests"
fi
stub uv 'exit 1'
run "${CHECK[@]}" --quick
check "failing hook tests: exit 1" [ "$RC" = 1 ]
check "failing hook tests: summary names them" has "FAILED:  hook tests"

# A skipped step alone is not a failure; an unknown argument is a usage error.
run "${CHECK[@]}" --bogus
check "unknown argument: exit 2 with usage" [ "$RC" = 2 ]
check "unknown argument: usage message" has "usage: scripts/check.sh"

# Leftover FACTORY_* variables are cleared before the steps run.
printf '#!/bin/bash\necho "hygiene FACTORY_STATE_DIR=${FACTORY_STATE_DIR:-unset}" >> "%s"\n' "$LOG" > "$TREE/scripts/check-hygiene.sh"
run "${CHECK[@]}" --quick
check "FACTORY_* variables are unset for the steps" grep -q 'FACTORY_STATE_DIR=unset' "$LOG"

echo
[ "$FAILS" = 0 ] && echo "all passed" || echo "$FAILS failed"
[ "$FAILS" = 0 ]
