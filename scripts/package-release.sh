#!/bin/bash
# Package a signed, notarized dist/WaitBoard.app for release: dist/WaitBoard-<v>.zip and dist/SHA256SUMS.
# Usage: scripts/package-release.sh <version>
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
V="$1"
cd "$ROOT/dist"
rm -f "WaitBoard-$V.zip" SHA256SUMS
ditto -c -k --keepParent WaitBoard.app "WaitBoard-$V.zip"
shasum -a 256 "WaitBoard-$V.zip" >SHA256SUMS
ls -la "WaitBoard-$V.zip" SHA256SUMS
