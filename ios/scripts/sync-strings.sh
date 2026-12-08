#!/bin/sh
# Resources/<lang>.lproj/Localizable.strings of the iOS targets = the Core strings (../Resources) + the iOS-only ones (Strings/<lang>.strings).
# The Core notification text is rendered on the phone with L(), so the extension needs the same keys as the Mac app.
# `--check` (build phase) regenerates and fails when the files in git were stale; no flag only regenerates.
set -eu
here="$(cd "$(dirname "$0")/.." && pwd)"
root="$here/.."
status=0
for lang in en zh-Hant; do
  out="$here/Resources/$lang.lproj/Localizable.strings"
  mkdir -p "$(dirname "$out")"
  tmp="$(mktemp)"
  { cat "$root/Resources/$lang.lproj/Localizable.strings"; printf '\n/* iOS app */\n'; cat "$here/Strings/$lang.strings"; } > "$tmp"
  if ! cmp -s "$tmp" "$out"; then cp "$tmp" "$out"; status=1; fi
  rm -f "$tmp"
done
if [ "${1:-}" = "--check" ] && [ "$status" = 1 ]; then echo "warning: iOS Localizable.strings were regenerated" >&2; fi
exit 0
