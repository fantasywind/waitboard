#!/bin/bash
# Relay end-to-end run (relay DESIGN 14, phase 1a item 7): wrangler dev (local), the Mac app as owner, the agent, hand-overs
# both ways, `waitboard wait`, an event from the holder, and the revocation of the agent (the agent signs a leave declaration, the Mac
# verifies it and rotates, the revoked agent cannot open the new view; a relay that flags an honest device revokes nothing). Nothing is deployed, no login is needed, and the data directories are throw-away.
#   [WB_E2E_AGENT=swift|node] [WB_E2E_UPGRADE=1] scripts/relay-e2e.sh [--docker] [--keep-image]
# Default: the agent runs natively on this Mac (its data in the work directory). No Docker. WB_E2E_AGENT picks which agent: `swift` (default) is the
# `waitboard-agent` that `swift build` makes, `node` is the bundle of packages/agent (`npm -w @waitboard/agent run bundle`). Both run the same steps and checks.
# The Docker container name is WB_E2E_CONTAINER (it used to be WB_E2E_AGENT).
# WB_E2E_UPGRADE=1 (native only): the agent starts as the Swift build and, after the first hand-over, is stopped and replaced by the Node build on the same
# data directory with no pairing link. It must keep its identity, trust and receiver records and history, and carry on (the later steps run against it).
# --docker: the agent runs in a container built from docker/Dockerfile.agent (what ships), reaching the host as host.docker.internal; use it before a
# release. --keep-image keeps that image afterwards. Both modes run the same steps and checks.
# Needs dist/WaitBoard.app (scripts/build-app.sh), node (relay/node_modules), and docker only with --docker.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d /tmp/wb-e2e.XXXXXX)"
RELAY_PORT="${WB_E2E_RELAY_PORT:-8788}"; GH_PORT="${WB_E2E_GH_PORT:-9911}"
RELAY="http://127.0.0.1:$RELAY_PORT"
SECRET="e2e-$(openssl rand -hex 24)"
APP="${WB_E2E_APP:-$ROOT/dist/WaitBoard.app/Contents/MacOS/WaitBoard}"
AGENT_KIND="${WB_E2E_AGENT:-swift}"; UPGRADE="${WB_E2E_UPGRADE:-0}"
[[ "$AGENT_KIND" == swift || "$AGENT_KIND" == node ]] || { echo "WB_E2E_AGENT must be swift or node"; exit 64; }
(( UPGRADE )) && AGENT_KIND=swift   # an upgrade starts from the Swift agent
IMAGE="${WB_E2E_IMAGE:-waitboard-agent:e2e}"; AGENT="${WB_E2E_CONTAINER:-wb-e2e-agent}"; VOLUME="${WB_E2E_VOLUME:-wb-e2e-agent-data}"
KEEP_IMAGE=0; DOCKER=0
for a in "$@"; do
  case "$a" in
    --docker) DOCKER=1 ;;
    --keep-image) KEEP_IMAGE=1 ;;
    *) echo "usage: scripts/relay-e2e.sh [--docker] [--keep-image]"; exit 64 ;;
  esac
done
AGENT_DATA="$WORK/agent-data"          # native mode: the agent's data directory
FAILS=0; PIDS=(); PORTS_OWNED=0
export NO_PROXY="127.0.0.1,localhost,host.docker.internal" no_proxy="127.0.0.1,localhost,host.docker.internal"

