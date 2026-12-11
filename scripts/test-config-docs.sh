#!/bin/bash
# Every factory.yaml key must be documented. Fails, naming the key, when
#   - a key of the loader table (scripts/factory-config.sh) is missing from docs/factory/config.schema.md
#     (written by its full dotted name in backticks, also inside a row that lists several keys), or
#   - it is not shown in factory.example.yaml (a value, or a commented line `# <name>:` for an optional key), or
#   - a nested field the scripts read (listed below), a registry key, a model file or a user-set variable is missing from the reference.
# A new key goes in the loader table: add it to the doc and the example in the same change (CLAUDE.md, "Config options").
#   scripts/test-config-docs.sh        (needs yq and jq)
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DOC="${CONFIG_DOCS_DOC:-$ROOT/docs/factory/config.schema.md}"   # the overrides are for trying the test
EX="${CONFIG_DOCS_EXAMPLE:-$ROOT/factory.example.yaml}"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/config-docs-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
FAILS=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; FAILS=$((FAILS + 1)); }

# shellcheck source=factory-config.sh
. "$ROOT/scripts/factory-config.sh"

# The keys of the loader table, minus a map that only groups other keys of the table.
printf '%s\n' "$FACTORY_CONFIG_JQ" | grep -oE '\["[a-z_]+(\.[a-z_]+)*","(ne|str|int|bool|list|map|nat|sizes|enum:[a-z|]+)",(true|false)' | cut -d'"' -f2 | sort -u > "$TMP/all"
[ "$(wc -l < "$TMP/all" | tr -d ' ')" -gt 100 ] || bad "could not read the loader table ($(wc -l < "$TMP/all" | tr -d ' ') keys)"
while IFS= read -r k; do
  grep -qF -- "$k." "$TMP/all" || echo "$k"
done < "$TMP/all" > "$TMP/keys"

yq -o=json '.' "$EX" > "$TMP/example.json" 2>/dev/null || bad "factory.example.yaml is not valid YAML"

in_doc() { grep -qF -- "\`$1\`" "$DOC"; }
in_example() {   # $1 = dotted key
  jq -e --arg k "$1" 'getpath($k | split(".")) != null' "$TMP/example.json" >/dev/null 2>&1 && return 0
  grep -qxF -- "$1" "$TMP/commented"
}

# Commented optional keys by full path: an indented `# leaf:` line under the top-level block `parent:` is parent.leaf.
awk '/^[a-z_]+:/ { sub(/:.*/, ""); parent = $0; next }
     /^[[:space:]]+#[[:space:]]*[a-z_]+:/ && parent != "" { l = $0; sub(/^[[:space:]]*#[[:space:]]*/, "", l); sub(/:.*/, "", l); print parent "." l }' "$EX" > "$TMP/commented"

F0=$FAILS
while IFS= read -r k; do
  in_doc "$k" || bad "config key $k is missing from docs/factory/config.schema.md (write it as \`$k\`)"
  in_example "$k" || bad "config key $k is missing from factory.example.yaml"
done < "$TMP/keys"
[ "$FAILS" = "$F0" ] && ok "all $(wc -l < "$TMP/keys" | tr -d ' ') loader keys are in the reference and the example"

# Nested fields the scripts read (the loader checks only the list or map around them): "name in the doc|jq test on the example".
N0=$FAILS
while IFS='|' read -r name test; do
  [ -n "$name" ] || continue
  in_doc "$name" || bad "nested field $name is missing from docs/factory/config.schema.md"
  jq -e "$test" "$TMP/example.json" >/dev/null 2>&1 || bad "nested field $name is not shown in factory.example.yaml"
done <<'NESTED'
commands.packages[].name|[.commands.packages[].name] | length > 0
commands.packages[].match|[.commands.packages[].match] | length > 0
commands.packages[].dir|[.commands.packages[].dir] | length > 0
commands.packages[].test|[.commands.packages[].test] | length > 0
commands.packages[].lint|[.commands.packages[].lint] | length > 0
commands.packages[].typecheck|[.commands.packages[].typecheck] | length > 0
commands.packages[].build|[.commands.packages[].build] | length > 0
commands.packages[].e2e|[.commands.packages[].e2e] | length > 0
commands.formatters[].match|[.commands.formatters[].match] | length > 0
commands.formatters[].cmd|[.commands.formatters[].cmd] | length > 0
commands.formatters[].check|[.commands.formatters[].check] | length > 0
commands.dev.cmd|.commands.dev.cmd != null
commands.dev.port|.commands.dev.port != null
commands.dev.parallel_ports|.commands.dev.parallel_ports != null
workspace.hooks.after_create.cmd|.workspace.hooks.after_create.cmd != null
workspace.hooks.after_create.timeout_seconds|.workspace.hooks.after_create.timeout_seconds != null
workspace.hooks.before_run.cmd|.workspace.hooks.before_run.cmd != null
workspace.hooks.before_run.timeout_seconds|.workspace.hooks.before_run.timeout_seconds != null
workspace.hooks.after_run.cmd|.workspace.hooks.after_run.cmd != null
workspace.hooks.after_run.timeout_seconds|.workspace.hooks.after_run.timeout_seconds != null
workspace.hooks.before_remove.cmd|.workspace.hooks.before_remove.cmd != null
workspace.hooks.before_remove.timeout_seconds|.workspace.hooks.before_remove.timeout_seconds != null
NESTED
[ "$FAILS" = "$N0" ] && ok "nested fields are in the reference and the example"

# The registry keys, the model files and the environment variables a user may set.
R0=$FAILS
for name in global.log_dir global.dashboard.enabled global.dashboard.port global.dashboard.tailscale_host global.dashboard.tailscale_login \
  'projects[].slug' 'projects[].repo' 'projects[].config' 'projects[].state_dir' \
  factory-models.yaml models.local.yaml 'roles.<role>.model' 'roles.<role>.effort' 'by_size.<S|M|L>.<role>' \
  FACTORY_CONFIG FACTORY_REGISTRY FACTORY_ENGINE FACTORY_GLOBAL_DIR FACTORY_OWNER_FILE FACTORY_REPO FACTORY_STATE_DIR FACTORY_LOG_DIR \
  FACTORY_ENV_PREFIX FACTORY_MODELS_OVERRIDE CLAUDE_BIN GH_BIN; do
  grep -qF -- "$name" "$DOC" || bad "$name is missing from docs/factory/config.schema.md"
done
[ "$FAILS" = "$R0" ] && ok "registry, model files and environment variables are in the reference"

# The example still passes the loader.
res=$(_factory_config_check "$EX")
[ "$(printf '%s\n' "$res" | head -n 1)" = ok ] && ok "factory.example.yaml passes the loader" || bad "factory.example.yaml does not pass the loader: $(printf '%s\n' "$res" | sed -n 2,3p)"

[ "$FAILS" = 0 ] && echo "all passed" || echo "$FAILS failed"
exit $((FAILS > 0))
