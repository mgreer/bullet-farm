#!/bin/bash
# Two projects through the real driver and the real gate: both have work, one Mac. Checks that they are served
# alternately and never at the same time, that the one that waits is queued with a comment that names whose run it
# is waiting for, that a usage-limit back-off started by one project's run blocks both, and that log lines and run
# logs say which project they belong to. Stub curl/security and a fake claude; throwaway repos; nothing real is touched.
#
#   scripts/test-multi-project.sh
set -uo pipefail
# Hermetic: drop FACTORY_* variables inherited from a running factory (see test-watcher-gate.sh).
for _v in $(compgen -e | grep '^FACTORY_' || true); do unset "$_v"; done

SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
HARBOR="$SCRIPTS/fixtures/harbor/factory.yaml"
T=$(mktemp -d "${TMPDIR:-/tmp}/multi-project-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
T="$(cd "$T" && pwd -P)"
FAILS=0
check() { local desc=$1; shift; if "$@"; then echo "ok   $desc"; else echo "FAIL $desc"; FAILS=$((FAILS + 1)); fi; }
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
. "$SCRIPTS/lib-test-safety.sh"; test_safety_init "$T"   # throwaway HOME, recording osascript on PATH
export FACTORY_OWNER_FILE=/nonexistent/gate-owner   # these tests are not about the gate-owner check; the decoy in HOME must not stop them

# ---- stubs: curl records its arguments and answers; security hands out a fake key; claude logs when it starts and ends, and ends only when the test releases it ----
mkdir "$T/bin"
cat > "$T/bin/curl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$STUB_DIR/curl-args"
case "$*" in
  *issueLabels*) echo '{"data":{"issueLabels":{"nodes":[{"id":"qid"}]}}}' ;;
  *commentCreate*) echo '{"data":{"commentCreate":{"success":true}}}' ;;
  *issueUpdate*) echo '{"data":{"issueUpdate":{"success":true}}}' ;;
  *) echo '{"data":{"issues":{"nodes":[]}}}' ;;
esac
EOF
printf '#!/bin/bash\necho STUBKEY\n' > "$T/bin/security"
chmod +x "$T/bin/curl" "$T/bin/security"
export STUB_DIR="$T" PATH="$T/bin:$PATH"
cat > "$T/fake-claude" <<'EOF'
#!/bin/bash
p=$(printf '%s\n' "$2" | head -n 1)   # the first line of the prompt names the project
echo "start $p $(date +%s)" >> "$RUNS_LOG"
for _ in $(seq 1 600); do [ -e "$RELEASE" ] && break; sleep 0.1; done   # held until the test creates $RELEASE
echo "end $p $(date +%s)" >> "$RUNS_LOG"
exit 0
EOF
chmod +x "$T/fake-claude"
export RELEASE="$T/release" RUNS_LOG="$T/runs.log" CLAUDE_BIN="$T/fake-claude"

# ---- two projects: configs made from the harbor fixture, each with its own repo, issue and prompts ----
mkproj() {  # mkproj <slug> <Name> <TEAM> <lower team>
  local n=$1
  sed -e "s/harborwatch/$n/g" -e "s/HarborWatch/$2/g" -e "s/HBR/$3/g" -e "s#jdoe/hbr-#jdoe/$4-#g" "$HARBOR" > "$T/$n.yaml"
  git init -q --bare -b trunk "$T/$n-origin.git"
  git clone -q "$T/$n-origin.git" "$T/$n-seed" 2>/dev/null
  mkdir -p "$T/$n-seed/ops/prompts"
  for f in sweep upkeep finish; do echo "$n-$f" > "$T/$n-seed/ops/prompts/$f.md"; done
  cp "$SCRIPTS/../factory-models.yaml" "$T/$n-seed/factory-models.yaml"
  echo one > "$T/$n-seed/file.txt"
  git -C "$T/$n-seed" add -A && git -C "$T/$n-seed" commit -qm one && git -C "$T/$n-seed" push -q origin HEAD:trunk
  git clone -q -b trunk "$T/$n-origin.git" "$T/$n" 2>/dev/null
  printf '{"data":{"issues":{"nodes":[{"id":"u-%s","identifier":"%s-1","branchName":"jdoe/%s-1-x","updatedAt":"2026-01-01T00:00:00.000Z","state":{"name":"Approved"},"labels":{"nodes":[]},"inverseRelations":{"nodes":[]}}]}}}\n' "$n" "$3" "$4" > "$T/$n-response.json"
  echo '[]' > "$T/$n-prs.json"
  local up; up=$(printf '%s' "$n" | tr '[:lower:]' '[:upper:]')
  export "${up}_FAKE_RESPONSE=$T/$n-response.json" "${up}_FAKE_PRS=$T/$n-prs.json" "${up}_FAKE_BASE_SHA=base1" "${up}_NOTIFY=0"
}
mkproj alpha Alpha ALP alp
mkproj beta Beta BET bet
cat > "$T/registry.yaml" <<EOF
global:
  log_dir: $T/logs
