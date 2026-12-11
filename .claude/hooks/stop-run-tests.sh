#!/usr/bin/env bash
# Stop hook: before a session finishes, run tests for packages whose *source*
# changed on this branch. Exit 2 blocks the stop once and shows the failures.
# Skips when nothing changed since the last passing run.
# The packages (match pattern, directory, test command), the shell prefix (commands.env), the default branch
# and the project slug come from factory.yaml. Without yq or the file the hook does nothing, except in this repo's
# own checkout (a contributor has no factory.yaml): there it runs `scripts/check.sh --quick` when files changed.
# Not in a linked git worktree (the factory's agent runs work in one and run their own checks).
set -uo pipefail
input=$(cat)

# Never loop: if we already blocked once, let the session stop.
if grep -Eq '"stop_hook_active"[[:space:]]*:[[:space:]]*true' <<< "$input"; then exit 0; fi

# Work in the session's own checkout (agent worktrees included).
cwd=$(printf '%s' "$input" | jq -r '.cwd // ""' 2>/dev/null)
[ -n "$cwd" ] || cwd="${CLAUDE_PROJECT_DIR:-$PWD}"
root=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || exit 0
cd "$root" || exit 0
if [ ! -f factory.yaml ] && [ "$(git rev-parse --git-dir)" = "$(git rev-parse --git-common-dir)" ] && [ -x scripts/check.sh ] && [ -f scripts/check-hygiene.sh ] && [ -d .claude/hooks ]; then
  # This repo's own checkout without a factory.yaml (a contributor's): run hygiene and the hook tests, once per
  # state of the changed files.
  dirty=$( { git diff --name-only origin/main...HEAD; git diff --name-only HEAD; git ls-files --others --exclude-standard; } 2>/dev/null | sort -u)
  [ -n "$dirty" ] || exit 0
  stamp_file="$(git rev-parse --git-dir)/bullet-farm-check-passed"
  stamp=$( { git rev-parse HEAD; git diff HEAD; git ls-files --others --exclude-standard | while read -r f; do git hash-object "$f"; done; } 2>/dev/null | git hash-object --stdin)
  [ -f "$stamp_file" ] && [ "$(cat "$stamp_file")" = "$stamp" ] && exit 0
  if out=$(scripts/check.sh --quick 2>&1); then printf '%s' "$stamp" > "$stamp_file"; exit 0; fi
  printf 'scripts/check.sh --quick failed:\n%s\nFix these before finishing.\n' "$(printf '%s' "$out" | tail -40)" >&2
  exit 2
fi
command -v yq >/dev/null && command -v jq >/dev/null && [ -f factory.yaml ] || exit 0
cfg=$(yq -o=json '.' factory.yaml 2>/dev/null) || exit 0
branch=$(jq -r '.project.default_branch // "main"' <<< "$cfg")
slug=$(jq -r '.project.slug // "factory"' <<< "$cfg")
env_cmd=$(jq -r '.commands.env // ""' <<< "$cfg")
git rev-parse --verify -q "$branch" >/dev/null || exit 0

changed=$( { git diff --name-only "$branch"...HEAD; git diff --name-only HEAD; git ls-files --others --exclude-standard; } 2>/dev/null | sort -u)

# Which packages changed: "index<TAB>files" blocks, files joined with newlines escaped away (hashing only needs the list).
n=$(jq '.commands.packages // [] | length' <<< "$cfg")
sources=""; pkgs=()
for ((i = 0; i < n; i++)); do
  match=$(jq -r ".commands.packages[$i].match // empty" <<< "$cfg")
  [ -n "$match" ] || continue
  files=$(printf '%s\n' "$changed" | grep -E "$match" || true)
  [ -n "$files" ] || continue
  pkgs+=("$i"); sources+="$files"$'\n'
done
[ ${#pkgs[@]} -gt 0 ] || exit 0

# Skip if the changed source is identical to the last passing run.
stamp_file="$(git rev-parse --git-dir)/$slug-tests-passed"
stamp=$(printf '%s' "$sources" | grep -v '^$' | while read -r f; do [ -f "$f" ] && git hash-object "$f"; echo "$f"; done | git hash-object --stdin)
[ -f "$stamp_file" ] && [ "$(cat "$stamp_file")" = "$stamp" ] && exit 0

fail=0; report=""
for i in "${pkgs[@]}"; do
  name=$(jq -r ".commands.packages[$i].name" <<< "$cfg")
  dir=$(jq -r ".commands.packages[$i].dir // \".\"" <<< "$cfg")
  test_cmd=$(jq -r ".commands.packages[$i].test // empty" <<< "$cfg")
  [ -n "$test_cmd" ] || continue
  # A JS package needs its dependencies installed; a missing tool skips the package, as before.
  case "$test_cmd" in pnpm*|npm*|yarn*) [ -d node_modules ] || continue ;; uv*) command -v uv >/dev/null || continue ;; esac
  if ! out=$(bash -c "${env_cmd:+$env_cmd && }cd \"\$1\" && $test_cmd" _ "$dir" 2>&1); then
    rc=$?
    # pytest exit 5 = no tests collected; not a failure.
    if [ $rc -eq 5 ] && [[ "$test_cmd" == *pytest* ]]; then continue; fi
    if [ -n "$env_cmd" ] && ! bash -c "$env_cmd" >/dev/null 2>&1; then
      echo "stop hook: the environment command ($env_cmd) failed; skipped $name tests" >&2; continue
    fi
    fail=1; report+="$name tests failed:"$'\n'"$(printf '%s' "$out" | tail -40)"$'\n'
  fi
done

if [ $fail -ne 0 ]; then
  printf '%s\nFix these before finishing, or say in the tracker issue why they fail.\n' "$report" >&2
  exit 2
fi
printf '%s' "$stamp" > "$stamp_file"
exit 0