say() { printf '\n== %s\n' "$*"; }
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAILS=$((FAILS + 1)); }
# wait_for <seconds> <description> <command...>: poll until the command succeeds
wait_for() { local n=$1 d=$2; shift 2; for ((i = 0; i < n; i++)); do "$@" && { pass "$d"; return 0; }; sleep 1; done; fail "$d (gave up after ${n}s)"; return 1; }
has() { grep -q -- "$2" "$1" 2>/dev/null; }
count() { grep -c -- "$2" "$1" 2>/dev/null || true; }
# The agent, in either mode: its log, a copy of its data directory, its status file, `leave`.
AGENT_LOGF="$WORK/agent.log"; AGENT_PID=
agent_log() { if (( DOCKER )); then docker logs "$AGENT" 2>&1; else cat "$AGENT_LOGF" 2>/dev/null; fi; }
alive() { local st; st="$(ps -o stat= -p "$1" 2>/dev/null)"; [[ -n "$st" && "$st" != Z* ]]; }
agent_copy() { if (( DOCKER )); then docker cp "$AGENT:/data/." "$1" >/dev/null 2>&1; else mkdir -p "$1" && cp -R "$AGENT_DATA/." "$1"; fi; }
agent_status() { if (( DOCKER )); then docker exec "$AGENT" cat /data/agent-status.json; else cat "$AGENT_DATA/agent-status.json"; fi; }
agent_leave() { if (( DOCKER )); then docker exec "$AGENT" "${AGENT_EXEC[@]}" leave 2>&1; else agent_env "${AGENT_CMD[@]}" leave 2>&1; fi; }
# a clean environment for the native agent: nothing of the Mac app's WB_* settings leaks in
agent_env() { env -i PATH="$PATH" HOME="$WORK/agent-home" NO_PROXY="$NO_PROXY" no_proxy="$NO_PROXY" WB_DATA_DIR="$AGENT_DATA" GH_TOKEN=agent-token WB_GITHUB_API="http://127.0.0.1:$GH_PORT" WB_AGENT_NAME=e2e-agent "$@"; }
# requests the fake GitHub saw from <token> after <ms>
gh_since() { awk -v t="$1" -v k="$2" '$1 > t && $2 == k' "$WORK/gh.log" | wc -l | tr -d ' '; }
now_ms() { python3 -c 'import time; print(int(time.time()*1000))'; }

