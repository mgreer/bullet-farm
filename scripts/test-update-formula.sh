#!/bin/bash
# scripts/update-formula.sh: updates url and sha256 only, refuses bad input. Hermetic: a throwaway formula file.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/update-formula-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
FAILS=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; FAILS=$((FAILS + 1)); }
S="$ROOT/scripts/update-formula.sh"
OLD=$(printf 'a%.0s' {1..64}); NEW=$(printf 'b1%.0s' {1..32})

mk() {
  cat > "$1" <<F
class BulletFarm < Formula
  desc "Example"
  homepage "https://example.invalid"
  url "https://github.com/mgreer/bullet-farm/releases/download/v1.0.0/bullet-farm-1.0.0.tar.gz"
  sha256 "$OLD"
  license "MIT"

  resource "x" do
    url "https://example.invalid/x.tar.gz"
    sha256 "$OLD"
  end

  def install
    libexec.install Dir["*"]
  end
end
F
}

mk "$TMP/f.rb"; cp "$TMP/f.rb" "$TMP/orig.rb"
"$S" "$TMP/f.rb" 1.2.3 "$NEW" >/dev/null 2>&1 && ok "update succeeds" || bad "update succeeds"
grep -qx '  url "https://github.com/mgreer/bullet-farm/releases/download/v1.2.3/bullet-farm-1.2.3.tar.gz"' "$TMP/f.rb" && ok "url updated" || bad "url updated"
grep -qx "  sha256 \"$NEW\"" "$TMP/f.rb" && ok "sha256 updated" || bad "sha256 updated"
[ "$(diff "$TMP/orig.rb" "$TMP/f.rb" | grep -c '^[<>]')" -eq 4 ] && ok "only two lines changed" || bad "only two lines changed"
{ [ "$(grep -c "sha256 \"$OLD\"" "$TMP/f.rb")" -eq 1 ] && grep -q 'example.invalid/x.tar.gz' "$TMP/f.rb"; } && ok "resource block untouched" || bad "resource block untouched"

for v in 1.2 v1.2.3 1.2.3-rc1 "" 1.2.x; do
  mk "$TMP/g.rb"; cp "$TMP/g.rb" "$TMP/g0.rb"
  if "$S" "$TMP/g.rb" "$v" "$NEW" >/dev/null 2>&1; then bad "refuses version '$v'"; else cmp -s "$TMP/g.rb" "$TMP/g0.rb" && ok "refuses version '$v'" || bad "version '$v' left file changed"; fi
done
for s in abc "${NEW}0" "${NEW%?}" "${NEW%?}z" ""; do
  mk "$TMP/g.rb"; cp "$TMP/g.rb" "$TMP/g0.rb"
  if "$S" "$TMP/g.rb" 1.2.3 "$s" >/dev/null 2>&1; then bad "refuses sha256 '$s'"; else cmp -s "$TMP/g.rb" "$TMP/g0.rb" && ok "refuses sha256 '$s'" || bad "sha256 '$s' left file changed"; fi
done

printf 'class X < Formula\n  sha256 "%s"\nend\n' "$OLD" > "$TMP/nourl.rb"; cp "$TMP/nourl.rb" "$TMP/nourl0.rb"
if "$S" "$TMP/nourl.rb" 1.2.3 "$NEW" >/dev/null 2>&1; then bad "refuses formula without url"; else cmp -s "$TMP/nourl.rb" "$TMP/nourl0.rb" && ok "refuses formula without url" || bad "no-url file changed"; fi
"$S" "$TMP/missing.rb" 1.2.3 "$NEW" >/dev/null 2>&1 && bad "refuses missing file" || ok "refuses missing file"

[ "$FAILS" -eq 0 ] && echo "all passed" || { echo "$FAILS failed"; exit 1; }