projects:
  - slug: alpha
    repo: $T/alpha
    config: $T/alpha.yaml
  - slug: beta
    repo: $T/beta
    config: $T/beta.yaml
EOF
G="$T/global"; L="$T/logs"
drive() { FACTORY_REGISTRY="$T/registry.yaml" FACTORY_GLOBAL_DIR="$G" FACTORY_LOG_DIR="$L" "$SCRIPTS/factory-gate.sh" "$@"; }
wait_free() { for _ in $(seq 1 150); do [ -d "$G/watcher.lock" ] || return 0; sleep 0.1; done; return 1; }
wait_started() { for _ in $(seq 1 150); do grep -q "^start $1" "$RUNS_LOG" 2>/dev/null && return 0; sleep 0.1; done; return 1; }
starts() { grep '^start' "$RUNS_LOG" | awk '{print $2}' | tr '\n' ' '; }
at() { grep "^$1 $2 " "$RUNS_LOG" | tail -n 1 | awk '{print $3}'; }   # at <start|end> <prompt>: epoch seconds

# ---- tick 1: both have work; the first project (no cursor yet) gets the Mac, the other waits ----
drive
wait_started alpha-sweep || echo "(run not started)"
check "tick 1: the first project in the registry starts a run" bash -c "grep -q '^start alpha-sweep' '$RUNS_LOG'"
check "tick 1: the other project does not start one while the lock is held" bash -c "! grep -q 'beta-sweep' '$RUNS_LOG'"
check "tick 1: its issue is queued, with the label and a comment naming the holder" bash -c "grep 'u-beta' '$T/curl-args' | grep -q 'busy with alpha ALP-1'"
check "tick 1: the comment is on the waiting project's issue only" bash -c "! grep 'u-alpha' '$T/curl-args' | grep -q 'busy with'"
check "tick 1: the lock is shared, in the global dir" bash -c "jq -e '.project == \"alpha\"' '$G/watcher.lock/meta' >/dev/null"
check "tick 1: each project has its own state dir" bash -c "[ -f '$G/projects/alpha/last-launch' ] && [ ! -e '$G/projects/beta/last-launch' ]"
touch "$RELEASE"   # the stubbed run may end now
wait_free || echo "(lock not released)"
check "after the run the cursor is on the other project" [ "$(cat "$G/next-project" 2>/dev/null)" = beta ]

# ---- tick 2: the cursor decides: the other project is served, the first one waits ----
: > "$T/curl-args"
rm -f "$RELEASE"
drive
wait_started beta-sweep || echo "(run not started)"
touch "$RELEASE"
wait_free || echo "(lock not released)"
check "tick 2: the second project is served now" [ "$(starts)" = "alpha-sweep beta-sweep " ]
check "tick 2: the first project waits and is told who holds the Mac" bash -c "grep 'u-alpha' '$T/curl-args' | grep -q 'busy with beta BET-1'"
check "never at the same time: the second run starts after the first ended" bash -c "[ \"$(at start beta-sweep)\" -ge \"$(at end alpha-sweep)\" ]"
check "after the second run the cursor is back on the first project" [ "$(cat "$G/next-project" 2>/dev/null)" = alpha ]

# ---- log lines and run logs say whose they are ----
check "gate.log: lines carry the project" bash -c "grep -q '\\[alpha\\] starting watcher run for: ALP-1' '$L/gate.log' && grep -q '\\[beta\\] starting watcher run for: BET-1' '$L/gate.log'"
check "gate.log: the waiting project's lines say so" bash -c "grep -q '\\[beta\\] BET-1: queued (held)' '$L/gate.log'"
check "run logs are per project" bash -c "ls '$L'/run-*-alpha.log '$L'/run-*-beta.log >/dev/null 2>&1"

# ---- a usage limit hit by one project's run blocks both ----
printf '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":%s}}\n{"type":"result","is_error":true,"api_error_status":429,"result":"You have reached your usage limit"}\nexit 1\n' "$(( $(date -u +%s) + 7200 ))" > "$L/run-20991231-235959-alpha.log"
: > "$T/curl-args"; : > "$RUNS_LOG"
drive
check "back-off: it is read from the project's run log and kept in the shared dir" [ -s "$G/backoff-until" ]
check "back-off: no per-project copy" bash -c "[ ! -e '$G/projects/alpha/backoff-until' ] && [ ! -e '$G/projects/beta/backoff-until' ]"
check "back-off: neither project starts a run" [ ! -s "$RUNS_LOG" ]
check "back-off: the first project's waiting issue is queued" bash -c "grep 'u-alpha' '$T/curl-args' | grep -q 'backing off'"
check "back-off: so is the other project's" bash -c "grep 'u-beta' '$T/curl-args' | grep -q 'backing off'"
check "back-off: logged once, for the project that saw it" [ "$(grep -c 'usage limit hit' "$L/gate.log")" = 1 ]

test_safety_check
echo
if [ $FAILS = 0 ]; then echo "all passed"; else echo "$FAILS failed"; exit 1; fi
