#!/bin/bash
# Cloud agent end-to-end run, local only (engine DESIGN 6, phase 3): `wrangler dev --local` with the CloudAgent Durable Object, a fake GitHub that plays
# a golden scenario, and simulated devices with real crypto (relay/scripts/cloud-e2e.ts): the Mac sleeps, the cloud agent takes the lease and
# polls GitHub, its event reaches a second device, then the agent is disabled and must leave nothing behind. Real time, about two minutes.
# Nothing is deployed, no Cloudflare login is needed, no Docker, and every directory is a throw-away under /tmp. The Mac app and its data are untouched
# (this run never reads WB_DATA_DIR, defaults or the app); to run the Mac-app flow of relay-e2e.sh against a cloud agent, enable the agent there by hand.
#   scripts/cloud-e2e.sh
# Why a separate script and not WB_E2E_AGENT=cloud in relay-e2e.sh: that script drives a Mac app and an agent *process* (its log, data directory and
# `leave` command); the cloud agent is a Durable Object inside wrangler dev and is enabled by the owner over the relay API, so none of those steps apply.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d /tmp/wb-cloud-e2e.XXXXXX)"
RELAY_PORT="${WB_E2E_RELAY_PORT:-8789}"; GH_PORT="${WB_E2E_GH_PORT:-9912}"
SECRET="e2e-$(openssl rand -hex 24)"
SEAL_KEY="$(openssl rand -base64 32)"
PIDS=(); PORTS_OWNED=0
export NO_PROXY="127.0.0.1,localhost" no_proxy="127.0.0.1,localhost"

kill_tree() { local c; for c in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$c"; done; kill "$1" 2>/dev/null; return 0; }
cleanup() {
  # only processes this run started, by pid
  for p in "${PIDS[@]:-}"; do [[ -n "$p" ]] && kill_tree "$p"; done
  (( PORTS_OWNED )) && for port in $RELAY_PORT $GH_PORT; do lsof -ti "tcp:$port" -sTCP:LISTEN 2>/dev/null | xargs kill 2>/dev/null; done
  echo "logs kept in $WORK"
}
trap cleanup EXIT

for port in $RELAY_PORT $GH_PORT; do
  if lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then echo "port $port is in use; set WB_E2E_RELAY_PORT / WB_E2E_GH_PORT"; exit 2; fi
done
PORTS_OWNED=1
echo "== fake GitHub on :$GH_PORT and wrangler dev (local) on :$RELAY_PORT"
(cd "$ROOT/relay" && exec npx tsx test/support/scenario-github.ts "$GH_PORT" ci-failure) >"$WORK/gh.log" 2>&1 & PIDS+=($!)
(cd "$ROOT/relay" && exec npx wrangler dev --local --port "$RELAY_PORT" --persist-to "$WORK/wrangler" \
  --var "WB_SETUP_SECRET:$SECRET" --var WB_CLOUD_AGENT:on --var "AGENT_SEAL_KEY:$SEAL_KEY" --var "WB_GITHUB_API:http://127.0.0.1:$GH_PORT") >"$WORK/relay.log" 2>&1 & PIDS+=($!)
up() { curl -fsS "http://127.0.0.1:$RELAY_PORT/v1/info" >/dev/null 2>&1; }
for ((i = 0; i < 90; i++)); do up && break; sleep 1; done
up || { echo "relay did not come up"; tail -20 "$WORK/relay.log"; exit 1; }
for ((i = 0; i < 20; i++)); do grep -q "scenario github on" "$WORK/gh.log" 2>/dev/null && break; sleep 1; done
grep -q "scenario github on" "$WORK/gh.log" || { echo "fake GitHub did not start"; exit 1; }
cd "$ROOT/relay" && npx tsx scripts/cloud-e2e.ts "http://127.0.0.1:$RELAY_PORT" "$SECRET" "http://127.0.0.1:$GH_PORT" "$WORK/wrangler" | tee "$WORK/e2e.log"
exit "${PIPESTATUS[0]}"
