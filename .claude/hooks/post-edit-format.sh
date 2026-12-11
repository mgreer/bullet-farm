#!/usr/bin/env bash
# PostToolUse hook: format and lint the file Claude just edited.
# Exit 2 sends remaining lint errors back to Claude so it fixes them.
# Edits made through Bash (sed, heredocs) don't trigger this hook.
# The formatters (commands.formatters: match, cmd, optional check) and the shell prefix (commands.env) come from
# factory.yaml. A formatter runs in the directory named by the file's first path component when
# that is a package of the project, else at the root. Without yq or the file the hook does nothing.
set -uo pipefail
input=$(cat)
file=$(printf '%s' "$input" | jq -r '.tool_input.file_path // ""' 2>/dev/null)
{ [ -z "$file" ] || [ ! -f "$file" ]; } && exit 0

# Repo root of the *edited file*, so this works in agent worktrees too.
root=$(git -C "$(dirname "$file")" rev-parse --show-toplevel 2>/dev/null) || exit 0
rel="${file#"$root"/}"
command -v yq >/dev/null && command -v jq >/dev/null && [ -f "$root/factory.yaml" ] || exit 0
cfg=$(yq -o=json '.' "$root/factory.yaml" 2>/dev/null) || exit 0
env_cmd=$(jq -r '.commands.env // ""' <<< "$cfg")

n=$(jq '.commands.formatters // [] | length' <<< "$cfg")
top="${rel%%/*}"
dir="$root"
if [ "$top" != "$rel" ] && [ "$(jq --arg t "$top" '[.commands.packages // [] | .[] | select(.name == $t)] | length' <<< "$cfg")" != 0 ]; then dir="$root/$top"; fi
for ((i = 0; i < n; i++)); do
  match=$(jq -r ".commands.formatters[$i].match" <<< "$cfg")
  grep -Eq "$match" <<< "$rel" || continue
  cmd=$(jq -r ".commands.formatters[$i].cmd" <<< "$cfg")
  check=$(jq -r ".commands.formatters[$i].check // empty" <<< "$cfg")
  # The tool must exist (uv, or the project's own node_modules binary); otherwise skip quietly.
  tool="${cmd%% *}"
  case "$tool" in uv) command -v uv >/dev/null || continue ;; */*) [ -x "$dir/$tool" ] || continue ;; esac
  prefix=""; [ -n "$env_cmd" ] && prefix="$env_cmd >/dev/null 2>&1; "
  if [ -n "$check" ]; then
    bash -c "${prefix}cd \"\$1\" && $cmd \"\$2\"" _ "$dir" "$file" >/dev/null 2>&1
    out=$(bash -c "${prefix}cd \"\$1\" && $check \"\$2\"" _ "$dir" "$file" 2>&1) || { echo "$out" >&2; exit 2; }
  else
    out=$(bash -c "${prefix}cd \"\$1\" && $cmd \"\$2\"" _ "$dir" "$file" 2>&1) || { echo "$out" >&2; exit 2; }
  fi
done
exit 0
