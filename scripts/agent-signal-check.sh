#!/bin/bash
# `waitboard-agent run --mac-host` (no identity: the standalone poller) must leave within 2 s of SIGTERM and of SIGINT.
# Throw-away data directory (WB_DATA_DIR also isolates Keychain items and defaults); touches no running WaitBoard.
#   scripts/agent-signal-check.sh [path to waitboard-agent]
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${1:-}"
if [[ -z "$BIN" ]]; then
  ( cd "$ROOT" && swift build -q --product waitboard-agent 2>&1 | tail -3 )
  BIN="$(cd "$ROOT" && swift build --product waitboard-agent --show-bin-path)/waitboard-agent"
fi
[[ -x "$BIN" ]] || { echo "no agent binary at $BIN"; exit 2; }
WORK="$(mktemp -d /tmp/wb-signal.XXXXXX)"; PID=
cleanup() { [[ -n "$PID" ]] && kill -9 "$PID" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT
FAILS=0
for SIG in TERM INT; do
  mkdir -p "$WORK/home" "$WORK/data"
  env -i PATH="$PATH" HOME="$WORK/home" WB_DATA_DIR="$WORK/data" "$BIN" run --mac-host >"$WORK/$SIG.log" 2>&1 & PID=$!
  for _ in $(seq 1 50); do grep -q "relay: standalone" "$WORK/$SIG.log" 2>/dev/null && break; sleep 0.2; done
  grep -q "relay: standalone" "$WORK/$SIG.log" || { echo "FAIL  SIG$SIG: the agent never reached the standalone state"; cat "$WORK/$SIG.log"; FAILS=$((FAILS + 1)); kill -9 "$PID" 2>/dev/null; PID=; continue; }
  sleep 1.2     # into the polling loop, not at its first step
  START=$(python3 -c 'import time;print(time.time())')
  kill -"$SIG" "$PID"
  GONE=0
  for _ in $(seq 1 40); do kill -0 "$PID" 2>/dev/null || { GONE=1; break; }; sleep 0.05; done
  TOOK=$(python3 -c "import time;print(round(time.time()-$START,2))")
  if (( GONE )); then
    if python3 -c "import sys;sys.exit(0 if $TOOK <= 2.0 else 1)"; then echo "PASS  SIG$SIG: exited after ${TOOK}s"; else echo "FAIL  SIG$SIG: exited after ${TOOK}s (limit 2 s)"; FAILS=$((FAILS + 1)); fi
  else echo "FAIL  SIG$SIG: still running 2 s after the signal"; FAILS=$((FAILS + 1)); fi
  kill -9 "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; PID=
  rm -rf "$WORK/data" "$WORK/home"
done
exit $(( FAILS > 0 ))
