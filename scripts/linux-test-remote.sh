#!/bin/bash
# Run the Linux test suite on the home server over ssh, so that this Mac needs no Docker.
#   scripts/linux-test-remote.sh [swift test args...]        default: swift test
# Sends the current tree (tracked and untracked files that are not ignored, uncommitted edits included) to a directory this script creates under
# /tmp on the host (`/tmp/wb-linux-test.<random>`), runs `swift test` in swift:6.2-noble with --cpus 4 --memory 8g (the host is also a CI runner), prints the
# test counts, and removes the directory and the container. The build products stay inside the container, so a run is a cold build.
#   WB_LINUX_HOST (default linux-host), SWIFT_IMAGE (default swift:6.2-noble)
# scripts/linux-test.sh (local Docker, incremental) is only for release checks.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HOST="${WB_LINUX_HOST:-linux-host}"
IMAGE="${SWIFT_IMAGE:-swift:6.2-noble}"
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=15 "$HOST")
LOG="$(mktemp /tmp/wb-linux-test-log.XXXXXX)"
REMOTE=""; NAME=""

cleanup() {
  [[ -n "$NAME" ]] && "${SSH[@]}" "docker rm -f '$NAME'" >/dev/null 2>&1
  # only a directory this run created, and only when the path has exactly the shape mktemp gave it
  if [[ "$REMOTE" =~ ^/tmp/wb-linux-test\.[A-Za-z0-9]{6,}$ ]]; then "${SSH[@]}" "rm -rf -- '$REMOTE'" && echo "removed $HOST:$REMOTE"; fi
  rm -f "$LOG"
}
trap cleanup EXIT

REMOTE="$("${SSH[@]}" 'mktemp -d /tmp/wb-linux-test.XXXXXXXX')" || { echo "cannot reach $HOST"; REMOTE=""; exit 2; }
[[ "$REMOTE" =~ ^/tmp/wb-linux-test\.[A-Za-z0-9]{6,}$ ]] || { echo "unexpected remote directory '$REMOTE'"; REMOTE=""; exit 2; }
NAME="wb-linux-test-${REMOTE##*.}"
echo "== sending the tree to $HOST:$REMOTE"
(cd "$ROOT" && git ls-files -z --cached --others --exclude-standard | while IFS= read -r -d '' f; do [[ -e "$f" ]] && printf '%s\0' "$f"; done \
  | COPYFILE_DISABLE=1 tar --no-mac-metadata -czf - --null -T -) | "${SSH[@]}" "tar -xzf - -C '$REMOTE'" || { echo "upload failed"; exit 2; }

ARGS=("$@"); ARGS_Q=""; for a in ${ARGS[@]+"${ARGS[@]}"}; do ARGS_Q+=" $(printf '%q' "$a")"; done
echo "== swift test in $IMAGE (--cpus 4 --memory 8g)"
"${SSH[@]}" "docker run --rm --name '$NAME' --cpus 4 --memory 8g -v '$REMOTE':/src:ro -w /src '$IMAGE' bash -c \
  'apt-get update -qq >/dev/null && apt-get install -y -qq --no-install-recommends libsqlite3-dev zlib1g-dev libcurl4-openssl-dev ca-certificates >/dev/null && swift test --scratch-path /tmp/build$ARGS_Q'" 2>&1 | tee "$LOG"
RC=${PIPESTATUS[0]}

echo; echo "== result (exit code $RC)"
# one line per test bundle, then the failures if there are any
awk '/^Test Suite .*\.xctest.* (passed|failed)/ { b=$3; r=$4; getline; print b, r, $0 }' "$LOG" | sed "s/'//g"
grep -E "error:|: error|failed \(" "$LOG" | head -20
exit "$RC"
