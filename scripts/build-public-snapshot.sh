#!/bin/bash
# Builds a public snapshot of this repo in a local folder, and checks it. It never creates a remote repo, never adds a
# remote and never pushes: publishing is a separate, manual step.
#
#   scripts/build-public-snapshot.sh --out <new folder> --author-email <id+login@users.noreply.github.com> [options]
#
#   --out <dir>            where to build it; must not exist, or be empty
#   --author-email <addr>  the author and committer of the one commit; must be a GitHub noreply address
#   --author-name <name>   default: the login part of the noreply address
#   --ref <ref>            what to snapshot, default origin/main (fetched first unless --no-fetch)
#   --no-fetch             do not fetch origin
#   --private-terms <file> default: $HYGIENE_PRIVATE_TERMS_FILE, else .hygiene-private-terms in this repo's root
#   --skip-tests           skip the hook tests and the shell tests. For testing this script only; the result is
#                          not a full check and the script says so.
#
# The snapshot is the tracked files of the ref as ONE commit, minus the paths in EXCLUDE (they stay private).
# Then it fails on the first problem it finds, after running them all:
#   - not exactly one commit, or an author or committer that is not the noreply address
#   - a commit whose files are not exactly those of the ref (minus EXCLUDE), for example a file an ignore rule dropped
#   - an excluded path or docs/notes present
#   - a workflow that pins a self-hosted runner (the public repo must run on GitHub-hosted runners)
#   - an email address in a tracked file that is not a noreply, example or placeholder address
#   - a private term (names that must not go public, personal email addresses) in a tracked file: the terms come from the
#     untracked private terms file, which is required here so the check cannot silently check nothing
#   - scripts/check-hygiene.sh, gitleaks (a secret scanner; must be installed), the hook tests, the shell tests
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Paths left out of the snapshot: the owner's private records.
EXCLUDE=("docs/factory/publishing-runbook.md")

OUT=""; EMAIL=""; NAME=""; REF="origin/main"; FETCH=1; TERMS_FILE=""; SKIP_TESTS=0
die() { echo "build-public-snapshot: $*" >&2; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT="${2:-}"; shift 2 ;;
    --author-email) EMAIL="${2:-}"; shift 2 ;;
    --author-name) NAME="${2:-}"; shift 2 ;;
    --ref) REF="${2:-}"; shift 2 ;;
    --no-fetch) FETCH=0; shift ;;
    --private-terms) TERMS_FILE="${2:-}"; shift 2 ;;
    --skip-tests) SKIP_TESTS=1; shift ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done
[ -n "$OUT" ] || die "--out <folder> is required"
[ -n "$EMAIL" ] || die "--author-email <id+login@users.noreply.github.com> is required"
case "$EMAIL" in *@users.noreply.github.com) ;; *) die "--author-email must be a GitHub noreply address (…@users.noreply.github.com)" ;; esac
LOGIN="${EMAIL%@*}"; LOGIN="${LOGIN#*+}"
[ -n "$NAME" ] || NAME="$LOGIN"
[ -n "$TERMS_FILE" ] || TERMS_FILE="${HYGIENE_PRIVATE_TERMS_FILE:-$ROOT/.hygiene-private-terms}"
[ -f "$TERMS_FILE" ] || die "no private terms file at $TERMS_FILE. It lists, one regular expression per line, the names and personal email addresses that must not go public; without it the name check would check nothing. See the publishing runbook."
grep -qvE '^[[:space:]]*(#|$)' "$TERMS_FILE" || die "$TERMS_FILE has no terms"
if [ -e "$OUT" ]; then
  [ -d "$OUT" ] && [ -z "$(ls -A "$OUT")" ] || die "$OUT exists and is not empty"
