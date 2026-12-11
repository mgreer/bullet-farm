#!/bin/bash
# scope: project-config
# Removes paths.notes_dir and the whole notes: block from factory.yaml: the notes sync, Board.md and the watcher log
# are gone (session notes are a Linear comment now). Comments, blank lines and the other keys are left as they are.
# Safe to run twice: when neither key is present it changes nothing.
set -euo pipefail
cfg="${MIGRATE_CONFIG:?MIGRATE_CONFIG is not set}"
[ -f "$cfg" ] || { echo "0001: $cfg not found; nothing to do"; exit 0; }
if ! grep -qE '^notes:|^[[:space:]]+notes_dir:' "$cfg"; then echo "0001: no notes keys in $cfg; nothing to do"; exit 0; fi
tmp=$(mktemp "${TMPDIR:-/tmp}/migrate-0001.XXXXXX")
trap 'rm -f "$tmp"' EXIT
awk '
  /^[^[:space:]]/ { if (inblock && blank) print ""; inblock = 0; blank = 0 }
  inblock { if ($0 ~ /^[[:space:]]*$/) blank = 1; next }
  /^notes:/ { inblock = 1; next }
  /^[[:space:]]+notes_dir:/ { next }
  { print }
' "$cfg" > "$tmp"
cat "$tmp" > "$cfg"
echo "0001: removed paths.notes_dir and the notes: block from $cfg"
