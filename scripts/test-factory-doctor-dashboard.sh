#!/bin/bash
# Tests for factory doctor check 12 (the dashboard job, its page, Tailscale, the build source).
# Part of the factory init and doctor tests (lib-factory-cli-test.sh has the shared setup); runs on its own.
#
#   scripts/test-factory-doctor-dashboard.sh
. "$(dirname "$0")/lib-factory-cli-test.sh"

demo_ready
check "init: the gate install also installed the dashboard job, on the registry's port" "$([ -f "$HOME/Library/LaunchAgents/com.bulletfarm.dashboard.plist" ] && grep -qF "<string>$DASHPORT</string>" "$HOME/Library/LaunchAgents/com.bulletfarm.dashboard.plist"; echo $?)"
check "doctor 12: the job is loaded and the page answers" "$(has "$("$FACTORY" doctor --check 12 --config "$CFG" 2>&1)" "ok   12 dashboard"; echo $?)"
rm -f "$STUB/loaded/com.bulletfarm.dashboard"
OUT12=$("$FACTORY" doctor --check 12 --config "$CFG" 2>&1)
check "doctor 12: a job that is not loaded fails and names the installer" "$(has "$OUT12" "FAIL 12 dashboard" && has "$OUT12" 'install-dashboard.sh'; echo $?)"
touch "$STUB/loaded/com.bulletfarm.dashboard"
OUT12=$(STUB_DASH_DOWN=1 "$FACTORY" doctor --check 12 --config "$CFG" 2>&1)
check "doctor 12: a loaded job whose page does not answer fails" "$(has "$OUT12" "FAIL 12 dashboard" && has "$OUT12" 'does not answer'; echo $?)"
yq -i '.global.dashboard.enabled = false' "$HOME/Library/Application Support/bullet-farm/projects.yaml"
rm -f "$STUB/loaded/com.bulletfarm.dashboard"
check "doctor 12: dashboard.enabled false in the registry: nothing to check" "$(has "$("$FACTORY" doctor --check 12 --config "$CFG" 2>&1)" "ok   12 dashboard: disabled"; echo $?)"
yq -i 'del(.global.dashboard.enabled)' "$HOME/Library/Application Support/bullet-farm/projects.yaml"
touch "$STUB/loaded/com.bulletfarm.dashboard"

# ---- BUL-61: dashboard.tailscale_host set: Tailscale must serve the dashboard, and Funnel must not ----
REG="$HOME/Library/Application Support/bullet-farm/projects.yaml"
printf '#!/bin/bash\n[ -e "%s/ts-down" ] && exit 1\ncat "%s/ts.json"\n' "$T" "$T" > "$T/tailscale"; chmod +x "$T/tailscale"
yq -i '.global.dashboard.tailscale_host = "mac.tail1234.ts.net"' "$REG"
yq -i '.global.dashboard.tailscale_login = "owner@example.com"' "$REG"
export FACTORY_TAILSCALE="$T/tailscale"
printf '{"TCP":{"443":{"HTTPS":true}},"Web":{"mac.tail1234.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:%s"}}}}}\n' "$DASHPORT" > "$T/ts.json"
OUT12=$("$FACTORY" doctor --check 12 --config "$CFG" 2>&1)
check "doctor 12: Tailscale serving the dashboard passes" "$(has "$OUT12" "ok   12 dashboard" && has "$OUT12" 'https://mac.tail1234.ts.net/'; echo $?)"
printf '{"TCP":{"443":{"HTTPS":true}},"Web":{"mac.tail1234.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:%s"}}}},"AllowFunnel":{"mac.tail1234.ts.net:443":true}}\n' "$DASHPORT" > "$T/ts.json"
OUT12=$("$FACTORY" doctor --check 12 --config "$CFG" 2>&1)
check "doctor 12: Funnel exposing the dashboard fails and says how to turn it off" "$(has "$OUT12" "FAIL 12 dashboard" && has "$OUT12" 'Funnel' && has "$OUT12" 'funnel --https=443 off'; echo $?)"
printf '{"Web":{"mac.tail1234.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:9"}}}}}\n' > "$T/ts.json"
OUT12=$("$FACTORY" doctor --check 12 --config "$CFG" 2>&1)
check "doctor 12: Tailscale serving something else fails and names the serve command" "$(has "$OUT12" "FAIL 12 dashboard" && has "$OUT12" 'tailscale serve --bg --https=443'; echo $?)"
echo '{}' > "$T/ts.json"
check "doctor 12: Tailscale not serving at all fails" "$(has "$("$FACTORY" doctor --check 12 --config "$CFG" 2>&1)" "FAIL 12 dashboard"; echo $?)"
touch "$T/ts-down"
check "doctor 12: tailscale failing (not running) fails" "$(has "$("$FACTORY" doctor --check 12 --config "$CFG" 2>&1)" "FAIL 12 dashboard.*signed in"; echo $?)"
rm -f "$T/ts-down"
yq -i 'del(.global.dashboard.tailscale_login)' "$REG"
check "doctor 12: a host without a login fails" "$(has "$("$FACTORY" doctor --check 12 --config "$CFG" 2>&1)" "FAIL 12 dashboard.*must both be set"; echo $?)"
yq -i 'del(.global.dashboard.tailscale_host)' "$REG"
unset FACTORY_TAILSCALE
check "doctor 12: the setting off: no Tailscale check" "$(has "$("$FACTORY" doctor --check 12 --config "$CFG" 2>&1)" "ok   12 dashboard"; echo $?)"

# doctor 12: the page was built from the source origin/main has now (BUL-43)
mkdir -p "$T/engine/scripts/dashboard/web"; echo '{}' > "$T/engine/scripts/dashboard/web/package.json"
git -C "$T/engine" add -A; git -C "$T/engine" commit -q -m web; git -C "$T/engine" push -q origin main
WANT=$(git -C "$T/engine" rev-parse origin/main:scripts/dashboard/web)
echo "0000000000000000000000000000000000000000 origin" > "$STATE/dashboard/build-source"
OUT=$("$FACTORY" doctor --check 12 --config "$CFG" 2>&1)
check "doctor 12: a page built from older source fails and prints the install command" "$(has "$OUT" 'FAIL +12 dashboard.*older source.*install-dashboard.sh'; echo $?)"
echo "$WANT origin" > "$STATE/dashboard/build-source"
OUT=$("$FACTORY" doctor --check 12 --config "$CFG" 2>&1)
check "doctor 12: ... and passes once the page is built from the current source" "$(has "$OUT" '^ok +12 dashboard.*current source'; echo $?)"
echo "tree tree" > "$STATE/dashboard/build-source"
OUT=$("$FACTORY" doctor --check 12 --config "$CFG" 2>&1)
check "doctor 12: a page built from a working tree fails and says so" "$(has "$OUT" 'FAIL +12 dashboard.*working tree'; echo $?)"
echo "$WANT origin" > "$STATE/dashboard/build-source"
tick
OUT=$("$FACTORY" doctor --config "$CFG" 2>&1); RC=$?
check "doctor: a full run passes with the dashboard page in place" "$RC"
finish_tests
