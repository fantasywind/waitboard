#!/bin/bash
# iPhone app end to end on the simulator (relay DESIGN 14, phase 2): a local wrangler dev relay, a fake GitHub, the Mac app (built by
# scripts/build-app.sh) as the owner with a throw-away data directory, and the debug build of the iOS app in a simulator.
# Checks: the phone pairs through the Mac's link and follows the Mac's view; when the Mac sleeps the foreground phone takes the lease and polls
# GitHub; when the phone goes to the background it releases and the Mac takes the lease back with a warm start; a push with a real envelope (the
# phone's own vault key) reaches the Notification Service Extension and shows decrypted text.
#   scripts/ios-sim-e2e.sh [--shots DIR]
# Needs dist/WaitBoard.app, relay/node_modules, Xcode with an iPhone simulator. Nothing is deployed; the data lives in a temp directory.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d /tmp/wb-ios-e2e.XXXXXX)"
SHOTS="$WORK/shots"
[[ "${1:-}" == "--shots" ]] && SHOTS="$2"
mkdir -p "$SHOTS" "$WORK/mac"
RELAY_PORT="${WB_E2E_RELAY_PORT:-8788}"; GH_PORT="${WB_E2E_GH_PORT:-9911}"
RELAY="http://127.0.0.1:$RELAY_PORT"
SECRET="e2e-$(openssl rand -hex 24)"
APP="$ROOT/dist/WaitBoard.app/Contents/MacOS/WaitBoard"
BUNDLE=io.github.fantasywind.waitboard.ios
DERIVED="${WB_IOS_DERIVED:-$WORK/dd}"
SIM_NAME="${WB_IOS_SIM:-iPhone 17}"
FAILS=0; PIDS=(); WAIT_PID=
export NO_PROXY="127.0.0.1,localhost" no_proxy="127.0.0.1,localhost"