kill_tree() { local c; for c in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$c"; done; kill "$1" 2>/dev/null; return 0; }

cleanup() {
  say "cleanup"
  # only processes this run started, by pid (a child's pid is found through its parent's, never by name)
  [[ -n "${WAIT_PID:-}" ]] && kill_tree "$WAIT_PID"
  for p in "${PIDS[@]:-}"; do [[ -n "$p" ]] && kill_tree "$p"; done
  # only after the ports were checked free at the start: whatever listens there now is ours
  (( PORTS_OWNED )) && for port in $RELAY_PORT $GH_PORT; do lsof -ti "tcp:$port" -sTCP:LISTEN 2>/dev/null | xargs kill 2>/dev/null; done
  if (( DOCKER )); then
    docker rm -f "$AGENT" >/dev/null 2>&1; docker volume rm "$VOLUME" >/dev/null 2>&1
    (( KEEP_IMAGE )) || docker rmi "$IMAGE" >/dev/null 2>&1
  fi
  echo "logs kept in $WORK"
}
trap cleanup EXIT

(( UPGRADE && DOCKER )) && { echo "WB_E2E_UPGRADE is for the native agent"; exit 64; }
[[ -x "$APP" ]] || { echo "build the app first: scripts/build-app.sh"; exit 2; }
mkdir -p "$WORK/mac" "$WORK/agent-home"
# never talk to, or stop, a service this run did not start
for port in $RELAY_PORT $GH_PORT; do
  if lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then echo "port $port is in use; set WB_E2E_RELAY_PORT / WB_E2E_GH_PORT"; exit 2; fi
done
PORTS_OWNED=1
if (( DOCKER )); then
  docker rm -f "$AGENT" >/dev/null 2>&1; docker volume rm "$VOLUME" >/dev/null 2>&1   # left over from an aborted run
  if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    say "build the agent image"; docker build -q -f "$ROOT/docker/Dockerfile.agent$([[ $AGENT_KIND == node ]] && echo -node)" -t "$IMAGE" "$ROOT" >/dev/null || { echo "image build failed"; exit 2; }
  fi
else
  if [[ "$AGENT_KIND" == swift ]] || (( UPGRADE )); then
    say "build the native Swift agent"
    ( cd "$ROOT" && swift build -q --product waitboard-agent 2>&1 | tail -3 )
    AGENT_BIN="$(cd "$ROOT" && swift build --product waitboard-agent --show-bin-path)/waitboard-agent"
    [[ -x "$AGENT_BIN" ]] || { echo "waitboard-agent was not built"; exit 2; }
    SWIFT_CMD=("$AGENT_BIN")
  fi
  if [[ "$AGENT_KIND" == node ]] || (( UPGRADE )); then
    say "bundle the Node agent"
    ( cd "$ROOT" && npm -w @waitboard/agent run bundle 2>&1 | tail -3 )
    NODE_CMD=(node "$ROOT/packages/agent/dist/waitboard-agent.mjs")
    [[ -f "${NODE_CMD[1]}" ]] || { echo "the Node agent was not bundled"; exit 2; }
  fi
  if [[ "$AGENT_KIND" == node ]]; then AGENT_CMD=("${NODE_CMD[@]}"); else AGENT_CMD=("${SWIFT_CMD[@]}"); fi
fi
# what `docker exec` runs for `leave` in the container (Swift: the binary on PATH; Node: the bundle in the distroless image)
if [[ "$AGENT_KIND" == node ]]; then AGENT_EXEC=(/nodejs/bin/node /app/waitboard-agent.mjs); else AGENT_EXEC=(waitboard-agent); fi

say "fake GitHub on :$GH_PORT and wrangler dev (local) on :$RELAY_PORT"
(cd "$ROOT/relay" && exec npx tsx test/fake-github.ts "$GH_PORT") >"$WORK/gh.log" 2>&1 & PIDS+=($!)
(cd "$ROOT/relay" && exec npx wrangler dev --local --port "$RELAY_PORT" --persist-to "$WORK/wrangler" --var "WB_SETUP_SECRET:$SECRET") >"$WORK/relay.log" 2>&1 & PIDS+=($!)
relay_up() { curl -fsS "$RELAY/v1/info" >/dev/null 2>&1; }
wait_for 90 "relay answers /v1/info" relay_up || exit 1
wait_for 20 "fake GitHub is up" has "$WORK/gh.log" "fake github on" || exit 1

say "Mac app: set up the owner and open a pairing"
export WB_DATA_DIR="$WORK/mac" WB_KEYSTORE=file WB_GITHUB_API="http://127.0.0.1:$GH_PORT" GH_TOKEN=mac-token WB_SIM_ASLEEP_FILE="$WORK/mac-asleep"
"$APP" --relay-setup "$RELAY" "$SECRET" --relay-name "E2E Mac" --relay-add-device "$WORK/link.txt" >"$WORK/mac.log" 2>&1 & PIDS+=($!)
wait_for 60 "Mac wrote a pairing link" test -s "$WORK/link.txt" || exit 1
wait_for 30 "Mac holds the lease and starts cold" has "$WORK/mac.log" "hand-over: none, cold start" || exit 1
MAC_ID="$(python3 -c "import json;print(json.load(open('$WORK/mac/relay.json'))['device'])" 2>/dev/null)"
echo "mac device $MAC_ID"

if (( DOCKER )); then say "Docker agent pairs through the same link (the relay address is rewritten for the container)"; else say "native agent pairs through the same link"; fi
if (( DOCKER )); then
LINK="$(python3 - "$WORK/link.txt" "$GH_PORT" "$RELAY_PORT" <<'PY'
import sys, urllib.parse as u
link = open(sys.argv[1]).read().strip()
q = u.urlparse(link); p = u.parse_qs(q.query)
p['u'] = ['http://host.docker.internal:' + sys.argv[3]]
print(u.urlunparse(q._replace(query=u.urlencode({k: v[0] for k, v in p.items()}))))
PY
)"
docker volume create "$VOLUME" >/dev/null
docker run -d --name "$AGENT" --add-host host.docker.internal:host-gateway -v "$VOLUME:/data" \
  -e WB_PAIRING_LINK="$LINK" -e WB_ALLOW_HTTP_HOSTS=host.docker.internal -e GH_TOKEN=agent-token -e "WB_GITHUB_API=http://host.docker.internal:$GH_PORT" -e WB_AGENT_NAME=e2e-agent "$IMAGE" >/dev/null
