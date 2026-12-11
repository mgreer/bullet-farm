#!/bin/bash
# factory-detect.sh: guess the values `factory init` needs from a repo, and print them as one JSON object.
# Used by `factory init` (its questions offer these as defaults) and meant for the dashboard's setup page too.
#
#   factory-detect.sh [--project <repo path>] [--slug <slug>] [--linear]
#
# Prints (null where nothing could be guessed; a command is never invented):
#   {"name", "slug", "github", "default_branch",
#    "commands": {"kind": "node|python|make|none", "install", "test", "lint"},
#    "linear": {"key_service", "app_service", "has_key", "has_app", "teams": [{"key","name"}], "owner": null}}   (only with --linear)
# Detection reads: the folder name, `origin`, package.json scripts and lock files, pyproject.toml, Makefile.
# --linear reads the workspace's teams with the app's credentials in the Keychain (<slug>-linear-app-client, the
# token is fetched and renewed from it), else with the personal key (<slug>-linear). The tracker is read only,
# nothing is written. With neither, "teams" is empty. "owner" is always null: with the app token the viewer is the
# app, so the owner is not guessed (BUL-74).
# Test: scripts/test-factory-init.sh.
set -uo pipefail
REPO=""; SLUG=""; LINEAR=0
while [ $# -gt 0 ]; do
  case "$1" in
    --project) REPO="${2:-}"; shift 2 ;;
    --slug) SLUG="${2:-}"; shift 2 ;;
    --linear) LINEAR=1; shift ;;
    -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
    *) echo "factory-detect: unknown argument $1" >&2; exit 2 ;;
  esac
done
command -v jq >/dev/null 2>&1 || { echo "factory-detect: jq not found (brew install jq)" >&2; exit 1; }
[ -n "$REPO" ] || REPO=$(git rev-parse --show-toplevel 2>/dev/null) || REPO="$PWD"
REPO=$(cd "$REPO" 2>/dev/null && pwd) || { echo "factory-detect: no such folder: $REPO" >&2; exit 1; }
# the main checkout, even when given one of its worktrees
if git -C "$REPO" rev-parse --git-common-dir >/dev/null 2>&1; then
  REPO=$(dirname "$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir)")
fi

