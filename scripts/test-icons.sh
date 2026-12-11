#!/bin/bash
# The icons live once, in images/. This checks that they are valid, that the copies match, and that the dashboard build
# takes exactly the files the manifest and the page's links name.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(dirname "$HERE")"; I="$ROOT/images"
PASS=0; FAIL=0
ok() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1: want '$3', got '$2'"; fi; }

for f in "$I/icon.svg" "$I/icon-dark.svg" "$I/favicons/favicon.svg"; do
  n=${f#"$ROOT/"}
  ok "$n declares the SVG namespace" "$(grep -c 'xmlns="http://www.w3.org/2000/svg"' "$f")" "1"
done
ok "favicon.svg is the same file as icon.svg" "$(cmp -s "$I/icon.svg" "$I/favicons/favicon.svg"; echo $?)" "0"
ok "icon.svg turns white in dark mode" "$(grep -c 'prefers-color-scheme: dark' "$I/icon.svg")" "1"
ok "icon-dark.svg is white" "$(grep -c '<style>svg { color: #fff; }</style>' "$I/icon-dark.svg")" "1"
strip() { grep -v '<style>\|<!-- Black on light\|<!-- Always white' "$1"; }
ok "icon-dark.svg differs from icon.svg only in its colour" "$(diff <(strip "$I/icon.svg") <(strip "$I/icon-dark.svg") >/dev/null; echo $?)" "0"
ok "the web manifest names the site" "$(jq -r '[.name, .short_name] | join("|")' "$I/favicons/site.webmanifest")" "Bullet Farm|Bullet Farm"
for src in $(jq -r '.icons[].src' "$I/favicons/site.webmanifest"); do
  ok "manifest icon $src exists next to the manifest" "$([ -f "$I/favicons/$src" ]; echo $?)" "0"
  ok "manifest icon $src is relative, so it resolves under /assets/" "$([[ $src == /* ]]; echo $?)" "1"
done
for f in favicon.ico favicon.svg favicon-16x16.png favicon-32x32.png apple-touch-icon.png site.webmanifest android-chrome-192x192.png android-chrome-512x512.png; do
  ok "the dashboard build copies $f" "$(grep -c "\"$f\"" "$HERE/dashboard/web/vite.config.ts")" "1"
  ok "$f exists" "$([ -f "$I/favicons/$f" ]; echo $?)" "0"
done
echo "icons: $PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]