else
mkdir -p "$AGENT_DATA"
LINK="$(cat "$WORK/link.txt")"
agent_env WB_PAIRING_LINK="$LINK" "${AGENT_CMD[@]}" run >"$AGENT_LOGF" 2>&1 & AGENT_PID=$!; PIDS+=($!)
fi
agent_paired() { agent_log | grep -q "paired as"; }
wait_for 90 "agent paired" agent_paired || exit 1
mac_approved() { has "$WORK/mac.log" "approving"; }
wait_for 20 "Mac approved the claim" mac_approved
agent_running() { agent_log | grep -q "running against"; }
wait_for 30 "agent runs" agent_running

say "waitboard wait on the Mac (forwarded through the relay when the Mac is not the holder)"
"$APP" --cli wait 777 --repo e2e/demo --timeout 25m >"$WORK/wait.log" 2>&1 & WAIT_PID=$!
mac_polling() { [[ "$(gh_since 0 mac-token)" -gt 0 ]]; }
wait_for 60 "the Mac holder polls GitHub for the wait target (mac-token)" mac_polling

say "hand-over 1: the Mac goes to sleep (simulated), the agent takes over with the handoff"
T0=$(now_ms); touch "$WORK/mac-asleep"
agent_warm() { agent_log | grep -q "hand-over: warm start"; }
wait_for 180 "agent acquired with a warm start from the Mac's handoff" agent_warm
agent_polls() { [[ "$(gh_since "$T0" agent-token)" -gt 0 ]]; }
wait_for 60 "the agent polls GitHub (agent-token)" agent_polls
has "$WORK/mac.log" "lease lost" && pass "Mac logged the lease change" || fail "Mac did not log a lease change"

if (( UPGRADE )); then
  say "upgrade: stop the Swift agent, start the Node agent on the same data directory (no pairing link)"
  key_state() { python3 - "$AGENT_DATA/identity.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print(json.dumps({k: d[k] for k in sorted(d) if k in ("signKey", "kxKey", "config") or k.startswith("vault.")}, sort_keys=True))
PY
  }
  names() { python3 -c "import json,sys;print(' '.join(sorted(json.load(open(sys.argv[1])))))" "$AGENT_DATA/identity.json"; }
  hist() { for t in job_samples run_samples notified usage_events runner_counts backfill_runs; do printf '%s=%s ' "$t" "$(sqlite3 "$AGENT_DATA/history.sqlite" "select count(*) from $t")"; done; echo; }
  BEFORE_KEYS="$(key_state)"; BEFORE_HIST="$(hist)"; BEFORE_NAMES="$(names)"
  BEFORE_ID="$(python3 -c "import json;print(json.load(open('$AGENT_DATA/agent-status.json'))['deviceId'])")"
  echo "Swift agent: device $BEFORE_ID; store names: $BEFORE_NAMES"; echo "history before: $BEFORE_HIST"
  kill_tree "$AGENT_PID"
  swift_gone() { ! alive "$AGENT_PID" && [[ -z "$(pgrep -P "$AGENT_PID" 2>/dev/null)" ]]; }
  wait_for 15 "the Swift agent exited after releasing the lease" swift_gone
  T0=$(now_ms)
  AGENT_LOGF="$WORK/agent-node.log"; AGENT_CMD=("${NODE_CMD[@]}")
  agent_env "${AGENT_CMD[@]}" run >"$AGENT_LOGF" 2>&1 & AGENT_PID=$!; PIDS+=($!)
  wait_for 30 "the Node agent runs" agent_running
  agent_log | grep -q "paired as" && fail "the Node agent paired again" || pass "the Node agent did not pair again (no WB_PAIRING_LINK, the stored enrollment was used)"
  [[ "$(key_state)" == "$BEFORE_KEYS" ]] && pass "identity, config and vault key are unchanged in identity.json" || fail "identity.json changed: $(key_state) vs $BEFORE_KEYS"
  echo "store names after: $(names)"
  for n in $BEFORE_NAMES; do case " $(names) " in *" $n "*) ;; *) fail "the store lost $n";; esac; done
  wait_for 180 "the Node agent took the lease with a warm start from the Swift agent's handoff" agent_warm
  wait_for 60 "the Node agent polls GitHub (agent-token)" agent_polls
  AFTER_ID="$(python3 -c "import json;print(json.load(open('$AGENT_DATA/agent-status.json'))['deviceId'])")"
  [[ "$AFTER_ID" == "$BEFORE_ID" ]] && pass "same device id in the status file ($AFTER_ID)" || fail "device id changed: $BEFORE_ID -> $AFTER_ID"
  echo "history after: $(hist)"
  hist_kept() { python3 - "$BEFORE_HIST" "$(hist)" <<'PY'
import sys
a = dict(x.split("=") for x in sys.argv[1].split()); b = dict(x.split("=") for x in sys.argv[2].split())
sys.exit(0 if all(int(b[k]) >= int(v) for k, v in a.items()) else 1)
PY
  }
  hist_kept && pass "history.sqlite kept every row (no table shrank)" || fail "history.sqlite lost rows"
  sqlite3 "$AGENT_DATA/history.sqlite" "select 1 from kv limit 1" >/dev/null 2>&1 && pass "the Node agent added its kv table next to the Swift tables" || fail "no kv table"