base=$(basename "$REPO" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9\n' '-' | sed 's/^-*//; s/-*$//')
[ -n "$SLUG" ] || SLUG="$base"
NAME="$SLUG"

GITHUB=$(git -C "$REPO" remote get-url origin 2>/dev/null | sed -E 's#^(git@[^:]+:|(https?|ssh)://([^@/]+@)?[^/]+/)##; s#\.git$##')
BRANCH=$(git -C "$REPO" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')
if [ -z "$BRANCH" ]; then  # no origin/HEAD: only main or master, else empty (the user is asked); never a feature branch
  for b in main master; do
    if git -C "$REPO" show-ref -q --verify "refs/heads/$b" || git -C "$REPO" show-ref -q --verify "refs/remotes/origin/$b"; then BRANCH=$b; break; fi
  done
fi

KIND=none; INSTALL=""; TEST=""; LINT=""
has_target() { grep -qE "^$1:" "$REPO/Makefile" 2>/dev/null; }

if [ -f "$REPO/package.json" ] && jq -e . "$REPO/package.json" >/dev/null 2>&1; then
  KIND=node
  if [ -f "$REPO/pnpm-lock.yaml" ]; then PM=pnpm; INSTALL="pnpm install --frozen-lockfile"
  elif [ -f "$REPO/yarn.lock" ]; then PM=yarn; INSTALL="yarn install --frozen-lockfile"
  elif [ -f "$REPO/bun.lock" ] || [ -f "$REPO/bun.lockb" ]; then PM=bun; INSTALL="bun install --frozen-lockfile"
  elif [ -f "$REPO/package-lock.json" ]; then PM=npm; INSTALL="npm ci"
  else PM=npm; INSTALL="npm install"; fi
  # npm's placeholder test script ("no test specified") is not a test
  if jq -e '(.scripts.test // "") | (length > 0 and (test("no test specified") | not))' "$REPO/package.json" >/dev/null; then TEST="$PM test"; fi
  if jq -e '(.scripts.lint // "") | length > 0' "$REPO/package.json" >/dev/null; then
    if [ "$PM" = yarn ]; then LINT="yarn lint"; else LINT="$PM run lint"; fi
  fi
elif [ -f "$REPO/pyproject.toml" ]; then
  KIND=python
  RUN=""
  if [ -f "$REPO/uv.lock" ]; then INSTALL="uv sync"; RUN="uv run "
  elif [ -f "$REPO/poetry.lock" ]; then INSTALL="poetry install"; RUN="poetry run "
  elif grep -qE '^\[(build-system|project)\]' "$REPO/pyproject.toml"; then INSTALL="pip install -e ."; fi
  # pytest only when declared: a [tool.pytest...] section or a dependency line, not any mention
  if grep -qE '^\[tool\.pytest' "$REPO/pyproject.toml" || grep -qiE '^[[:space:]]*("pytest([^A-Za-z0-9_-]|")|pytest[[:space:]]*=)' "$REPO/pyproject.toml"; then TEST="${RUN}pytest"; fi
  grep -q '^\[tool\.ruff' "$REPO/pyproject.toml" && LINT="${RUN}ruff check ."
fi
# a Makefile fills what the language files did not
if [ -f "$REPO/Makefile" ]; then
  [ "$KIND" != none ] || KIND=make
  [ -n "$INSTALL" ] || { has_target install && INSTALL="make install"; }
  [ -n "$TEST" ] || { has_target test && TEST="make test"; }
  [ -n "$LINT" ] || { has_target lint && LINT="make lint"; }
fi

# ---- Linear (read only) ----
LINEAR_JSON=null
if [ $LINEAR = 1 ]; then
  # The app credentials read (BUL-74): "<slug>-linear-app-client" holds <client id>:<client secret>; lib-linear-token.sh
  # fetches and renews the token. An older install's personal key "<slug>-linear" is used when there is no client item.
  # The owner is not guessed: with the app token the viewer is the app, not a person.
  SERVICE="$SLUG-linear"; APP_SERVICE="$SLUG-linear-app"; HAS_KEY=false; HAS_APP=false; TEAMS='[]'
  # shellcheck source=lib-linear-token.sh
  . "$(cd "$(dirname "$0")" && pwd)/lib-linear-token.sh"
  security find-generic-password -s "$SERVICE" >/dev/null 2>&1 && HAS_KEY=true   # no -w: the value is not read here
  { security find-generic-password -s "$APP_SERVICE-client" >/dev/null 2>&1 || security find-generic-password -s "$APP_SERVICE" >/dev/null 2>&1; } && HAS_APP=true
  if lt_read_mode "$SERVICE" "$APP_SERVICE" >/dev/null; then
    resp=$(lt_read "$SERVICE" "$APP_SERVICE" "${FACTORY_DETECT_API_URL:-https://api.linear.app/graphql}" 20 \
      "$(jq -nc --arg q 'query { teams(first: 250) { nodes { key name } } }' '{query: $q}')" 2>/dev/null) || resp=""
    d=$(printf '%s' "$resp" | jq -ce 'select(.data != null and (.errors | not)) | .data' 2>/dev/null) \
      && TEAMS=$(jq -c '[.teams.nodes[] | {key, name}] | sort_by(.key)' <<< "$d" 2>/dev/null || echo '[]')
  fi
  LINEAR_JSON=$(jq -nc --arg s "$SERVICE" --arg a "$APP_SERVICE" --argjson h "$HAS_KEY" --argjson p "$HAS_APP" --argjson t "$TEAMS" \
    '{key_service: $s, app_service: $a, has_key: $h, has_app: $p, teams: $t, owner: null}')
fi

jq -nc --arg name "$NAME" --arg slug "$SLUG" --arg github "$GITHUB" --arg branch "$BRANCH" --arg kind "$KIND" \
  --arg install "$INSTALL" --arg test "$TEST" --arg lint "$LINT" --argjson linear "$LINEAR_JSON" '
  def n: if . == "" then null else . end;
  {name: $name, slug: $slug, github: ($github | n), default_branch: ($branch | n),
   commands: {kind: $kind, install: ($install | n), test: ($test | n), lint: ($lint | n)}}
  + (if $linear == null then {} else {linear: $linear} end)'
