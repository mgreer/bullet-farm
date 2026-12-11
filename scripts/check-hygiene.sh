#!/bin/bash
# Fails if a tracked engine file names a project-specific term (a home directory, a private name). Project facts belong
# in factory.yaml; the engine and its example stay neutral.
#
#   scripts/check-hygiene.sh            check the tracked files of this repo
#   scripts/check-hygiene.sh --list     print the terms and the files exempt from the check
#
# Two sources of terms:
#   - the neutral terms below, which any clone checks;
#   - private terms, one extended regular expression per line (blank lines and # comments ignored), read from an untracked,
#     git-ignored file: $HYGIENE_PRIVATE_TERMS_FILE, else .hygiene-private-terms in the repo root. The file is optional: a
#     clone or CI run without it checks the neutral terms only. The file is never committed, so the terms it holds (names
#     that must not appear in a public snapshot) are not themselves in the tracked tree.
# Exempt: this script, LICENSE, and tests that must name example values to prove a second project's output holds none of them.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TERMS='/Users/'
EXEMPT='^(LICENSE|scripts/check-hygiene\.sh|scripts/test-check-hygiene\.sh|scripts/test-fixture-project\.sh|scripts/test-render-prompt\.sh)$'
PRIVATE_FILE="${HYGIENE_PRIVATE_TERMS_FILE:-$ROOT/.hygiene-private-terms}"

PRIVATE=""
if [ -f "$PRIVATE_FILE" ]; then
  PRIVATE=$(grep -vE '^[[:space:]]*(#|$)' "$PRIVATE_FILE" | paste -sd'|' - || true)
fi
[ -z "$PRIVATE" ] || TERMS="$TERMS|$PRIVATE"

if [ "${1:-}" = "--list" ]; then
  echo "terms: /Users/${PRIVATE:+ and ${PRIVATE_FILE##*/} ($(grep -cvE '^[[:space:]]*(#|$)' "$PRIVATE_FILE") private terms, not shown)}"
  echo "exempt: $EXEMPT"
  exit 0
fi

cd "$ROOT" || exit 2
HITS=$(git ls-files -z | tr '\0' '\n' | grep -vE "$EXEMPT" | tr '\n' '\0' | xargs -0 grep -nIiE "$TERMS" 2>/dev/null || true)
if [ -n "$HITS" ]; then
  echo "check-hygiene: project-specific terms in the engine (move them to factory.yaml or the fixtures):" >&2
  printf '%s\n' "$HITS" | cut -c1-200 >&2
  exit 1
fi
echo "check-hygiene: ok${PRIVATE:+ (with private terms)}"
