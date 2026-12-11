#!/bin/bash
# Tests for build-public-snapshot.sh against a tiny throwaway repo: the snapshot is one commit with the noreply author,
# the private paths are left out, every check can fail on its own, and nothing is pushed. gitleaks is a stub; the hook
# and shell tests are skipped (--skip-tests), which is the only way this test runs the script.
#
#   scripts/test-build-public-snapshot.sh
set -uo pipefail
SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPTS/lib-test-safety.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/snapshot-test.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
test_safety_init "$TMP"
for v in $(env | grep -oE '^FACTORY_[A-Z_]+') HYGIENE_PRIVATE_TERMS_FILE; do unset "$v"; done
FAILS=0
check() { local d=$1; shift; if "$@"; then echo "ok   $d"; else echo "FAIL $d"; FAILS=$((FAILS+1)); fi; }
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
EMAIL="1234+octo@users.noreply.github.com"
OLD=(-c user.name=Old -c user.email=old.person@example.net)

REAL_GITLEAKS=$(command -v gitleaks || true)

# stub gitleaks: records its call; fails when STUB_LEAK=1
mkdir -p "$TMP/bin"
printf '#!/bin/bash\necho "gitleaks $*" >> "%s/leaks.calls"\nexit "${STUB_LEAK:-0}"\n' "$TMP" > "$TMP/bin/gitleaks"; chmod +x "$TMP/bin/gitleaks"
export PATH="$TMP/bin:$PATH"

SRC="$TMP/src"
mkdir -p "$SRC/scripts" "$SRC/docs/factory" "$SRC/.github/workflows"
cp "$SCRIPTS/build-public-snapshot.sh" "$SCRIPTS/check-hygiene.sh" "$SRC/scripts/"
echo "readme" > "$SRC/README.md"
printf "MIT License\n" > "$SRC/LICENSE"
echo "runbook" > "$SRC/docs/factory/publishing-runbook.md"
printf 'jobs:\n  a:\n    runs-on: ${{ vars.CI_RUNNER || '"'ubuntu-latest'"' }}\n  b:\n    runs-on: macos-latest\n' > "$SRC/.github/workflows/ci.yml"
# a tracked file that an ignore rule matches (like a fixture's factory.yaml under a "factory.yaml" line)
printf 'factory.yaml\n' > "$SRC/.gitignore"
mkdir -p "$SRC/fixtures/p"; echo "fixture" > "$SRC/fixtures/p/factory.yaml"
git -C "$SRC" init -q -b main
git -C "$SRC" add -A -f
git -C "$SRC" "${OLD[@]}" commit -q -m first
echo more >> "$SRC/README.md"
git -C "$SRC" "${OLD[@]}" commit -q -am second
DOM=home.test; TLD=org
printf '# private\nformername\nold\\.person@home\\.test\n' > "$TMP/terms"

snap() { local out=$1; shift; "$SRC/scripts/build-public-snapshot.sh" --out "$out" --author-email "$EMAIL" --ref main --no-fetch --private-terms "$TMP/terms" --skip-tests "$@"; }

snap "$TMP/o1" > "$TMP/o1.log" 2>&1; RC=$?
check "a clean tree passes" [ $RC = 0 ]
check "the snapshot has one commit" [ "$(git -C "$TMP/o1" rev-list --count HEAD)" = 1 ]
check "author and committer are the noreply address" [ "$(git -C "$TMP/o1" log --format='%ae %ce')" = "$EMAIL $EMAIL" ]
check "the author name is the login" [ "$(git -C "$TMP/o1" log --format=%an)" = octo ]
check "the runbook is left out" [ ! -e "$TMP/o1/docs/factory/publishing-runbook.md" ]
check "the other files are there" [ -f "$TMP/o1/README.md" ]
check "a tracked file that .gitignore matches is in the commit" bash -c "git -C '$TMP/o1' ls-files | grep -qx 'fixtures/p/factory.yaml'"
check "the commit holds exactly the files of the ref" grep -q "the commit holds exactly the files" "$TMP/o1.log"
check "LICENSE is carried over" grep -q "^MIT License" "$TMP/o1/LICENSE"
check "no remote, nothing pushed" [ -z "$(git -C "$TMP/o1" remote)" ]
check "gitleaks ran" grep -q "gitleaks detect" "$TMP/leaks.calls"
check "the output says the tests were skipped" grep -q "NOT ready to publish" "$TMP/o1.log"

