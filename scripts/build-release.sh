#!/bin/bash
# Builds a release archive: the engine files, the built dashboard page and the version, in one .tar.gz.
#
#   scripts/build-release.sh --tag v1.2.3 [--ref <git ref>] [--out <dir>] [--dist <built page dir>]
#
#   --tag   the version tag; it must be vX.Y.Z and match the VERSION file at the ref (the release job passes the pushed tag)
#   --ref   what to archive (default: the tag)
#   --out   where the archive and its checksum go (default: ./release-out)
#   --dist  a page that is already built (the dashboard's dist folder). Without it the page is built with Node 24:
#           npm ci --ignore-scripts, npm run build, in scripts/dashboard/web (this is what the release job does, on Linux).
# Writes <out>/bullet-farm-<version>.tar.gz and <out>/bullet-farm-<version>.tar.gz.sha256. The archive unpacks to
# bullet-farm-<version>/, holds no .git, and has a RELEASE file: that file is what makes the scripts run in release mode
# (docs/factory/setup.md). Needs git, tar and shasum (or sha256sum); Node only when --dist is not given.
set -euo pipefail
TAG=""; REF=""; OUT="release-out"; DIST=""
while [ $# -gt 0 ]; do
  case "$1" in
    --tag) TAG="${2:-}"; shift 2 ;;
    --ref) REF="${2:-}"; shift 2 ;;
    --out) OUT="${2:-}"; shift 2 ;;
    --dist) DIST="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    *) echo "build-release: unknown argument $1" >&2; exit 2 ;;
  esac
done
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
die() { echo "build-release: $*" >&2; exit 1; }
[ -n "$TAG" ] || die "--tag vX.Y.Z is required"
case "$TAG" in v[0-9]*.[0-9]*.[0-9]*) ;; *) die "the tag '$TAG' is not a version tag (vX.Y.Z)" ;; esac
VERSION="${TAG#v}"
case "$VERSION" in *[!0-9A-Za-z.+-]*) die "the tag '$TAG' has characters a version should not have" ;; esac
[ -n "$REF" ] || REF="$TAG"
git -C "$ROOT" rev-parse --verify -q "$REF^{commit}" >/dev/null || die "no such ref: $REF"
FILE_VERSION="$(git -C "$ROOT" show "$REF:VERSION" 2>/dev/null | head -n 1)" || FILE_VERSION=""
[ "$FILE_VERSION" = "$VERSION" ] || die "the tag $TAG does not match the VERSION file at $REF (${FILE_VERSION:-missing}). Change VERSION in a pull request, then tag the merge commit."

WORK="$(mktemp -d "${TMPDIR:-/tmp}/bf-release.XXXXXX")"; trap 'rm -rf "$WORK"' EXIT
NAME="bullet-farm-$VERSION"
mkdir -p "$WORK/$NAME" "$OUT"
# The engine files: everything tracked except what only contributors use (tests, CI config, the page's source).
git -C "$ROOT" archive --format=tar "$REF" -- . ':!.github' ':!scripts/dashboard/web' ':!scripts/fixtures' ':!scripts/test-*.sh' \
  ':!scripts/lib-watcher-gate-test.sh' ':!scripts/lib-test-safety.sh' ':!scripts/run-shell-tests.sh' \
  | tar -x -C "$WORK/$NAME"

if [ -z "$DIST" ]; then
  command -v npm >/dev/null 2>&1 || die "npm not found: building the page needs Node 24 (or pass --dist <built page>)"
  BUILD="$WORK/build"; mkdir -p "$BUILD"
  git -C "$ROOT" archive --format=tar "$REF" -- scripts/dashboard/web images | tar -x -C "$BUILD"
  ( cd "$BUILD/scripts/dashboard/web" && npm ci --ignore-scripts --no-audit --no-fund && npm run build ) >&2
  DIST="$BUILD/scripts/dashboard/dist"
fi
[ -f "$DIST/index.html" ] || die "no index.html in $DIST: the page is not built"
mkdir -p "$WORK/$NAME/scripts/dashboard"
cp -R "$DIST" "$WORK/$NAME/scripts/dashboard/dist"

COMMIT="$(git -C "$ROOT" rev-parse "$REF^{commit}")"
printf 'version %s\ncommit %s\n' "$VERSION" "$COMMIT" > "$WORK/$NAME/RELEASE"
OUT="$(cd "$OUT" && pwd)"
tar -C "$WORK" --no-xattrs -czf "$OUT/$NAME.tar.gz" "$NAME"
if command -v shasum >/dev/null 2>&1; then ( cd "$OUT" && shasum -a 256 "$NAME.tar.gz" > "$NAME.tar.gz.sha256" )
else ( cd "$OUT" && sha256sum "$NAME.tar.gz" > "$NAME.tar.gz.sha256" ); fi
echo "Built $OUT/$NAME.tar.gz ($(wc -c < "$OUT/$NAME.tar.gz" | tr -d ' ') bytes)"
