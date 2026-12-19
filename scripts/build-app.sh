#!/bin/bash
# Build WaitBoard.app.
#   scripts/build-app.sh [--universal] [--out DIR]
# Environment:
#   SIGN_IDENTITY   codesign identity (default "-" = ad-hoc, fine for building from source)
#   BUILD_NUMBER    CFBundleVersion (default: number of commits)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/dist"
UNIVERSAL=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --universal) UNIVERSAL=1 ;;
    --out) OUT="$2"; shift ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
  shift
done
VERSION="$(tr -d '[:space:]' <"$ROOT/VERSION")"
BUILD="${BUILD_NUMBER:-$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"

cd "$ROOT"
if (( UNIVERSAL )); then
  swift build -c release --product WaitBoard --arch arm64 --arch x86_64
  swift build -c release --product waitboard-agent --arch arm64 --arch x86_64
  BIN="$(swift build -c release --product WaitBoard --arch arm64 --arch x86_64 --show-bin-path)/WaitBoard"
  AGENT_BIN="$(swift build -c release --product waitboard-agent --arch arm64 --arch x86_64 --show-bin-path)/waitboard-agent"
else
  swift build -c release --product WaitBoard
  swift build -c release --product waitboard-agent
  BIN="$(swift build -c release --product WaitBoard --show-bin-path)/WaitBoard"
  AGENT_BIN="$(swift build -c release --product waitboard-agent --show-bin-path)/waitboard-agent"
fi
APP="$OUT/WaitBoard.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/WaitBoard"
# the background service (`waitboard daemon install` looks for it next to the app executable); it needs no SwiftPM resource bundle (the engine bundle below is the app's only one)
cp "$AGENT_BIN" "$APP/Contents/MacOS/waitboard-agent"
chmod +x "$APP/Contents/MacOS/waitboard-agent"
# the TypeScript engine bundle (shadow mode, docs/engine/DESIGN.md 7): SwiftPM's resource bundle of the WaitBoardEngineJS target
ENGINE_RES="$(dirname "$BIN")/WaitBoard_WaitBoardEngineJS.bundle"
[[ -d "$ENGINE_RES" ]] && cp -R "$ENGINE_RES" "$APP/Contents/Resources/"
cp -R "$ROOT/Resources/"*.lproj "$APP/Contents/Resources/"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/"
# the `waitboard` command line tool (the cask links it into the PATH)
mkdir -p "$APP/Contents/Resources/bin"
cp "$ROOT/Resources/bin/waitboard" "$APP/Contents/Resources/bin/waitboard"
chmod +x "$APP/Contents/Resources/bin/waitboard"
cat >"$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>io.github.fantasywind.waitboard</string>
  <key>CFBundleName</key><string>WaitBoard</string>
  <key>CFBundleDisplayName</key><string>WaitBoard</string>
  <key>CFBundleExecutable</key><string>WaitBoard</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>zh-Hant</string></array>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>MIT License</string>
</dict></plist>
PLIST
# hardened runtime and timestamps only matter for Developer ID (notarization)
opts=(--force --sign "$SIGN_IDENTITY")
[[ "$SIGN_IDENTITY" != "-" ]] && opts+=(--options runtime --timestamp)
# the agent is a nested executable: sign it on its own first (notarization needs hardened runtime and a timestamp on it), then the bundle
codesign "${opts[@]}" --identifier io.github.fantasywind.waitboard.agent "$APP/Contents/MacOS/waitboard-agent"
codesign "${opts[@]}" "$APP"
codesign --verify --deep --strict "$APP"
echo "$APP ($VERSION build $BUILD, signed with $SIGN_IDENTITY)"
