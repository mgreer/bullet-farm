#!/usr/bin/env bash
# PreToolUse hook (Bash): runs block-main-push.py through uv and fails closed.
# If uv is missing or cannot start Python, a `git push` or a `gh` command is refused here, in plain shell, so the
# guard never lets a push to main through just because the hook could not start.
# `--offline`: a hook never downloads anything; `uv python install` (docs/factory/setup.md) does that once.
# A uv that hangs is cut off after BLOCK_MAIN_PUSH_UV_TIMEOUT seconds (default 6, under the hook's 10 s timeout) with
# perl (no `timeout` on stock macOS), which kills uv's whole process group, and takes the same fail-closed path.
# Without perl, uv runs unbounded.
# The fallback path uses only bash, cat, grep and rm.
set -uo pipefail
input=$(cat)
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
err=$(mktemp "${TMPDIR:-/tmp}/block-main-push.XXXXXX" 2>/dev/null) || err=/dev/null
cleanup() { [ "$err" = /dev/null ] || rm -f "$err"; }

if command -v uv >/dev/null 2>&1; then
  limit="${BLOCK_MAIN_PUSH_UV_TIMEOUT:-6}"
  bound=()
  if command -v perl >/dev/null 2>&1; then
    # uv runs in its own process group; at the limit (and on exit) the whole group is killed, so no child of uv
    # outlives the hook or holds its output open.
    bound=(perl -e '$l = shift; $p = fork; defined $p or exit 127;
      if (!$p) { setpgrp(0, 0); exec @ARGV or exit 127 }
      $SIG{ALRM} = sub { kill "KILL", -$p; exit 124 };
      alarm $l; waitpid($p, 0); kill "KILL", -$p;
      exit($? & 127 ? 128 + ($? & 127) : $? >> 8)' "$limit")
  fi
  printf '%s' "$input" | "${bound[@]}" uv run --offline --no-project --script "$here/block-main-push.py" 2>"$err"
  rc=$?
  if [ $rc -eq 0 ]; then cleanup; exit 0; fi
  # The hook's own verdicts start with one of these lines; anything else is uv failing to start it.
  if [ "$err" != /dev/null ] && grep -qE '^(Blocked by \.claude/hooks/block-main-push\.py|block-main-push\.py crashed)' "$err"; then
    cat "$err" >&2; cleanup; exit 2
  fi
  reason="uv could not run the push guard (exit $rc)"
else
  reason="uv is not on PATH"
fi
cleanup

if grep -Eq 'git.*push|\bgh\b' <<< "$input"; then
  echo "Blocked by .claude/hooks/block-main-push.sh: $reason, so a git push or gh command is refused (fail closed). Install uv (brew install uv), then run 'uv python install'." >&2
  exit 2
fi
exit 0