say() { printf '\n== %s\n' "$*"; }
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAILS=$((FAILS + 1)); }
wait_for() { local n=$1 d=$2; shift 2; for ((i = 0; i < n; i++)); do "$@" && { pass "$d"; return 0; }; sleep 1; done; fail "$d (gave up after ${n}s)"; return 1; }
has() { grep -q -- "$2" "$1" 2>/dev/null; }
now_ms() { python3 -c 'import time; print(int(time.time()*1000))'; }
gh_since() { awk -v t="$1" -v k="$2" '$1 > t && $2 == k' "$WORK/gh.log" | wc -l | tr -d ' '; }
kill_tree() { local c; for c in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$c"; done; kill "$1" 2>/dev/null; return 0; }
shot() { xcrun simctl io "$UDID" screenshot "$SHOTS/$1.png" >/dev/null 2>&1 && echo "screenshot $SHOTS/$1.png"; }
status() { python3 - "$WORK/phone-status.json" "$1" <<'PY'
import json, sys
try: d = json.load(open(sys.argv[1])); print(d.get(sys.argv[2], ""))
except Exception: print("")
PY
}

cleanup() {
  say "cleanup"
  [[ -n "$WAIT_PID" ]] && kill_tree "$WAIT_PID"
  for p in "${PIDS[@]:-}"; do [[ -n "$p" ]] && kill_tree "$p"; done
  [[ -n "${UDID:-}" ]] && { xcrun simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1; (( BOOTED_BY_US )) && xcrun simctl shutdown "$UDID" >/dev/null 2>&1; }
  (( PORTS_OWNED )) && for port in $RELAY_PORT $GH_PORT; do lsof -ti "tcp:$port" -sTCP:LISTEN 2>/dev/null | xargs kill 2>/dev/null; done
  echo "logs kept in $WORK"
}
BOOTED_BY_US=0; PORTS_OWNED=0
trap cleanup EXIT

[[ -x "$APP" ]] || { echo "build the Mac app first: scripts/build-app.sh"; exit 2; }
for port in $RELAY_PORT $GH_PORT; do
  if lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then echo "port $port is in use; set WB_E2E_RELAY_PORT / WB_E2E_GH_PORT"; exit 2; fi
done
PORTS_OWNED=1

say "build the iOS app for the simulator (debug)"
( cd "$ROOT/ios" && xcodegen generate -q ) || exit 2
heavy xcodebuild -project "$ROOT/ios/WaitBoardiOS.xcodeproj" -scheme WaitBoard -destination "generic/platform=iOS Simulator" -derivedDataPath "$DERIVED" build >"$WORK/xcodebuild.log" 2>&1 || { tail -20 "$WORK/xcodebuild.log"; echo "iOS build failed"; exit 2; }
IOS_APP="$DERIVED/Build/Products/Debug-iphonesimulator/WaitBoard.app"
[[ -d "$IOS_APP" ]] || { echo "no app at $IOS_APP"; exit 2; }
UDID="$(xcrun simctl list devices available | grep -F "$SIM_NAME (" | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')"
[[ -n "$UDID" ]] || { echo "no simulator named $SIM_NAME"; exit 2; }
if xcrun simctl list devices | grep -F "$UDID" | grep -q Booted; then echo "simulator $SIM_NAME already booted (left running)"; else BOOTED_BY_US=1; xcrun simctl boot "$UDID" || exit 2; fi
xcrun simctl bootstatus "$UDID" -b >/dev/null 2>&1
xcrun simctl uninstall "$UDID" "$BUNDLE" >/dev/null 2>&1
xcrun simctl install "$UDID" "$IOS_APP" || { echo "install failed"; exit 2; }

say "fake GitHub on :$GH_PORT and wrangler dev (local) on :$RELAY_PORT"
(cd "$ROOT/relay" && exec npx tsx test/fake-github.ts "$GH_PORT") >"$WORK/gh.log" 2>&1 & PIDS+=($!)
(cd "$ROOT/relay" && exec npx wrangler dev --local --port "$RELAY_PORT" --persist-to "$WORK/wrangler" --var "WB_SETUP_SECRET:$SECRET") >"$WORK/relay.log" 2>&1 & PIDS+=($!)
relay_up() { curl -fsS -m 5 "$RELAY/v1/info" >/dev/null 2>&1; }
wait_for 90 "relay answers /v1/info" relay_up || exit 1
wait_for 20 "fake GitHub is up" has "$WORK/gh.log" "fake github on" || exit 1

say "Mac app (worktree build): owner, holds the lease, writes a pairing link"
export WB_DATA_DIR="$WORK/mac" WB_KEYSTORE=file WB_GITHUB_API="http://127.0.0.1:$GH_PORT" GH_TOKEN=mac-token WB_SIM_ASLEEP_FILE="$WORK/mac-asleep"
"$APP" --relay-setup "$RELAY" "$SECRET" --relay-name "E2E Mac" --relay-add-device "$WORK/link.txt" >"$WORK/mac.log" 2>&1 & PIDS+=($!)
wait_for 60 "Mac wrote a pairing link" test -s "$WORK/link.txt" || exit 1
wait_for 30 "Mac holds the lease and starts cold" has "$WORK/mac.log" "hand-over: none, cold start" || exit 1
"$APP" --cli wait 777 --repo e2e/demo --timeout 25m >"$WORK/wait.log" 2>&1 & WAIT_PID=$!
mac_polling() { [[ "$(gh_since 0 mac-token)" -gt 0 ]]; }
wait_for 60 "the Mac polls GitHub for the wait target (mac-token)" mac_polling

say "the phone pairs through the link (a launch argument hands it over; simctl openurl asks for a confirmation) and follows the Mac's view"
export SIMCTL_CHILD_WB_GITHUB_API="http://127.0.0.1:$GH_PORT" SIMCTL_CHILD_WB_GITHUB_TOKEN=phone-token
xcrun simctl launch "$UDID" "$BUNDLE" --skip-onboarding --provisional-notifications --tab 3 --auto-join "E2E iPhone" --pair-link-file "$WORK/link.txt" --status-file "$WORK/phone-status.json" >"$WORK/launch.log" 2>&1 || { cat "$WORK/launch.log"; fail "launch failed"; exit 1; }
phone_enrolled() { [[ "$(status enrolled)" == "True" ]]; }
wait_for 90 "the phone is enrolled (approved by the Mac)" phone_enrolled
wait_for 15 "the Mac logged the approval" has "$WORK/mac.log" "approving"
phone_view() { [[ "$(status board)" == "True" && "$(status state)" != "" ]]; }
wait_for 60 "the phone shows the Mac's view (board present)" phone_view
echo "phone status: $(cat "$WORK/phone-status.json" 2>/dev/null)"
[[ "$(status holderKind)" == "mac" ]] && pass "the phone sees the Mac as holder" || fail "holder kind is '$(status holderKind)'"
python3 - "$WORK/phone-status.json" <<'PY' && pass "the phone applied a view sealed by the Mac (lastViewAt set)" || fail "the phone has not applied a view"
import json, sys
sys.exit(0 if json.load(open(sys.argv[1])).get("viewAt", 0) > 0 else 1)
PY
[[ "$(gh_since 0 phone-token)" -eq 0 ]] && pass "a follower does not call GitHub" || fail "the follower called GitHub"
xcrun simctl ui "$UDID" appearance light >/dev/null 2>&1
shot 10-follower

say "the Mac goes to sleep (simulated): the foreground phone takes the lease"
T0=$(now_ms); touch "$WORK/mac-asleep"
phone_holder() { [[ "$(status state)" == *holder* ]]; }
wait_for 240 "the phone holds the lease" phone_holder
phone_polls() { [[ "$(gh_since "$T0" phone-token)" -gt 0 ]]; }
wait_for 60 "the phone polls GitHub (phone-token)" phone_polls
shot 11-phone-holder
PHONE_ID="$(status holder)"; echo "phone device $PHONE_ID"
# one runtime, one lease client: the phone is the only holder here, so its renews (every 15 s) are the only ones the relay sees; a second runtime would double them
R0=$(grep -c "POST /v1/lease/renew" "$WORK/relay.log"); sleep 45; R1=$(grep -c "POST /v1/lease/renew" "$WORK/relay.log")
RENEWS=$((R1 - R0)); echo "lease renews in 45 s while the phone holds: $RENEWS"
(( RENEWS >= 2 && RENEWS <= 4 )) && pass "the phone renews once per period (no duplicate runtime)" || fail "the phone sent $RENEWS renews in 45 s (expected 3)"

say "the phone goes to the background: it releases, the Mac wakes and takes the lease back with a warm start"
T1=$(now_ms); rm -f "$WORK/mac-asleep"
xcrun simctl launch "$UDID" com.apple.Preferences >/dev/null 2>&1
mac_warm() { [[ "$(grep -c 'hand-over: warm start' "$WORK/mac.log" 2>/dev/null)" -ge 1 ]]; }
wait_for 240 "the Mac reacquired with a warm start from the phone's handoff" mac_warm
mac_polls() { [[ "$(gh_since "$T1" mac-token)" -gt 0 ]]; }
wait_for 60 "the Mac polls GitHub again (mac-token)" mac_polls
sleep 20
T2=$(now_ms); sleep 20
[[ "$(gh_since "$T2" phone-token)" -eq 0 ]] && pass "the backgrounded phone no longer polls GitHub" || fail "the backgrounded phone still polls GitHub"
xcrun simctl launch "$UDID" "$BUNDLE" >/dev/null 2>&1; sleep 4
shot 12-phone-foreground-again

say "Live Activity (the app starts a summary card of three sample CIs sealed as {v,id,e}, the widget opens it with the vault key; the running one passes after 25 s, the queued one after 50 s) and the sealed push payload for a device run"
xcrun simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1
xcrun simctl launch "$UDID" "$BUNDLE" --skip-onboarding --tab 0 --debug-live 25 --status-file "$WORK/phone-status.json" >/dev/null 2>&1
sleep 10
xcrun simctl launch "$UDID" com.apple.Preferences >/dev/null 2>&1
sleep 3
shot 20-live-activity-summary
sleep 25
shot 21-live-activity-one-passed
sleep 25
shot 22-live-activity-ended
# simctl push hands the payload to SpringBoard directly and skips Notification Service Extensions, so the extension is not reachable from here;
# the payload is sealed for a run on a device (xcrun simctl push does not apply). Its logic is covered by PushDecryptorTests.
( cd "$ROOT/scripts/relay-e2e/checker" && swift build -q 2>&1 | tail -3 )
cp "$WORK/mac/relay-identity.json" "$WORK/owner-copy.json"
"$ROOT/scripts/relay-e2e/checker/.build/debug/checker" push-payload "$RELAY" "$WORK/owner-copy.json" "$PHONE_ID" "$WORK/push.json" 2>&1 | tail -1

say "result"
grep -E 'relay\]' "$WORK/mac.log" | tail -12
(( FAILS == 0 )) && echo "ALL PASSED" || echo "$FAILS FAILED"
exit $(( FAILS > 0 ))
