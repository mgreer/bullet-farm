#!/bin/bash
# Tests for migrations/0001-remove-notes-keys.sh: it removes paths.notes_dir and the notes: block, keeps everything else
# (comments, blank lines, key order), and a second run changes nothing. Throwaway files only.
#
#   scripts/test-migration-0001.sh
set -uo pipefail
for _v in $(compgen -e | grep '^FACTORY_' || true); do unset "$_v"; done
HERE="$(cd "$(dirname "$0")" && pwd)"
MIG="$HERE/../migrations/0001-remove-notes-keys.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/migration-0001-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
FAILS=0
check() { if [ "$2" -eq 0 ]; then echo "ok   $1"; else echo "FAIL $1"; FAILS=$((FAILS + 1)); fi; }

cat > "$T/factory.yaml" <<'EOF'
# factory.yaml for Demo
project:
  name: Demo   # keep this comment
  slug: demo

paths:
  state_dir: "~/Library/Application Support/demo"
  launchd_prefix: com.demo
  notes_dir: "~/Notes/Demo"   # optional

# the notes block (this comment belongs to it and goes with it? no: it stays, it is not indented)
notes:
  repo_dir: docs/notes
  sessions_subdir: Sessions
  sync_exclude: ["a/", ".b/"]

  sync_interval_seconds: 300

board:
  interval_seconds: 60

notify:
  enabled: true
EOF
cp "$T/factory.yaml" "$T/orig.yaml"

MIGRATE_CONFIG="$T/factory.yaml" bash "$MIG" > "$T/out" 2>&1
check "the migration exits 0" $?
check "paths.notes_dir is gone" "$([ "$(yq '.paths | has("notes_dir")' "$T/factory.yaml")" = false ]; echo $?)"
check "the notes block is gone" "$([ "$(yq 'has("notes")' "$T/factory.yaml")" = false ]; echo $?)"
check "no notes text is left" "$(! grep -q 'notes_dir\|sync_interval\|repo_dir\|^notes:' "$T/factory.yaml"; echo $?)"
check "the other keys are unchanged" "$([ "$(yq -o=json -I=0 'del(.paths.notes_dir) | del(.notes)' "$T/orig.yaml")" = "$(yq -o=json -I=0 . "$T/factory.yaml")" ]; echo $?)"
check "comments on kept lines stay" "$(grep -q 'name: Demo   # keep this comment' "$T/factory.yaml" && grep -q '^# factory.yaml for Demo' "$T/factory.yaml"; echo $?)"
check "a blank line still separates paths from board" "$(grep -B1 '^board:' "$T/factory.yaml" | head -n 1 | grep -q '^$'; echo $?)"
check "the order of the kept keys is the same" "$([ "$(yq 'keys | join(",")' "$T/factory.yaml")" = "project,paths,board,notify" ] || [ "$(yq 'keys | .[]' "$T/factory.yaml" | tr '\n' ,)" = "project,paths,board,notify," ]; echo $?)"

# a second run changes nothing
cp "$T/factory.yaml" "$T/after1.yaml"
MIGRATE_CONFIG="$T/factory.yaml" bash "$MIG" > "$T/out2" 2>&1
check "a second run exits 0" $?
check "a second run changes nothing" "$(cmp -s "$T/factory.yaml" "$T/after1.yaml"; echo $?)"
check "a second run says there is nothing to do" "$(grep -q 'nothing to do' "$T/out2"; echo $?)"

# a config that never had the keys is not touched
printf 'project:\n  slug: x\n' > "$T/plain.yaml"; cp "$T/plain.yaml" "$T/plain.orig"
MIGRATE_CONFIG="$T/plain.yaml" bash "$MIG" > /dev/null 2>&1
check "a config with no notes keys is left as it is" "$(cmp -s "$T/plain.yaml" "$T/plain.orig"; echo $?)"

# only notes_dir, no notes block; and a notes block at the end of the file
printf 'paths:\n  state_dir: /x\n  notes_dir: /y\nboard:\n  interval_seconds: 60\nnotes:\n  repo_dir: docs/notes\n' > "$T/mixed.yaml"
MIGRATE_CONFIG="$T/mixed.yaml" bash "$MIG" > /dev/null 2>&1
check "a notes block at the end of the file and notes_dir are both removed" "$([ "$(cat "$T/mixed.yaml")" = "$(printf 'paths:\n  state_dir: /x\nboard:\n  interval_seconds: 60')" ]; echo $?)"

# the example config carries no notes keys
check "the example config has no notes keys" "$(! grep -qE '^notes:|notes_dir' "$HERE/../factory.example.yaml"; echo $?)"

exit $((FAILS > 0))
