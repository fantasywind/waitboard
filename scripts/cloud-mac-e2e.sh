#!/bin/bash
# The Mac app enabling the cloud agent, end to end and local only: `wrangler dev --local` (WB_CLOUD_AGENT=on, a test AGENT_SEAL_KEY), a fake GitHub, and the
# real Mac app (dist/WaitBoard.app) as owner. The app registers the cloud agent with the new client (keys made in the app, vault wrap, owner-signed approval,
# bundle with a fake token); the Mac "goes to sleep", the CloudAgent Durable Object takes the lease and polls the fake GitHub with the token the app sent, a
# `waitboard wait` finishes through it; then the app turns the agent off (vault rotation) and it must stop polling. Nothing is deployed, no login is needed,
# every directory is a throw-away under /tmp, and the app runs with its own data directory (WB_DATA_DIR: separate defaults and key store).
#   scripts/cloud-mac-e2e.sh        (needs dist/WaitBoard.app from scripts/build-app.sh, and relay/node_modules)
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d /tmp/wb-cloudmac.XXXXXX)"
RELAY_PORT="${WB_E2E_RELAY_PORT:-8790}"; GH_PORT="${WB_E2E_GH_PORT:-9913}"
RELAY="http://127.0.0.1:$RELAY_PORT"
SECRET="e2e-$(openssl rand -hex 24)"
SEAL_KEY="$(openssl rand -base64 32)"
APP="$ROOT/dist/WaitBoard.app/Contents/MacOS/WaitBoard"
TOKEN="agent-token"            # a fake token; the fake GitHub logs which token asked
FAILS=0; PIDS=(); PORTS_OWNED=0
export NO_PROXY="127.0.0.1,localhost" no_proxy="127.0.0.1,localhost"

