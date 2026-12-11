#!/bin/bash
# Tests for factory-gate.sh, the multi-project driver. watcher-gate.sh is replaced by a stub that records the
# environment and arguments it was started with and, when told to, leaves the `launched` marker a real worker leaves
# when it starts a run. Nothing real is touched: throwaway directories only.
#
#   scripts/test-factory-gate.sh
set -uo pipefail
# Hermetic: drop FACTORY_* variables inherited from a running factory (see test-watcher-gate.sh).
for _v in $(compgen -e | grep '^FACTORY_' || true); do unset "$_v"; done

SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
T=$(mktemp -d "${TMPDIR:-/tmp}/factory-gate-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
T="$(cd "$T" && pwd -P)"
FAILS=0
check() { local desc=$1; shift; if "$@"; then echo "ok   $desc"; else echo "FAIL $desc"; FAILS=$((FAILS + 1)); fi; }

. "$SCRIPTS/lib-test-safety.sh"; test_safety_init "$T"   # throwaway HOME, recording osascript on PATH
export FACTORY_OWNER_FILE=/nonexistent/gate-owner   # these tests are not about the gate-owner check; the decoy in HOME must not stop them
# With a registry the gate logs to ~/Library/Logs/bullet-farm-watcher unless global.log_dir says otherwise; the tests' HOME is
# a throwaway one, so that default is a directory they can read. Without a registry the caller's FACTORY_LOG_DIR is used.
H="$T/factory"; LOGS="$HOME/Library/Logs/bullet-farm-watcher"; CALLS="$T/calls"
mkdir -p "$H" "$LOGS" "$T/a" "$T/b" "$T/my-proj"
cp "$SCRIPTS/factory-gate.sh" "$H/factory-gate.sh"
cat > "$H/watcher-gate.sh" <<'STUB'
#!/bin/bash
# stub worker: one line per start; leaves the launched marker when the project's directory name is in $T/launch
echo "repo=${FACTORY_REPO:-} state=${FACTORY_STATE_DIR:-} global=${FACTORY_GLOBAL_DIR:-} log=${FACTORY_LOG_DIR:-} prefix=${FACTORY_ENV_PREFIX:-} cfg=${FACTORY_CONFIG:-} args=$*" >> "$STUB_CALLS"
if [ -n "${FACTORY_REPO:-}" ] && grep -qx "$(basename "$FACTORY_REPO")" "$STUB_LAUNCH" 2>/dev/null; then echo "$(basename "$FACTORY_REPO")" > "$FACTORY_GLOBAL_DIR/launched"; fi
exit 0
STUB
export STUB_CALLS="$CALLS" STUB_LAUNCH="$T/launch"

tick() { FACTORY_LOG_DIR="$LOGS" FACTORY_STATE_DIR="$H" /bin/bash "$H/factory-gate.sh" "$@"; }
reset() { : > "$CALLS"; : > "$T/launch"; rm -f "$H/next-project" "$H/launched" "$H/registry-problem-seen" "$H/projects.yaml" "$LOGS/gate.log"; }
order() { sed -E 's|.*repo=[^ ]*/([^/ ]+) state=.*|\1|' "$CALLS" | tr '\n' ' '; }
calls_n() { wc -l < "$CALLS" | tr -d ' '; }
two_projects() { cat > "$H/projects.yaml" <<EOF
projects:
  - slug: a
    repo: $T/a
  - slug: b
    repo: $T/b
EOF
}

# ---- no registry: nothing starts, the reason is logged once
reset
tick; tick
check "no registry: no worker runs" [ "$(calls_n)" = 0 ]
check "no registry: the reason is logged" grep -q 'registry: no registry at .*; starting nothing' "$LOGS/gate.log"
check "no registry: ...once" [ "$(grep -c 'no registry at' "$LOGS/gate.log")" = 1 ]
check "no registry: nothing written to the factory dir but the problem marker" [ ! -e "$H/next-project" ]

# ---- two projects: both run, in registry order, cursor untouched while nobody launches
reset; two_projects
tick
check "registry: every project's worker runs, in order" [ "$(order)" = "a b " ]
check "registry: no launch, no cursor" [ ! -e "$H/next-project" ]
check "registry: the worker gets the project's repo" grep -q "repo=$T/a " "$CALLS"
check "registry: default state dir is projects/<slug>" grep -q "state=$H/projects/a " "$CALLS"
check "registry: the global dir is the factory dir" grep -q "global=$H " "$CALLS"
check "registry: the shared log dir is passed on" grep -q "log=$LOGS " "$CALLS"
check "registry: env prefix is the upper-cased slug" grep -q 'prefix=A ' "$CALLS"
check "registry: no config unless given" grep -q 'cfg= ' "$CALLS"

# ---- logs: the default, the override, and the environment ignored in registry mode
reset; two_projects
FACTORY_LOG_DIR="$T/from-env" tick
check "registry: logs default to ~/Library/Logs/bullet-farm-watcher" grep -q "log=$HOME/Library/Logs/bullet-farm-watcher " "$CALLS"
check "registry: a FACTORY_LOG_DIR from the environment (the installer's, from one project's config) is not used" bash -c "! grep -q 'log=$T/from-env ' '$CALLS'"
reset
cat > "$H/projects.yaml" <<EOF
global:
  log_dir: ~/elsewhere/gate-logs
projects:
  - slug: a
    repo: $T/a
EOF
tick
check "global.log_dir overrides the default, ~ expanded" grep -q "log=$HOME/elsewhere/gate-logs " "$CALLS"
reset
cat > "$H/projects.yaml" <<EOF
global:
  log_dir: ~/elsewhere/gate-logs
projects:
  - slug: gone
    repo: $T/does-not-exist
EOF
tick
check "the driver's own log lines go to the same directory" grep -q 'registry: gone: repo .* not found' "$HOME/elsewhere/gate-logs/gate.log"
check "...and nothing is written to the default one" [ ! -e "$LOGS/gate.log" ]
reset; cat > "$H/projects.yaml" <<EOF
global:
  log_dir: [not, a, string]
projects:
  - slug: a
    repo: $T/a
EOF
tick
check "a log_dir that is not a string is ignored: the default is used" grep -q "log=$LOGS " "$CALLS"

# ---- the cursor: the project that starts a run is followed by the next one
reset; two_projects; echo a > "$T/launch"
tick
check "a launches: the cursor moves to b" [ "$(cat "$H/next-project")" = b ]
check "the launched marker is consumed" [ ! -e "$H/launched" ]
: > "$CALLS"; : > "$T/launch"
tick
check "next tick starts at the cursor" [ "$(order)" = "b a " ]
echo b > "$T/launch"; : > "$CALLS"
tick
check "b launches: the cursor wraps to a" [ "$(cat "$H/next-project")" = a ]
check "a launch by the first project served leaves the others still visited" [ "$(order)" = "b a " ]

# ---- an unknown cursor starts at the first project
echo gone > "$H/next-project"; : > "$CALLS"; : > "$T/launch"
tick
check "unknown cursor: start at the first project" [ "$(order)" = "a b " ]

# ---- per-project config, state dir, slug with a dash; a caller's FACTORY_CONFIG never leaks into a project
reset
cat > "$H/projects.yaml" <<EOF
projects:
  - slug: my-proj
    repo: $T/my-proj
    config: $T/my-proj/custom.yaml
    state_dir: $T/mystate
  - slug: a
    repo: $T/a
EOF
FACTORY_CONFIG=/leaked tick
check "explicit config is passed" grep -q "repo=$T/my-proj .*cfg=$T/my-proj/custom.yaml " "$CALLS"
check "explicit state_dir is used" grep -q "repo=$T/my-proj state=$T/mystate " "$CALLS"
check "a dash in the slug becomes an underscore in the prefix" grep -q 'prefix=MY_PROJ ' "$CALLS"
check "a caller's FACTORY_CONFIG does not reach a project without its own" grep -q "repo=$T/a .*cfg= " "$CALLS"

# ---- ~ in the registry is expanded
reset
cat > "$H/projects.yaml" <<'EOF'
projects:
  - slug: a
    repo: ~/no-such-dir-factory-gate-test
EOF
tick
check "a missing repo is skipped, not run" [ "$(calls_n)" = 0 ]
check "...and logged" grep -q 'registry: a: repo .*/no-such-dir-factory-gate-test not found; skipped' "$LOGS/gate.log"

# ---- a broken registry starts nothing, logs once, recovers
reset
cat > "$H/projects.yaml" <<EOF
projects:
  - slug: a
    repo: $T/a
  - slug: a
    repo: $T/b
EOF
tick; tick
check "duplicate slugs: no worker runs" [ "$(calls_n)" = 0 ]
check "...and the problem is logged once" [ "$(grep -c 'project slugs must be unique' "$LOGS/gate.log")" = 1 ]
two_projects; : > "$CALLS"
tick
check "fixed registry: logged as ok again" grep -q 'registry: ok again' "$LOGS/gate.log"
check "fixed registry: the projects run" [ "$(order)" = "a b " ]
printf 'projects: [\n' > "$H/projects.yaml"; : > "$CALLS"
tick
check "invalid YAML: no worker runs" [ "$(calls_n)" = 0 ]
printf 'projects: []\n' > "$H/projects.yaml"; : > "$CALLS"
tick
check "empty project list: no worker runs" [ "$(calls_n)" = 0 ]

# ---- dry run labels each project
reset; two_projects
out=$(tick --dry-run)
check "dry run: each project is announced" bash -c "grep -qx '== a ==' <<< '$out' && grep -qx '== b ==' <<< '$out'"
check "dry run: the worker gets --dry-run" grep -q 'args=--dry-run' "$CALLS"
check "dry run never moves the cursor" [ ! -e "$H/next-project" ]

# ---- migration of today's per-project files
mk_old_state() {
  reset; two_projects
  echo "$T/a" > "$H/factory-repo"
  rm -rf "$H/projects" "$H/render" "$H/out"
  mkdir -p "$H/render/x" "$H/out"
  echo L > "$H/last-launch"; echo F > "$H/finish-state"; echo R > "$H/runs.jsonl"; echo C > "$H/config.json"; echo x > "$H/render/x/p.md"; echo B > "$H/out/x.md"
  echo S > "$H/watcher-status.json"; echo K > "$H/backoff-until"
}
mk_old_state
tick
check "migration: per-project files moved to projects/<slug>" bash -c "[ \"\$(cat '$H/projects/a/last-launch')\" = L ] && [ -f '$H/projects/a/runs.jsonl' ] && [ -f '$H/projects/a/render/x/p.md' ] && [ -f '$H/projects/a/out/x.md' ]"
check "migration: they are gone from the old place" bash -c "[ ! -e '$H/last-launch' ] && [ ! -e '$H/render' ] && [ ! -e '$H/runs.jsonl' ]"
check "migration: global files stay" bash -c "[ -f '$H/watcher-status.json' ] && [ -f '$H/backoff-until' ] && [ -f '$H/factory-repo' ]"
check "migration: marker written" [ -f "$H/projects/a/.migrated" ]
check "migration: the other project is untouched" [ ! -e "$H/projects/b/last-launch" ]
check "migration: logged" grep -q 'migrate: moved 6 file(s) of a' "$LOGS/gate.log"
echo NEW > "$H/last-launch"
tick
check "migration is idempotent: a second tick moves nothing" [ "$(cat "$H/last-launch")" = NEW ]
check "migration: ...and logs nothing more" [ "$(grep -c 'migrate: moved' "$LOGS/gate.log")" = 1 ]

mk_old_state; mkdir -p "$H/projects/a"; echo KEEP > "$H/projects/a/finish-state"
tick
check "migration never overwrites: an existing file is kept" [ "$(cat "$H/projects/a/finish-state")" = KEEP ]
check "migration: ...and the old one is left where it was" [ "$(cat "$H/finish-state")" = F ]
check "migration: ...and the skip is logged" grep -q 'left (already there): finish-state' "$LOGS/gate.log"

mk_old_state; mkdir "$H/watcher.lock"
tick
check "migration waits while a run holds the lock" bash -c "[ -f '$H/last-launch' ] && [ ! -e '$H/projects/a/.migrated' ]"
rmdir "$H/watcher.lock"
tick
check "migration runs once the lock is free" [ -f "$H/projects/a/.migrated" ]

mk_old_state
cat > "$H/projects.yaml" <<EOF
projects:
  - slug: a
    repo: $T/a
    state_dir: $H
  - slug: b
    repo: $T/b
EOF
tick
check "an explicit state_dir moves nothing" bash -c "[ -f '$H/last-launch' ] && [ ! -e '$H/projects/a' ]"

mk_old_state; echo "$T/b" > "$H/factory-repo"
tick
check "only the project the gate was installed for gets the old files" bash -c "[ ! -e '$H/projects/a/.migrated' ] && [ -f '$H/projects/b/.migrated' ]"

mk_old_state; rm -f "$H/factory-repo"
tick
check "no recorded repo: nothing is migrated" bash -c "[ -f '$H/last-launch' ] && [ ! -e '$H/projects/a/.migrated' ]"

mk_old_state
tick --dry-run >/dev/null
check "dry run moves nothing" bash -c "[ -f '$H/last-launch' ] && [ ! -e '$H/projects/a/.migrated' ]"

test_safety_check
echo
if [ $FAILS = 0 ]; then echo "all passed"; else echo "$FAILS failed"; exit 1; fi