fi

say "events: the holder (agent) posts an event, the follower (Mac) must receive it"
agent_copy "$WORK/agent-copy"
# the status file is written after the tick that acquired the lease, while the log line and the first poll come during it:
# read the epoch only once the file itself says holder (it may still show the follower state of the tick before)
agent_status_holder() { agent_status 2>/dev/null | python3 -c 'import json,sys;d=json.load(sys.stdin);sys.exit(0 if d["leaseState"]=="holder" and d["leaseEpoch"]>0 else 1)'; }
wait_for 15 "the agent's status file reports the held lease" agent_status_holder
EPOCH="$(agent_status | python3 -c 'import json,sys;print(json.load(sys.stdin)["leaseEpoch"])')"
( cd "$ROOT/scripts/relay-e2e/checker" && swift build -q 2>&1 | tail -3 )
CHECK="$ROOT/scripts/relay-e2e/checker/.build/debug/checker"
"$CHECK" event "$RELAY" "$WORK/agent-copy/identity.json" "$MAC_ID" "$EPOCH" 2>&1 | tee "$WORK/event.log"
tail -3 "$WORK/relay.log"
mac_event() { has "$WORK/mac.log" "\] event .* from "; }
wait_for 30 "Mac (follower) received and opened the holder's event" mac_event

say "shared preferences: a follower ticks \"notify me when done\" for one of two pull requests, the holder (the agent) plans its notices with it"
# the Mac's own identity acts as the follower here (the Mac is asleep, simulated): its device wants "CI passed" only for the marked pull requests
cp "$WORK/mac/relay-identity.json" "$WORK/owner-copy0.json"
"$CHECK" watch "$RELAY" "$WORK/owner-copy0.json" 2>&1 | tee "$WORK/watch.log"
grep -q "^WATCH" "$WORK/watch.log" && pass "the follower published a manifest (two sessions, scope marked)" || fail "the manifest was not published"
holder_watches() { grep -Eq "graphql-pr agent-token 12,13$" "$WORK/gh.log"; }
wait_for 150 "the holder asks GitHub about the pull requests of the other device's manifest (agent-token)" holder_watches
"$CHECK" mark "$RELAY" "$WORK/owner-copy0.json" "e2e/demo#12" 2>&1 | tee "$WORK/mark.log"
grep -q "^MARKED  e2e/demo#12" "$WORK/mark.log" && pass "the follower's tick reached the relay" || fail "the tick did not reach the relay"
holder_marks() { agent_log | grep -Eq "shared preferences version [0-9]+ (applied|taken from the relay) \(markedTargets\)"; }
wait_for 60 "the holder read the marks from the relay" holder_marks
agent_log | grep "shared preferences" | grep -q "e2e/demo" && fail "the agent log names a repository" || pass "the agent log carries field names only"
mac_marks() { has "$WORK/mac.log" "shared preferences version [0-9]* applied (markedTargets)"; }
wait_for 60 "the sleeping Mac (a follower) saw the same version" mac_marks
curl -fsS -X POST "http://127.0.0.1:$GH_PORT/__complete-pr" >/dev/null
"$CHECK" notices "$RELAY" "$WORK/owner-copy0.json" 50 2>&1 | tee "$WORK/notices.log"
grep -q "^NOTICE .*e2e/demo#12" "$WORK/notices.log" && pass "the follower got the \"passed\" notice of the pull request it marked" || fail "no notice for the marked pull request"
grep -q "^NOTICE .*e2e/demo#13" "$WORK/notices.log" && fail "the follower got a notice for the pull request it did not mark" || pass "no notice for the pull request that was not marked"

