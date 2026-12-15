#!/usr/bin/env bash
# Standalone integrity check for a vendored copy of the Lilas IPC Swift package.
#
# sync-lilas-ipc-vendor.sh copies this file next to VENDOR.json, so a target
# repository can run it in CI with nothing from the Lilas repository:
#
#   Vendor/LilasIPC/check-vendor.sh [<vendor dir>]
#
# It fails when a recorded file was edited or deleted, when a file that VENDOR.json
# does not record was added, or when the protocol major in VENDOR.json no
# longer matches the vendored Protocol.swift. The only supported way to change
# the vendored files is to run the sync script again from the Lilas repository.
#
# Exit codes: 0 intact, 1 differences found, 2 usage or unreadable VENDOR.json.

set -u

dir="${1:-$(cd "$(dirname "$0")" && pwd)}"
json="$dir/VENDOR.json"

if [ ! -f "$json" ]; then
  echo "error: $json not found" >&2
  exit 2
fi

# "path": "sha256" lines of the files object (four-space indent).
recorded="$(sed -n -E 's/^    "([^"]+)": "([0-9a-f]{64})",?$/\2  \1/p' "$json" | LC_ALL=C sort -k2)"
if [ -z "$recorded" ]; then
  echo "error: no file hashes in $json" >&2
  exit 2
fi

actual_paths="$(cd "$dir" && find . -type f ! -path './.build/*' ! -path './.swiftpm/*' ! -name '.DS_Store' ! -name VENDOR.json | sed 's|^\./||' | LC_ALL=C sort)"

failed=0

while read -r hash path; do
  if [ ! -f "$dir/$path" ]; then
    echo "missing: $path (recorded in VENDOR.json, not on disk)"
    failed=1
  elif [ "$(shasum -a 256 "$dir/$path" | cut -d' ' -f1)" != "$hash" ]; then
    echo "edited: $path (differs from VENDOR.json; vendored files must change only through sync-lilas-ipc-vendor.sh)"
    failed=1
  fi
done <<<"$recorded"

while read -r path; do
  [ -n "$path" ] || continue
  if ! grep -q -F -- "  $path" <<<"$recorded"; then
    echo "extra: $path (not recorded in VENDOR.json)"
    failed=1
  fi
done <<<"$actual_paths"

recorded_major="$(sed -n -E 's/^  "protocolMajor": ([0-9]+),?$/\1/p' "$json")"
vendored_major="$(sed -n -E 's/^[[:space:]]*public static let major = ([0-9]+)$/\1/p' "$dir/Sources/LilasIPC/Protocol.swift" 2>/dev/null)"
if [ -z "$recorded_major" ] || [ -z "$vendored_major" ] || [ "$recorded_major" != "$vendored_major" ]; then
  echo "protocol-major-mismatch: VENDOR.json says '${recorded_major:-?}', Sources/LilasIPC/Protocol.swift says '${vendored_major:-?}'"
  failed=1
fi

if [ "$failed" -eq 0 ]; then
  echo "ok: vendored Lilas IPC matches VENDOR.json"
fi
exit "$failed"
