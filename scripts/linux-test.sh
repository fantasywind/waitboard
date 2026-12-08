#!/bin/bash
# RELEASE CHECKS ONLY (needs local Docker; day to day use scripts/linux-test-remote.sh, which runs on the home server).
# Build and test the portable targets on Linux in the official Swift image plus the dev headers (what the CI Linux job does).
#   scripts/linux-test.sh [swift subcommand and args...]     default: swift test
# The build products live in a Docker volume, so the macOS .build directory is untouched and a second run is incremental.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASE="${SWIFT_IMAGE:-swift:6.2-noble}"
docker build -q --build-arg SWIFT_IMAGE="$BASE" -t waitboard-linux-test -f "$ROOT/scripts/linux/Dockerfile.test" "$ROOT/scripts/linux" >/dev/null
if [[ $# -eq 0 ]]; then set -- test; fi
exec docker run --rm -v "$ROOT":/src:ro -v waitboard-linux-build:/build -w /src waitboard-linux-test \
  swift "$1" --scratch-path /build "${@:2}"