say "hand-over 2: the Mac wakes up and takes the lease back"
T1=$(now_ms); rm -f "$WORK/mac-asleep"
mac_warm() { [[ "$(count "$WORK/mac.log" 'hand-over: warm start')" -ge 1 ]]; }
wait_for 240 "Mac reacquired with a warm start from the agent's handoff" mac_warm
mac_polls() { [[ "$(gh_since "$T1" mac-token)" -gt 0 ]]; }
wait_for 60 "the Mac polls GitHub again (mac-token)" mac_polls

say "pairing before the revocation: a second device joins, approved by the Mac (a copy of the Mac's key store acts as the approver)"
( cd "$ROOT/scripts/relay-e2e/checker" && swift build -q 2>&1 | tail -3 )
cp "$WORK/mac/relay-identity.json" "$WORK/owner-copy1.json"
"$CHECK" join "$RELAY" "$WORK/owner-copy1.json" "$WORK/n1.json" 2>&1 | tee "$WORK/join1.log"
grep -q "^JOINED .* at epoch 1" "$WORK/join1.log" && pass "a second device joined at vault epoch 1" || fail "the second device could not join"

say "revocation: the agent leaves with a signed declaration, the relay asks for a rotation, the Mac verifies the declaration and rotates"
agent_copy "$WORK/agent-stale"
agent_leave | tee "$WORK/leave.log"
AGENT_ID="$("$CHECK" id "$WORK/agent-stale/identity.json")"; echo "agent device $AGENT_ID"; [[ -n "$AGENT_ID" ]] || fail "could not read the agent id"
"$CHECK" leave "$RELAY" "$WORK/mac/relay-identity.json" "$AGENT_ID" 2>&1 | tee "$WORK/leave-decl.log"
grep -q "^LEAVE   declared at vault epoch 1; revoked flag: true; signature verifies: true" "$WORK/leave-decl.log" && pass "the relay lists the agent's signed leave declaration and it verifies" || fail "no valid leave declaration is listed for the agent"
mac_rotated() { has "$WORK/mac.log" "vault rotated to epoch 2"; }
wait_for 60 "Mac rotated the vault to epoch 2 after verifying the agent's declaration" mac_rotated
STATUS="$(curl -fsS "$RELAY/v1/info")"; echo "info: $STATUS"
new_view() { "$CHECK" view "$RELAY" "$WORK/mac/relay-identity.json" "$WORK/agent-stale/identity.json" 2>&1 | tee "$WORK/view.log" | grep -q "vaultEpoch 2"; }
wait_for 90 "the Mac published a view sealed under epoch 2" new_view
grep -q "^OPEN .*mac/relay-identity.json" "$WORK/view.log" && pass "the Mac opens the new view" || fail "the Mac cannot open the new view"
grep -q "^CLOSED .*agent-stale" "$WORK/view.log" && pass "the revoked agent cannot decrypt the new view" || fail "the revoked agent still opens the new view"
"$CHECK" api "$RELAY" "$WORK/agent-stale/identity.json" | tee "$WORK/api.log"
grep -q "revoked" "$WORK/api.log" && pass "the revoked agent is refused by the relay (revoked)" || fail "the relay still serves the revoked agent"
cat "$WORK/view.log"