# argument and precondition failures
S="$SRC/scripts/build-public-snapshot.sh"
check "an author address that is not a noreply one is refused" bash -c "! '$S' --out '$TMP/x1' --author-email me@$DOM --ref main --no-fetch --private-terms '$TMP/terms' --skip-tests >/dev/null 2>&1"
check "a missing private terms file is refused" bash -c "! '$S' --out '$TMP/x2' --author-email '$EMAIL' --ref main --no-fetch --private-terms '$TMP/none' --skip-tests >/dev/null 2>&1"
check "a non-empty output folder is refused" bash -c "! '$S' --out '$TMP/o1' --author-email '$EMAIL' --ref main --no-fetch --private-terms '$TMP/terms' --skip-tests >/dev/null 2>&1"
check "an output folder inside the repo is refused" bash -c "! '$S' --out '$SRC/inside' --author-email '$EMAIL' --ref main --no-fetch --private-terms '$TMP/terms' --skip-tests >/dev/null 2>&1"

# each check fails on its own problem
fails_with() {  # fails_with <desc> <file> <content> <pattern in output>
  local d=$1 f=$2 c=$3 pat=$4
  mkdir -p "$(dirname "$SRC/$f")"; printf '%s\n' "$c" > "$SRC/$f"
  git -C "$SRC" add -A; git -C "$SRC" "${OLD[@]}" commit -q -m bad
  rm -rf "$TMP/bad"; snap "$TMP/bad" > "$TMP/bad.log" 2>&1; local rc=$?
  check "$d: exit 1" [ $rc = 1 ]
  check "$d: reported" grep -q "$pat" "$TMP/bad.log"
  git -C "$SRC" reset -q --hard HEAD~1
}
fails_with "a private term" notes.md "written by FormerName" "private terms in the files"
fails_with "a personal email from the private list" notes.md "write to old.person@$DOM" "private terms in the files"
fails_with "an email not in the private list" notes.md "write to someone@somewhere.$TLD" "email addresses in tracked files"
fails_with "a session note" docs/notes/Sessions/a.md "x" "present in the snapshot"
fails_with "a self-hosted runner" .github/workflows/x.yml "    runs-on: self-hosted" "GitHub-hosted"
fails_with "a pinned custom runner label" .github/workflows/x.yml "    runs-on: my-mac" "GitHub-hosted"
fails_with "a project term in the hygiene check" notes.md "see /Users""/someone/x" "check-hygiene"
STUB_LEAK=1 snap "$TMP/leak" > "$TMP/leak.log" 2>&1; RC=$?
check "a gitleaks finding fails" [ $RC = 1 ]
check "a gitleaks finding is reported" grep -q "gitleaks found" "$TMP/leak.log"
rm "$TMP/bin/gitleaks"
if ! command -v gitleaks >/dev/null 2>&1; then
  snap "$TMP/nol" > "$TMP/nol.log" 2>&1; RC=$?
  check "a missing gitleaks fails" [ $RC = 1 ]
fi
check "the source repo has no remote either" [ -z "$(git -C "$SRC" remote)" ]

# the real gitleaks with the repo config: the RFC 6455 sample key passes, any other key-like value is still reported
if [ -n "$REAL_GITLEAKS" ]; then
  GL="$TMP/gl"; mkdir -p "$GL"; cp "$SCRIPTS/../.gitleaks.toml" "$GL/"
  SAMPLE="dGhlIHNhbXBsZSBub25"; SAMPLE="${SAMPLE}jZQ=="
  printf 'Sec-WebSocket-Key: %s\n' "$SAMPLE" > "$GL/ok.txt"
  check "gitleaks allows the sample WebSocket key" "$REAL_GITLEAKS" detect --source "$GL" --no-git --no-banner --redact
  OTHER="q7Zk3Vx9"; OTHER="${OTHER}Lm2Pw8Rt5Yb1Nc4Hd6Fg0JsAe"
  printf 'api_key = "%s"\n' "$OTHER" > "$GL/bad.txt"
  check "gitleaks still reports a different key" bash -c '! "$0" detect --source "$1" --no-git --no-banner --redact >/dev/null 2>&1' "$REAL_GITLEAKS" "$GL"
else
  echo "skip gitleaks config cases (gitleaks is not installed)"
fi

test_safety_check
exit $((FAILS > 0))
