#!/bin/bash
# Tests that nothing Acme-specific is left in the scripts: the gate, the board, linear-write,
# the sync and install scripts are run against a second fixture project (scripts/fixtures/harbor/factory.yaml)
# with a different team key, branch prefix, status and label names, owner and state dir.
# Throwaway repos, stub curl/security and a fake claude; never touches the real checkout, Keychain or Linear.
#
#   scripts/test-fixture-project.sh
set -uo pipefail
# Hermetic: a run launched by the watcher inherits FACTORY_STATE_DIR / FACTORY_LOG_DIR / FACTORY_REPO from launchd,
# and the gate lets those override the test's own paths. Drop them so the test never touches the live state.
for _v in $(compgen -e | grep '^FACTORY_' || true); do unset "$_v"; done
# A real ~/.factory/gate-owner must not stop the gate under test. Set after the unset above, which would drop it.
export FACTORY_OWNER_FILE=/nonexistent/gate-owner

SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
FIX="$SCRIPTS/fixtures/harbor/factory.yaml"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/fixture-project-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
TMP="$(cd "$TMP" && pwd -P)"
FAILS=0
. "$SCRIPTS/lib-test-safety.sh"; test_safety_init "$TMP"   # throwaway HOME, recording osascript on PATH
check() {  # check <description> <command...>
  local desc=$1; shift
  if "$@"; then echo "ok   $desc"; else echo "FAIL $desc"; FAILS=$((FAILS + 1)); fi
}
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export FACTORY_CONFIG="$FIX"

# ---- stubs: curl records its arguments and answers $TMP/answer.json; security records the service asked for ----
mkdir "$TMP/bin"
cat > "$TMP/bin/curl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$STUB_DIR/curl-args"
cat >> "$STUB_DIR/curl-stdin"
case "$*" in
  *"issue(id:"*) echo '{"data":{"issue":{"id":"uuid-issue","team":{"id":"uuid-team"}}}}' ;;
  *commentCreate*) echo '{"data":{"commentCreate":{"success":true}}}' ;;
  *) cat "$STUB_DIR/answer.json" ;;
esac
EOF
cat > "$TMP/bin/security" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$STUB_DIR/security-args"
echo STUBKEY
EOF
chmod +x "$TMP/bin/curl" "$TMP/bin/security"
export STUB_DIR="$TMP" PATH="$TMP/bin:$PATH"
echo '{"data":{"issues":{"nodes":[],"pageInfo":{"hasNextPage":false}},"queued":{"nodes":[]},"agl":{"nodes":[]},"latest":{"nodes":[]}}}' > "$TMP/answer.json"

# ---- the gate ----
git init -q --bare -b trunk "$TMP/origin.git"
git clone -q "$TMP/origin.git" "$TMP/seed" 2>/dev/null
mkdir -p "$TMP/seed/ops/prompts"
echo harbor-sweep-prompt > "$TMP/seed/ops/prompts/sweep.md"
echo harbor-upkeep-prompt > "$TMP/seed/ops/prompts/upkeep.md"
echo harbor-finish-prompt > "$TMP/seed/ops/prompts/finish.md"
cp "$SCRIPTS/../factory-models.yaml" "$TMP/seed/factory-models.yaml"
echo one > "$TMP/seed/file.txt"
git -C "$TMP/seed" add -A && git -C "$TMP/seed" commit -qm one && git -C "$TMP/seed" push -q origin HEAD:trunk
git clone -q -b trunk "$TMP/origin.git" "$TMP/checkout" 2>/dev/null
cat > "$TMP/fake-claude" <<'FAKE'
#!/bin/bash
printf '%s' "$2" > "$FAKE_CLAUDE_OUT"
exit 0
FAKE
chmod +x "$TMP/fake-claude"