say "chained attestation: the device that joined earlier follows epoch 2 from its own epoch 1, and learns the agent is revoked"
"$CHECK" follow "$RELAY" "$WORK/n1.json" "$AGENT_ID" 2>&1 | tee "$WORK/follow1.log"
grep -q "^CAUGHT" "$WORK/follow1.log" && pass "the rotation signed by the Mac was accepted through the chain" || fail "the chain was not accepted"
grep -q "^EPOCH   vault epoch 2" "$WORK/follow1.log" && pass "the second device is on vault epoch 2" || fail "the second device did not reach epoch 2"
grep -q "^REVOKED .*: true" "$WORK/follow1.log" && pass "it learned the agent's revocation from the chain although the relay hid the flag" || fail "the revocation was not learned"
grep -q "^TRUSTS  .*: false" "$WORK/follow1.log" && pass "it does not trust the revoked agent" || fail "it trusts the revoked agent"

say "pairing after the revocation, with a relay that drops every revoked flag from the device list"
cp "$WORK/mac/relay-identity.json" "$WORK/owner-copy2.json"
"$CHECK" join "$RELAY" "$WORK/owner-copy2.json" "$WORK/n2.json" 2>&1 | tee "$WORK/join2.log"
grep -q "^JOINED .* at epoch 2" "$WORK/join2.log" && pass "a new device joined at vault epoch 2" || fail "the new device could not join"
"$CHECK" follow "$RELAY" "$WORK/n2.json" "$AGENT_ID" 2>&1 | tee "$WORK/follow2.log"
grep -q "^LIST .*revokedFlag=false approval=true" "$WORK/follow2.log" && pass "the tampered list shows the agent as active with its Mac-signed approval" || fail "the tampering did not take effect (test is void)"
grep -q "^REVOKED .*: true" "$WORK/follow2.log" && pass "the new device knows the agent is revoked (from the signed approval)" || fail "the new device does not know the revocation"
grep -q "^TRUSTS  .*: false" "$WORK/follow2.log" && pass "the new device does not trust the agent despite the tampered list" || fail "the new device trusts the revoked agent"

say "a relay that claims the honest Mac signed itself out: the owner n2 revokes nothing and rotates nothing"
"$CHECK" lies "$RELAY" "$WORK/n2.json" "$MAC_ID" "$AGENT_ID" 2>&1 | tee "$WORK/lies.log"
grep -q "^LIES    flag only: rotated=false inChain=false unconfirmed=true trusted=false epoch=2" "$WORK/lies.log" && pass "a bare flag: no rotation, not in the chain, shown as unconfirmed" || fail "a bare flag was acted on"
grep -q "^LIES    flag with a genuine declaration of another device: rotated=false inChain=false unconfirmed=true trusted=false epoch=2" "$WORK/lies.log" && pass "a declaration of another device (replayed) is refused too" || fail "a replayed declaration was acted on"
STATUS2="$(curl -fsS "$RELAY/v1/info")"; echo "info after the lies: $STATUS2"

say "the wait finishes through whoever polls"
curl -fsS -X POST "http://127.0.0.1:$GH_PORT/__complete" >/dev/null
wait "$WAIT_PID" 2>/dev/null; WAIT_RC=$?; WAIT_PID=
[[ $WAIT_RC -eq 0 ]] && pass "waitboard wait exited 0 (success)" || fail "waitboard wait exited $WAIT_RC: $(tail -2 "$WORK/wait.log")"

say "result"
grep -E 'relay\]' "$WORK/mac.log" | tail -25
(( FAILS == 0 )) && echo "ALL PASSED" || echo "$FAILS FAILED"
exit $(( FAILS > 0 ))
