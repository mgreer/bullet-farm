# Sourced by every shell test that runs the gate (directly or through its driver).
# A safety net so a test can neither send a real notification nor touch the real ~/.factory:
#   test_safety_init <tmpdir>  puts a recording `osascript` first on PATH, unsets OSASCRIPT_BIN and points HOME at a
#                              throwaway folder (unless the caller already did)
#                              holding a decoy gate-owner file naming another folder (the Mac-with-a-gate case).
#   test_safety_check          adds a failure (FAILS) when osascript was reached through PATH, or when anything was written
#                              to $HOME/.factory/logs. Call it just before the summary.
# A test that wants a notifier sets OSASCRIPT_BIN to its own fake; only a test that reaches the real one fails.

test_safety_init() {
  local t=$1
  TEST_SAFETY_DIR="$t/safety"; mkdir -p "$TEST_SAFETY_DIR/bin"
  TEST_SAFETY_CALLS="$TEST_SAFETY_DIR/osascript.calls"; : > "$TEST_SAFETY_CALLS"
  # Also appends to the runner's own record (SHELL_TESTS_CALLS) when there is one, so this recorder does not hide calls from it.
  printf '#!/bin/sh\necho "osascript $*" >> "%s"\n[ -z "$SHELL_TESTS_CALLS" ] || echo "osascript $*" >> "$SHELL_TESTS_CALLS"\nexit 0\n' "$TEST_SAFETY_CALLS" > "$TEST_SAFETY_DIR/bin/osascript"
  chmod +x "$TEST_SAFETY_DIR/bin/osascript"
  # The dashboard installer builds its page with node and npm. A test must never download packages or build the page
  # (CI's Linux front-end job does that), so a stub node reports 24 and a stub npm only writes a placeholder build.
  printf '#!/bin/sh\n[ "$1" = "--version" ] && echo v24.0.0\nexit 0\n' > "$TEST_SAFETY_DIR/bin/node"
  printf '#!/bin/sh\ncase "$1" in\n  ci) mkdir -p node_modules ;;\n  run) mkdir -p ../dist/assets; echo "<meta name=\\"doctor-token\\" content=\\"__DOCTOR_TOKEN__\\">" > ../dist/index.html ;;\nesac\nexit 0\n' > "$TEST_SAFETY_DIR/bin/npm"
  chmod +x "$TEST_SAFETY_DIR/bin/node" "$TEST_SAFETY_DIR/bin/npm"
  export PATH="$TEST_SAFETY_DIR/bin:$PATH"
  unset OSASCRIPT_BIN
  case "$HOME" in "$t"/*) ;; *) export HOME="$t/home" ;; esac
  # A Mac that already has a gate installed: a gate-owner naming another folder, so a gate that reads the real
  # ~/.factory would stand down and one that logs there would leave files in logs/.
  mkdir -p "$HOME/.factory"
  [ -e "$HOME/.factory/gate-owner" ] || echo "/some/other/folder" > "$HOME/.factory/gate-owner"
}

test_safety_check() {
  if [ -s "$TEST_SAFETY_CALLS" ]; then
    echo "FAIL safety: this test reached the real osascript (a real notification would have been sent); point OSASCRIPT_BIN at a fake:"
    sed 's/^/     /' "$TEST_SAFETY_CALLS"
    FAILS=$((FAILS + 1))
  fi
  if [ -n "$(find "$HOME/.factory/logs" -type f 2>/dev/null | head -n 1)" ]; then
    echo "FAIL safety: this test wrote to \$HOME/.factory/logs (the gate must log to a folder the test set):"
    find "$HOME/.factory/logs" -type f | sed 's/^/     /'
    FAILS=$((FAILS + 1))
  fi
}
