#!/bin/bash
# Runs every scripts/test-*.sh in parallel, the way CI does, on a pretend Mac that already has a gate installed: HOME
# holds a gate-owner file naming another folder, and a recording `osascript` is first on PATH with OSASCRIPT_BIN unset.
# Each test also gets its own throwaway HOME with a decoy gate-owner (scripts/lib-test-safety.sh).
#
#   scripts/run-shell-tests.sh                                  # every scripts/test-*.sh
#   scripts/run-shell-tests.sh scripts/test-sync-board.sh ...   # just these
#   FACTORY_TEST_JOBS=2 scripts/run-shell-tests.sh              # at most 2 files at a time
#
# Every file runs, even when one fails, each with standard input closed and its output kept in its own log. When all
# have finished the logs are printed one file after another (as collapsible groups on GitHub Actions), then a summary
# names each failed file and its FAIL lines. Fails when a test file fails, when anything was recorded as a call to
# osascript, or when anything was added to $HOME/.factory/logs. A test file must run on its own (it makes its own
# temp dirs and picks its own ports).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"

# Internal: run one file, keep its output and exit status, print one progress line.
if [ "${1:-}" = --one ]; then
  f=$2; out=$3; name=$(basename "$f" .sh)
  start=$(date +%s)
  bash "$f" < /dev/null > "$out/$name.log" 2>&1
  rc=$?
  echo "$rc" > "$out/$name.rc"
  if [ "$rc" = 0 ]; then echo "finished  $name ($(( $(date +%s) - start ))s)"; else echo "FAILED    $name (exit $rc, $(( $(date +%s) - start ))s)"; fi
  exit 0
fi

cd "$HERE/.." || exit 1
# uv keeps its cache and Pythons under the real HOME; keep using them after HOME changes.
export UV_CACHE_DIR="${UV_CACHE_DIR:-$(uv cache dir 2>/dev/null)}"
export UV_PYTHON_INSTALL_DIR="${UV_PYTHON_INSTALL_DIR:-$(uv python dir 2>/dev/null)}"
JOBS="${FACTORY_TEST_JOBS:-}"
for _v in $(compgen -e | grep '^FACTORY_' || true); do unset "$_v"; done
unset OSASCRIPT_BIN
W=$(mktemp -d "${TMPDIR:-/tmp}/shell-tests.XXXXXX"); W="$(cd "$W" && pwd -P)"
trap 'rm -rf "$W"' EXIT
export HOME="$W/home"; mkdir -p "$HOME/.factory" "$W/bin" "$W/out"
echo "/some/other/folder" > "$HOME/.factory/gate-owner"
CALLS="$W/osascript.calls"; : > "$CALLS"; export SHELL_TESTS_CALLS="$CALLS"
printf '#!/bin/sh\necho "osascript $*" >> "%s"\nexit 0\n' "$CALLS" > "$W/bin/osascript"; chmod +x "$W/bin/osascript"
export PATH="$W/bin:$PATH"

if [ -z "$JOBS" ]; then
  # The tests mostly wait on sleeps and child processes rather than the CPU, so run more files than cores.
  JOBS=$(( $(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 2) * 3 ))
fi
if [ $# -gt 0 ]; then
  FILES=("$@")
else
  FILES=()
  # Largest first: the big files start early and the small ones fill the gaps.
  while IFS= read -r f; do FILES+=("$f"); done < <(ls -S "$HERE"/test-*.sh)
fi

echo "running ${#FILES[@]} test files, $JOBS at a time"
begin=$(date +%s)
printf '%s\n' "${FILES[@]}" | xargs -P "$JOBS" -I{} bash "$HERE/run-shell-tests.sh" --one {} "$W/out"
total=$(( $(date +%s) - begin ))

fail=0; failed=()
for f in "${FILES[@]}"; do
  name=$(basename "$f" .sh)
  rc=$(cat "$W/out/$name.rc" 2>/dev/null || echo "no result")
  [ -n "${GITHUB_ACTIONS:-}" ] && echo "::group::$name"
  echo "=== $name ==="
  cat "$W/out/$name.log" 2>/dev/null
  [ -n "${GITHUB_ACTIONS:-}" ] && echo "::endgroup::"
  if [ "$rc" != 0 ]; then failed+=("$name"); fail=1; fi
done

echo
echo "=== summary: ${#FILES[@]} files in ${total}s ==="
for name in "${failed[@]+"${failed[@]}"}"; do
  echo "FAILED FILE: $name (exit $(cat "$W/out/$name.rc" 2>/dev/null || echo "no result"))"
  grep -E '^FAIL' "$W/out/$name.log" 2>/dev/null | sed 's/^/    /'
  [ -n "${GITHUB_ACTIONS:-}" ] && echo "::error file=scripts/$name.sh::$name failed"
done
if [ -s "$CALLS" ]; then
  echo "::error::a test reached the real osascript (it would have sent a real notification):"; cat "$CALLS"; fail=1
fi
if [ -n "$(find "$HOME/.factory/logs" -type f 2>/dev/null | head -n 1)" ]; then
  echo "::error::the tests wrote to \$HOME/.factory/logs:"; find "$HOME/.factory/logs" -type f; fail=1
fi
[ "$fail" = 0 ] && echo "all test files passed"
exit $fail
