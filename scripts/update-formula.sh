#!/bin/bash
# Rewrites the release `url` and `sha256` of a Homebrew formula and nothing else.
#   scripts/update-formula.sh <formula file> <version X.Y.Z> <sha256, 64 hex characters>
# Only the first top-level (two-space indent) `url` and `sha256` lines change; a `resource` block's lines are left alone.
# Refuses a bad version or sha256, a missing file, and a formula without a top-level `url` or `sha256` line.
set -euo pipefail

REPO_URL="${FORMULA_REPO_URL:-https://github.com/mgreer/bullet-farm}"

[ "$#" -eq 3 ] || { echo "usage: update-formula.sh <formula file> <version X.Y.Z> <sha256>" >&2; exit 2; }
FILE="$1"; VERSION="$2"; SHA="$3"

[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "update-formula: version must be X.Y.Z, got '$VERSION'" >&2; exit 2; }
[[ "$SHA" =~ ^[0-9a-fA-F]{64}$ ]] || { echo "update-formula: sha256 must be 64 hex characters" >&2; exit 2; }
[ -f "$FILE" ] || { echo "update-formula: no such file: $FILE" >&2; exit 2; }
grep -qE '^  url "' "$FILE" || { echo "update-formula: $FILE has no top-level url line" >&2; exit 1; }
grep -qE '^  sha256 "' "$FILE" || { echo "update-formula: $FILE has no top-level sha256 line" >&2; exit 1; }

SHA=$(printf '%s' "$SHA" | tr 'A-F' 'a-f')
URL="$REPO_URL/releases/download/v$VERSION/bullet-farm-$VERSION.tar.gz"
TMP=$(mktemp "${TMPDIR:-/tmp}/update-formula.XXXXXX")
trap 'rm -f "$TMP"' EXIT
awk -v url="$URL" -v sha="$SHA" '
  !u && /^  url "/    { print "  url \"" url "\""; u = 1; next }
  !s && /^  sha256 "/ { print "  sha256 \"" sha "\""; s = 1; next }
  { print }
' "$FILE" > "$TMP"
cat "$TMP" > "$FILE"
echo "update-formula: $FILE now at $VERSION"