say() { printf '\n== %s\n' "$*"; }
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAILS=$((FAILS + 1)); }
wait_for() { local n=$1 d=$2; shift 2; for ((i = 0; i < n; i++)); do "$@" && { pass "$d"; return 0; }; sleep 1; done; fail "$d (gave up after ${n}s)"; return 1; }
has() { grep -q -- "$2" "$1" 2>/dev/null; }
gh_since() { awk -v t="$1" -v k="$2" '$1 > t && $2 == k' "$WORK/gh.log" | wc -l | tr -d ' '; }
now_ms() { python3 -c 'import time; print(int(time.time()*1000))'; }
kill_tree() { local c; for c in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$c"; done; kill "$1" 2>/dev/null; return 0; }
cleanup() {
  say "cleanup"
  [[ -n "${WAIT_PID:-}" ]] && kill_tree "$WAIT_PID"
  for p in "${PIDS[@]:-}"; do [[ -n "$p" ]] && kill_tree "$p"; done
  (( PORTS_OWNED )) && for port in $RELAY_PORT $GH_PORT; do lsof -ti "tcp:$port" -sTCP:LISTEN 2>/dev/null | xargs kill 2>/dev/null; done
  echo "logs kept in $WORK"
}
trap cleanup EXIT

[[ -x "$APP" ]] || { echo "build the app first: scripts/build-app.sh"; exit 2; }
for port in $RELAY_PORT $GH_PORT; do
  if lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then echo "port $port is in use; set WB_E2E_RELAY_PORT / WB_E2E_GH_PORT"; exit 2; fi
done
PORTS_OWNED=1
mkdir -p "$WORK/mac"
( cd "$ROOT/scripts/relay-e2e/checker" && swift build -q 2>&1 | tail -3 )
CHECK="$ROOT/scripts/relay-e2e/checker/.build/debug/checker"
[[ -x "$CHECK" ]] || { echo "the checker was not built"; exit 2; }

say "fake GitHub on :$GH_PORT and wrangler dev (local) on :$RELAY_PORT"
(cd "$ROOT/relay" && exec npx tsx test/fake-github.ts "$GH_PORT") >"$WORK/gh.log" 2>&1 & PIDS+=($!)
(cd "$ROOT/relay" && exec npx wrangler dev --local --port "$RELAY_PORT" --persist-to "$WORK/wrangler" \
  --var "WB_SETUP_SECRET:$SECRET" --var WB_CLOUD_AGENT:on --var "AGENT_SEAL_KEY:$SEAL_KEY" --var "WB_GITHUB_API:http://127.0.0.1:$GH_PORT") >"$WORK/relay.log" 2>&1 & PIDS+=($!)
relay_up() { curl -fsS "$RELAY/v1/info" >/dev/null 2>&1; }
wait_for 90 "relay answers /v1/info" relay_up || exit 1
wait_for 20 "fake GitHub is up" has "$WORK/gh.log" "fake github on" || exit 1
curl -fsS "$RELAY/v1/info" | grep -q '"cloudAgent":true' && pass "the relay reports features.cloudAgent=true" || fail "info does not report the cloud agent"

say "Mac app: set up the owner and turn the cloud agent on (the token comes from a file, as the dialog would hand it over)"
printf '%s' "$TOKEN" >"$WORK/token.txt"
export WB_DATA_DIR="$WORK/mac" WB_KEYSTORE=file WB_GITHUB_API="http://127.0.0.1:$GH_PORT" GH_TOKEN=mac-token WB_SIM_ASLEEP_FILE="$WORK/mac-asleep"
"$APP" --relay-setup "$RELAY" "$SECRET" --relay-name "E2E Mac" --relay-enable-cloud "$WORK/token.txt" --relay-accept-cloud-trust --relay-disable-cloud-on "$WORK/disable-now" >"$WORK/mac.log" 2>&1 & PIDS+=($!)
MAC_PID=$!
wait_for 60 "Mac holds the lease" has "$WORK/mac.log" "hand-over: none, cold start" || exit 1
wait_for 60 "the app sent the cloud agent bundle" has "$WORK/mac.log" "enabling the cloud agent" || exit 1
cloud_on() { "$CHECK" cloud "$RELAY" "$WORK/mac/relay-identity.json" 2>&1 | tee "$WORK/cloud.log" | grep -q "enabled=true.*epoch=1 devices=[a-z2-7]\{8\}:active"; }
wait_for 30 "the relay reports the cloud agent enabled, with one active agent-cf device (checked as the Mac)" cloud_on
AGENT_ID_PREFIX="$(sed -n 's/.*devices=\([a-z2-7]\{8\}\):active.*/\1/p' "$WORK/cloud.log" | head -1)"
cat "$WORK/cloud.log"

say "the Mac polls first; a wait is forwarded; then the Mac sleeps and the cloud agent takes over"
"$APP" --cli wait 777 --repo e2e/demo --timeout 25m >"$WORK/wait.log" 2>&1 & WAIT_PID=$!
mac_polling() { [[ "$(gh_since 0 mac-token)" -gt 0 ]]; }
wait_for 60 "the Mac holder polls GitHub for the wait target (mac-token)" mac_polling
T0=$(now_ms); touch "$WORK/mac-asleep"
agent_polls() { [[ "$(gh_since "$T0" "$TOKEN")" -gt 0 ]]; }
wait_for 180 "the cloud agent polls the fake GitHub with the token the app sent ($TOKEN)" agent_polls
cloud_state() { "$CHECK" cloud "$RELAY" "$WORK/mac/relay-identity.json" 2>&1 | tee "$WORK/cloud2.log" | grep -q "state=running"; }
wait_for 30 "the relay reports the cloud agent running" cloud_state

say "the token and the agent's keys are not kept by the app"
for f in "$WORK"/mac/* "$WORK/mac.log"; do [[ -f "$f" ]] && grep -q "$TOKEN" "$f" 2>/dev/null && fail "the token is in $f"; done
[[ "$(grep -rl "$TOKEN" "$WORK/mac" 2>/dev/null | wc -l | tr -d ' ')" == 0 ]] && pass "the token is in no file of the app's data directory or its log" || fail "the token was written to the app's data directory"
for d in $(defaults domains 2>/dev/null | tr ',' '\n' | grep "io.github.fantasywind.waitboard.iso-"); do
  defaults read "${d// /}" 2>/dev/null | grep -q "$TOKEN" && fail "the token is in the app's defaults ($d)"
done
pass "the token is not in the isolated defaults"

say "the wait finishes through the cloud agent"
curl -fsS -X POST "http://127.0.0.1:$GH_PORT/__complete" >/dev/null
wait "$WAIT_PID" 2>/dev/null; WAIT_RC=$?; WAIT_PID=
[[ $WAIT_RC -eq 0 ]] && pass "waitboard wait exited 0 (success)" || fail "waitboard wait exited $WAIT_RC: $(tail -2 "$WORK/wait.log")"

say "the app turns the cloud agent off"
T1=$(now_ms); touch "$WORK/disable-now"
wait_for 30 "the app asked to turn the agent off" has "$WORK/mac.log" "turning the cloud agent off"
cloud_off() { "$CHECK" cloud "$RELAY" "$WORK/mac/relay-identity.json" 2>&1 | tee "$WORK/cloud3.log" | grep -q "enabled=false state=off epoch=2 devices=.*:revoked"; }
wait_for 60 "the relay reports the agent disabled, its device revoked and the vault key rotated to epoch 2" cloud_off
cat "$WORK/cloud3.log"
sleep 25
[[ "$(gh_since "$T1" "$TOKEN")" -le 2 ]] && pass "the cloud agent stopped polling GitHub" || fail "the agent kept polling after it was turned off ($(gh_since "$T1" "$TOKEN") requests)"
"$CHECK" api "$RELAY" "$WORK/mac/relay-identity.json" | grep -q "^OK" && pass "the Mac is still accepted by the relay after the rotation" || fail "the Mac was refused after turning the agent off"

say "result"
(( FAILS == 0 )) && echo "ALL PASSED" || echo "$FAILS FAILED"
exit $(( FAILS > 0 ))
