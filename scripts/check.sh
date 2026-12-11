#!/usr/bin/env bash
# One command for contributors: hygiene, hook tests, shell tests and the dashboard page checks. A step the machine
# cannot run is skipped with a message saying why; it is not a failure. Fails if any step that ran failed.
#
#   scripts/check.sh           everything this machine can run (about 7 minutes on a Mac)
#   scripts/check.sh --quick   hygiene and hook tests only (about 90 seconds); the Stop hook uses this
#
# Needs no factory.yaml. Run it from a clean environment: leftover FACTORY_* variables change what the tests read.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
QUICK=0
case "${1:-}" in
  --quick) QUICK=1 ;;
  "") ;;
  *) echo "usage: scripts/check.sh [--quick]" >&2; exit 2 ;;
esac
for _v in $(compgen -e | grep '^FACTORY_' || true); do unset "$_v"; done

passed=(); failed=(); skipped=()
have() { command -v "$1" >/dev/null 2>&1; }
# step <name> <command...>: run it and record the result.
step() {
  local name=$1; shift
  echo "=== $name ==="
  if "$@"; then passed+=("$name"); else failed+=("$name"); fi
}
skip() { echo "=== $1: skipped, $2 ==="; skipped+=("$1 ($2)"); }

step "hygiene" bash scripts/check-hygiene.sh

if have uv; then
  step "hook tests" uv run python -m unittest discover -s .claude/hooks
else
  skip "hook tests" "uv is not installed (https://docs.astral.sh/uv/)"
fi

if [ "$QUICK" = 1 ]; then
  skip "shell tests" "--quick"
  skip "dashboard page" "--quick"
else
  missing=""
  [ "$(uname -s)" = Darwin ] || missing="needs macOS (security, BSD date and sed)"
  for t in uv yq jq; do have "$t" || missing="${missing:+$missing; }$t is not installed"; done
  if [ -n "$missing" ]; then skip "shell tests" "$missing"; else step "shell tests" bash scripts/run-shell-tests.sh; fi

  node_major=""
  have node && node_major=$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null)
  if [ "$node_major" != 24 ] || ! have npm; then
    skip "dashboard page" "needs Node 24 and npm, found ${node_major:+node $node_major}${node_major:-no node}"
  else
    dashboard_page() ( cd scripts/dashboard/web && npm ci --ignore-scripts && npm run typecheck && npm test && npm run build )
    step "dashboard page" dashboard_page
  fi
fi

echo
echo "=== check.sh summary ==="
[ ${#passed[@]} -gt 0 ] && printf 'passed:  %s\n' "${passed[@]}"
[ ${#skipped[@]} -gt 0 ] && printf 'skipped: %s\n' "${skipped[@]}"
[ ${#failed[@]} -gt 0 ] && printf 'FAILED:  %s\n' "${failed[@]}"
[ ${#failed[@]} -eq 0 ]
