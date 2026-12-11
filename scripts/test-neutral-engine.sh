#!/bin/bash
# A neutral factory dir (BUL-45): its factory-repo file names the engine clone, so a project whose own repo has no prompt
# templates still renders them from that clone. The non-neutral layout (a gate job that records a project repo) is unchanged:
# without a factory-engine file the project's own repo is the engine. Real driver and gate, copied into a throwaway
# factory dir; stub curl/security; throwaway repos; nothing real is touched.
#
#   scripts/test-neutral-engine.sh
set -uo pipefail
for _v in $(compgen -e | grep '^FACTORY_' || true); do unset "$_v"; done

SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
HARBOR="$SCRIPTS/fixtures/harbor/factory.yaml"
T=$(mktemp -d "${TMPDIR:-/tmp}/neutral-engine-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
T="$(cd "$T" && pwd -P)"
FAILS=0
check() { local desc=$1; shift; if "$@"; then echo "ok   $desc"; else echo "FAIL $desc"; FAILS=$((FAILS + 1)); fi; }
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
. "$SCRIPTS/lib-test-safety.sh"; test_safety_init "$T"
export FACTORY_OWNER_FILE=/nonexistent/gate-owner

mkdir "$T/bin"
cat > "$T/bin/curl" <<'EOF'
#!/bin/bash
echo '{"data":{"issues":{"nodes":[]}}}'
EOF
printf '#!/bin/bash\necho STUBKEY\n' > "$T/bin/security"
chmod +x "$T/bin/curl" "$T/bin/security"
export PATH="$T/bin:$PATH"

# A repo with an origin; the third argument says whether it carries prompt templates.
mkrepo() {  # mkrepo <name> <branch> <with templates 0|1>
  local n=$1
  git init -q --bare -b "$2" "$T/$n-origin.git"
  git clone -q "$T/$n-origin.git" "$T/$n-seed" 2>/dev/null
  if [ "$3" = 1 ]; then
    mkdir -p "$T/$n-seed/ops/prompts"
    for f in sweep upkeep finish; do echo "$n-$f" > "$T/$n-seed/ops/prompts/$f.md"; done
  fi
  cp "$SCRIPTS/../factory-models.yaml" "$T/$n-seed/factory-models.yaml"
  echo one > "$T/$n-seed/file.txt"
  git -C "$T/$n-seed" add -A && git -C "$T/$n-seed" commit -qm one && git -C "$T/$n-seed" push -q origin "HEAD:$2"
  git clone -q -b "$2" "$T/$n-origin.git" "$T/$n" 2>/dev/null
}
mkrepo engine main 1
for n in alpha beta; do
  mkrepo $n trunk 0
  sed -e "s/harborwatch/$n/g" -e "s/HarborWatch/$n/g" "$HARBOR" > "$T/$n.yaml"
done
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

# The installed gate: the scripts in a folder of their own, as the installer copies them.
newgate() {  # newgate <dir>
  mkdir -p "$1"
  cp "$SCRIPTS"/*.sh "$SCRIPTS"/*.jq "$1/" 2>/dev/null
  rm -f "$1"/test-*.sh
}
drive() {  # drive <dir> [env assignments...]: a dry-run tick through the driver
  local d=$1; shift
  env FACTORY_REGISTRY="$T/registry.yaml" FACTORY_GLOBAL_DIR="$d" FACTORY_LOG_DIR="$T/logs" "$@" "$d/factory-gate.sh" --dry-run 2>&1
}
bad() { grep -qi 'template error\|no templates' <<< "$1"; }

# ---- neutral: no project repo in the gate job's environment; factory-repo names the engine clone ----
newgate "$T/neutral"
printf '%s\n' "$T/engine" > "$T/neutral/factory-repo"
out=$(drive "$T/neutral")
check "neutral: both projects are visited" [ "$(grep -c '^== ' <<< "$out")" = 2 ]
check "neutral: templates come from the engine clone, no template error" bash -c '! grep -qi "template error\|no templates" <<< "$1"' _ "$out"

# ---- a factory-engine file still wins over factory-repo ----
newgate "$T/pinned"
printf '%s\n' "$T/alpha" > "$T/pinned/factory-repo"
printf '%s\n' "$T/engine" > "$T/pinned/factory-engine"
out=$(drive "$T/pinned")
check "factory-engine wins over factory-repo" bash -c '! grep -qi "template error\|no templates" <<< "$1"' _ "$out"

# ---- non-neutral: the gate job records a project repo (FACTORY_REPO); factory-repo is a project, not the engine ----
newgate "$T/nonneutral"
printf '%s\n' "$T/engine" > "$T/nonneutral/factory-repo"
out=$(drive "$T/nonneutral" FACTORY_REPO="$T/alpha")
check "non-neutral: a project without templates in its own repo still fails as before" bad "$out"

test_safety_check
echo
if [ $FAILS = 0 ]; then echo "all passed"; else echo "$FAILS failed"; exit 1; fi