cat > "$TMP/response.json" <<'EOF'
{"data":{"issues":{"nodes":[{"id":"u1","identifier":"HBR-1","branchName":"jdoe/hbr-1-x","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"Approved"},"labels":{"nodes":[]},"inverseRelations":{"nodes":[]}},{"id":"u2","identifier":"HBR-2","branchName":"jdoe/hbr-2-y","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"Approved"},"labels":{"nodes":[{"id":"l1","name":"human-only"}]},"inverseRelations":{"nodes":[]}},{"id":"u3","identifier":"HBR-3","branchName":"jdoe/hbr-3-z","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"Ready to implement"},"labels":{"nodes":[]},"inverseRelations":{"nodes":[]}}]}}}
EOF
echo '[]' > "$TMP/prs-none.json"
export FAKE_CLAUDE_OUT="$TMP/claude-prompt"
gate() {  # gate <name> [args]: run the gate for the fixture project; its own state and log dirs
  local d="$TMP/$1"; shift
  HARBORWATCH_REPO="$TMP/checkout" HARBORWATCH_STATE_DIR="$d/state" HARBORWATCH_LOG_DIR="$d/logs" CLAUDE_BIN="$TMP/fake-claude" \
    HARBORWATCH_FAKE_RESPONSE="${RESP-$TMP/response.json}" HARBORWATCH_FAKE_PRS="${PRS:-$TMP/prs-none.json}" HARBORWATCH_FAKE_BASE_SHA=base1 \
    HARBORWATCH_NOTIFY=0 "$SCRIPTS/watcher-gate.sh" "$@"
  for _ in $(seq 1 50); do [ -d "$d/state/watcher.lock" ] || break; sleep 0.1; done
}
logged() { grep -q -- "$1" "$TMP/$2/logs/gate.log"; }

gate g1
check "gate: picks the issue in the fixture's 'Approved' status (and no other)" logged "starting watcher run for: HBR-1 " g1
check "gate: skips 'human-only' and a status the fixture does not know" bash -c "! grep -q 'HBR-2\\|HBR-3' '$TMP/g1/logs/gate.log'"
check "gate: loaded the fixture project" logged "config: loaded project harborwatch" g1
check "gate: the run gets the fixture's prompt file" grep -q harbor-sweep-prompt "$TMP/claude-prompt"
check "gate: state and logs in the fixture's dirs" [ -f "$TMP/g1/state/last-launch" ]

# ---- the same project through the multi-project driver: the real driver starting the real gate, one registry entry ----
mkdir -p "$TMP/gd1"
cat > "$TMP/registry.yaml" <<EOF
global:
  log_dir: $TMP/gd1/logs
projects:
  - slug: harborwatch
    repo: $TMP/checkout
    config: $FIX
    state_dir: $TMP/gd1/state
EOF
HARBORWATCH_FAKE_RESPONSE="$TMP/response.json" HARBORWATCH_FAKE_PRS="$TMP/prs-none.json" HARBORWATCH_FAKE_BASE_SHA=base1 HARBORWATCH_NOTIFY=0 \
  CLAUDE_BIN="$TMP/fake-claude" FACTORY_REGISTRY="$TMP/registry.yaml" FACTORY_GLOBAL_DIR="$TMP/gd1/global" FACTORY_LOG_DIR="$TMP/gd1/logs" "$SCRIPTS/factory-gate.sh"
for _ in $(seq 1 50); do [ -d "$TMP/gd1/global/watcher.lock" ] || break; sleep 0.1; done
check "driver: the real gate starts the run for the registered project" grep -q "starting watcher run for: HBR-1 " "$TMP/gd1/logs/gate.log"
check "driver: it loaded the project's config" grep -q "config: loaded project harborwatch" "$TMP/gd1/logs/gate.log"
check "driver: per-project state is in the registry's state_dir" [ -f "$TMP/gd1/state/last-launch" ]
check "driver: the lock and status are in the global dir, not the state dir" bash -c "[ -f '$TMP/gd1/global/watcher-status.json' ] && [ ! -e '$TMP/gd1/state/watcher.lock' ] && [ ! -e '$TMP/gd1/state/watcher-status.json' ]"
check "driver: the launch moved the cursor (to the only project)" [ "$(cat "$TMP/gd1/global/next-project" 2>/dev/null)" = harborwatch ]
check "driver: the launched marker was consumed" [ ! -e "$TMP/gd1/global/launched" ]

# The request the gate sends names the fixture's team, statuses and labels (stub curl, no fake response).
rm -f "$TMP/curl-args" "$TMP/security-args"
RESP="" gate g2 >/dev/null 2>&1
check "gate: the query filters on team HBR" grep -q 'HBR' "$TMP/curl-args"
check "gate: the query names the fixture's statuses and labels and page size" bash -c "grep -q 'Approved' '$TMP/curl-args' && grep -q 'Doing' '$TMP/curl-args' && grep -q 'waiting' '$TMP/curl-args' && grep -q 'who:' '$TMP/curl-args' && grep -q 'first: 25' '$TMP/curl-args'"
check "gate: the query holds nothing Acme-specific" bash -c "! grep -qE 'ACM|Ready to implement|In Progress|In Review|needs-human|watcher' '$TMP/curl-args'"
check "gate: Keychain service comes from the slug" grep -q 'harborwatch-linear' "$TMP/security-args"

# PR upkeep uses the fixture's branch prefix.
cat > "$TMP/prs.json" <<'EOF'
[{"number":3,"headRefName":"jdoe/hbr-3-z","headRefOid":"aaa","isDraft":false,"mergeStateStatus":"BEHIND","statusCheckRollup":[]},
 {"number":9,"headRefName":"dev/acm-9-q","headRefOid":"bbb","isDraft":false,"mergeStateStatus":"BEHIND","statusCheckRollup":[]}]
EOF
echo '{"data":{"issues":{"nodes":[]}}}' > "$TMP/response-empty.json"
RESP="$TMP/response-empty.json" PRS="$TMP/prs.json" gate g3
check "gate: upkeep starts for the PR on the fixture's branch prefix" logged "PR upkeep run for: #3 " g3
check "gate: upkeep ignores a PR on another prefix" bash -c "! grep -q '#9' '$TMP/g3/logs/gate.log'"
check "gate: upkeep run gets the fixture's prompt" grep -q harbor-upkeep-prompt "$TMP/claude-prompt"

# ---- the board ----
mkdir "$TMP/bstate"
cat > "$TMP/answer.json" <<'EOF'
{"data":{"issues":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[
{"identifier":"HBR-10","title":"Ten","url":"https://x/HBR-10","completedAt":null,"state":{"name":"Approved"},"project":{"name":"Dock"},"labels":{"nodes":[]},"attachments":{"nodes":[]},"comments":{"nodes":[]}},
{"identifier":"HBR-2","title":"Two","url":"https://x/HBR-2","completedAt":null,"state":{"name":"Approved"},"project":{"name":"Dock"},"labels":{"nodes":[]},"attachments":{"nodes":[]},"comments":{"nodes":[]}},
{"identifier":"HBR-4","title":"Four","url":"https://x/HBR-4","completedAt":null,"state":{"name":"Blocked"},"project":{"name":"Dock"},"labels":{"nodes":[]},"attachments":{"nodes":[]},"comments":{"nodes":[{"body":"[bot] stuck here","url":"https://x/c","createdAt":"2026-10-01T00:00:00Z"}]}},
{"identifier":"HBR-5","title":"Five","url":"https://x/HBR-5","completedAt":null,"state":{"name":"Review"},"project":{"name":"Dock"},"labels":{"nodes":[{"name":"who:reviewer"}]},"attachments":{"nodes":[]},"comments":{"nodes":[]}},
{"identifier":"HBR-6","title":"Six","url":"https://x/HBR-6","completedAt":"2026-10-25T00:00:00.000Z","state":{"name":"Shipped"},"project":{"name":"Dock"},"labels":{"nodes":[]},"attachments":{"nodes":[]},"comments":{"nodes":[]}},
{"identifier":"HBR-7","title":"Seven","url":"https://x/HBR-7","completedAt":"2026-10-20T00:00:00.000Z","state":{"name":"Shipped"},"project":{"name":"Dock"},"labels":{"nodes":[]},"attachments":{"nodes":[]},"comments":{"nodes":[]}}
]}}}
EOF
echo 2026-10-25T10:00:00.000Z > "$TMP/bstate/linear-changed"
rm -f "$TMP/curl-args" "$TMP/security-args"
HARBORWATCH_STATE_DIR="$TMP/bstate" "$SCRIPTS/sync-board.sh" > "$TMP/board-out" 2>&1
check "board: the issue cache is written under the configured state dir, with the fixture's issues" bash -c "[ \"\$(jq -r '[.[].identifier] | length' '$TMP/bstate/board-all.json')\" -ge 5 ] && jq -e 'map(.state.name) | index(\"Approved\")' '$TMP/bstate/board-all.json' >/dev/null"
check "board: no board note is written" bash -c "[ -z \"\$(find '$TMP/bstate' -name '*.md')\" ]"
check "board: asks the configured API and Keychain service" bash -c "grep -q 'tracker.example.test' '$TMP/curl-args' && grep -q 'harborwatch-linear' '$TMP/security-args' && grep -q 'HBR' '$TMP/curl-args'"

# ---- linear-write ----
rm -f "$TMP/curl-args" "$TMP/security-args"
W="$SCRIPTS/linear-write.sh"
"$W" comment HBR-2 "[bot] hello" >/dev/null 2>&1; rc=$?
check "linear-write: accepts the fixture's issue keys" [ $rc -eq 0 ]
check "linear-write: Keychain service and API URL from the config" bash -c "grep -q 'harborwatch-linear-app' '$TMP/security-args' && grep -q 'tracker.example.test' '$TMP/curl-args'"
"$W" comment ACM-2 "x" >/dev/null 2>&1; rc=$?
check "linear-write: rejects Acme's issue keys" [ $rc -eq 2 ]
OUT=$("$W" set-state HBR-2 "Approved" 2>&1); rc=$?
check "linear-write: refuses the fixture's 'ready to implement' status, naming its owner" bash -c "[ $rc -eq 2 ] && printf '%s' '$OUT' | grep -q \"only Jane does\" && printf '%s' '$OUT' | grep -q 'RULES.md rule 11'"
"$W" set-state HBR-2 "Ready to implement" >/dev/null 2>&1; rc=$?
check "linear-write: the old status name is no longer special" [ $rc -ne 2 ]

OUT=$("$SCRIPTS/install-board-sync.sh" --render)
check "install-board-sync: label, state dir and interval from the config" bash -c "printf '%s' '$OUT' | grep -q '<string>test.harbor.board-sync</string>' && printf '%s' '$OUT' | grep -q '$HOME/.harbor/state/sync-board.sh' && printf '%s' '$OUT' | grep -q '<integer>45</integer>' && printf '%s' '$OUT' | grep -q '$HOME/.harbor/logs/board-sync.log'"
check "install-board-sync: env prefix for the board job is the upper-cased slug" bash -c "printf '%s' '$OUT' | grep -A1 FACTORY_ENV_PREFIX | grep -q HARBORWATCH"

# ---- the scripts hold no project-specific value ----
LEFT=$(grep -nE 'ACM-|[Aa]cme|/Users/example' "$SCRIPTS"/*.sh | grep -vE '/(test-|check-hygiene|lib-[a-z-]+-test\.sh:)' |grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)
check "scripts/*.sh (not tests, not comments) name no Acme value" [ -z "$LEFT" ]
[ -z "$LEFT" ] || printf '%s\n' "$LEFT"

test_safety_check
exit $((FAILS > 0))