fi
case "$(cd "$(dirname "$OUT")" 2>/dev/null && pwd)/$(basename "$OUT")" in
  "$ROOT"|"$ROOT"/*) die "--out must be outside this repo" ;;
esac

cd "$ROOT" || exit 2
if [ $FETCH = 1 ]; then git fetch -q origin || die "git fetch origin failed (use --no-fetch to snapshot what is local)"; fi
git rev-parse --verify -q "$REF^{commit}" >/dev/null || die "ref $REF not found"
SRC_SHA=$(git rev-parse "$REF")

# ---- build: the tracked files of the ref, as one commit ----
mkdir -p "$OUT" || die "cannot create $OUT"
OUT="$(cd "$OUT" && pwd)"
git archive "$REF" | tar -x -C "$OUT" || die "git archive failed"
for x in "${EXCLUDE[@]}"; do rm -rf "${OUT:?}/$x"; done
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME="$NAME" GIT_AUTHOR_EMAIL="$EMAIL" GIT_COMMITTER_NAME="$NAME" GIT_COMMITTER_EMAIL="$EMAIL"
SNAP="git -C $(printf '%q' "$OUT")"
$SNAP init -q -b main || die "git init failed"
$SNAP add -A -f || die "git add failed"   # -f: an ignore rule must never drop a file the ref tracks
$SNAP -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -q -m "Bullet Farm" || die "git commit failed"

# ---- check ----
FAILS=0
fail() { echo "FAIL $*" >&2; FAILS=$((FAILS+1)); }
ok() { echo "ok   $*"; }
echo "snapshot of $REF ($SRC_SHA) in $OUT"

n=$($SNAP rev-list --count HEAD)
[ "$n" = 1 ] && ok "one commit" || fail "the snapshot has $n commits, not 1"
ae=$($SNAP log --format='%ae|%ce' | sort -u)
[ "$ae" = "$EMAIL|$EMAIL" ] && ok "author and committer are $EMAIL" || fail "author/committer emails: $ae"
[ -z "$($SNAP remote)" ] && ok "no remote" || fail "the snapshot has a remote"

# The commit must hold exactly the ref's files minus the excluded ones: a file on disk that is not committed would pass
# the checks below and then be missing from the public repo.
WANT=$(git -c core.quotepath=false ls-tree -r --name-only "$REF" | grep -vxF "$(printf '%s\n' "${EXCLUDE[@]}")" | sort)
GOT=$($SNAP -c core.quotepath=false ls-files | sort)
if [ "$WANT" = "$GOT" ]; then ok "the commit holds exactly the files of $REF (minus the excluded ones)"
else fail "the commit differs from the files of $REF (< wanted, > committed):"$'\n'"$(diff <(printf "%s\n" "$WANT") <(printf "%s\n" "$GOT"))"; fi

bad=""
for x in "${EXCLUDE[@]}" docs/notes; do [ ! -e "$OUT/$x" ] || bad="$bad $x"; done
[ -z "$bad" ] && ok "no private records (${EXCLUDE[*]}, docs/notes)" || fail "present in the snapshot:$bad"

RUNNERS=$($SNAP grep -nE '^[[:space:]]*runs-on:' -- .github 2>/dev/null || true)
SELF=$(printf '%s\n' "$RUNNERS" | grep -iE 'self-hosted' | grep -vE "vars\.CI_RUNNER[[:space:]]*\|\|[[:space:]]*'(ubuntu|macos|windows)-" || true)
HOSTED=$(printf '%s\n' "$RUNNERS" | grep -vE "vars\.CI_RUNNER[[:space:]]*\|\|[[:space:]]*'(ubuntu|macos|windows)-[a-z0-9.-]+'|runs-on:[[:space:]]*(ubuntu|macos|windows)-[a-z0-9.-]+[[:space:]]*$" | grep -v '^$' || true)
if [ -n "$SELF" ] || [ -n "$HOSTED" ]; then fail "workflows must run on GitHub-hosted runners (the CI_RUNNER variable stays unset on the public repo):"$'\n'"$SELF$HOSTED"
else ok "workflows run on GitHub-hosted runners when CI_RUNNER is unset"; fi

EMAILS=$($SNAP grep -nIiE '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+' 2>/dev/null \
  | grep -oiE '^[^:]+:[0-9]+:|[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+' | paste -sd' ' - \
  | tr ' ' '\n' | grep '@' | grep -viE 'noreply|@example\.(com|org|net)$|\.(example|invalid|test)$|^git@|@localhost$|@users\.noreply\.github\.com$' | sort -u || true)
[ -z "$EMAILS" ] && ok "no email address besides noreply and example ones" || fail "email addresses in tracked files:"$'\n'"$EMAILS"

TERMS=$(grep -vE '^[[:space:]]*(#|$)' "$TERMS_FILE" | paste -sd'|' -)
HITS=$($SNAP grep -nIiE "$TERMS" 2>/dev/null | cut -c1-160 || true)
[ -z "$HITS" ] && ok "none of the private terms in the files" || fail "private terms in the files:"$'\n'"$HITS"
HITS=$($SNAP log --format='%an %ae %cn %ce%n%B' | grep -iE "$TERMS" || true)
[ -z "$HITS" ] && ok "none of the private terms in the commit" || fail "private terms in the commit"

if (cd "$OUT" && HYGIENE_PRIVATE_TERMS_FILE="$TERMS_FILE" bash scripts/check-hygiene.sh >/dev/null 2>&1); then ok "hygiene check"; else fail "scripts/check-hygiene.sh fails on the snapshot"; fi

if command -v gitleaks >/dev/null 2>&1; then
  if (cd "$OUT" && gitleaks detect --source . --no-banner --redact >/dev/null 2>&1); then ok "gitleaks (files and history)"
  else fail "gitleaks found something (run: gitleaks detect --source $OUT --redact)"; fi
else fail "gitleaks is not installed (brew install gitleaks): the secret scan cannot run"; fi

if [ $SKIP_TESTS = 1 ]; then
  echo "skip hook tests and shell tests (--skip-tests): NOT a full check"
else
  if (cd "$OUT" && env -u FACTORY_STATE_DIR -u FACTORY_REPO uv run python -m unittest discover -s .claude/hooks >/dev/null 2>&1); then ok "hook tests"
  else fail "hook tests fail on the snapshot (run: cd $OUT && uv run python -m unittest discover -s .claude/hooks)"; fi
  SLOG=$(mktemp "${TMPDIR:-/tmp}/snapshot-shell-tests.XXXXXX")
  if (cd "$OUT" && env -u FACTORY_STATE_DIR -u FACTORY_REPO bash scripts/run-shell-tests.sh >"$SLOG" 2>&1); then ok "shell tests"; rm -f "$SLOG"
  else fail "shell tests fail on the snapshot (output in $SLOG)"; fi
fi

if [ $FAILS -gt 0 ]; then echo "build-public-snapshot: $FAILS check(s) failed. $OUT is NOT ready to publish." >&2; exit 1; fi
if [ $SKIP_TESTS = 1 ]; then echo "build-public-snapshot: checks passed, tests skipped: NOT ready to publish."; exit 0; fi
echo "build-public-snapshot: every check passed. Nothing was pushed and no repo was created. Next: the publishing runbook."
