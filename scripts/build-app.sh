#!/usr/bin/env bash
# Builds dist/SecondScreen.app (release) from source.
# Usage: scripts/build-app.sh [--install]
#   --install  also copy the finished app to /Applications
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP="dist/SecondScreen.app"
echo "▸ Building release binary…"
swift build -c release

echo "▸ Assembling ${APP}…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ".build/release/SecondScreen" "$APP/Contents/MacOS/SecondScreen"
cp "Resources/Info.plist" "$APP/Contents/Info.plist"
if [[ -f "Resources/AppIcon.icns" ]]; then
    cp "Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi
chmod +x "$APP/Contents/MacOS/SecondScreen"

# Sign so macOS can track Screen Recording permission for this bundle. Prefer a stable
# Apple Development / Developer ID identity when available (TCC grants survive rebuilds
# because the designated requirement is cert/team based instead of ad-hoc cdhash based);
# otherwise fall back to ad-hoc signing. Override with CODESIGN_IDENTITY=...
IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
    IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID Application/{print $2; exit}')"
fi
if [[ -z "$IDENTITY" ]]; then IDENTITY="-"; fi
codesign --force --deep --sign "$IDENTITY" "$APP" >/dev/null
codesign --verify --deep --strict "$APP"
if [[ "$IDENTITY" == "-" ]]; then
    echo "✓ Signed (ad-hoc): $APP"
else
    echo "✓ Signed ($IDENTITY): $APP"
fi

if [[ "${1:-}" == "--install" ]]; then
    echo "▸ Installing to /Applications/SecondScreen.app…"
    rm -rf "/Applications/SecondScreen.app"
    ditto "$APP" "/Applications/SecondScreen.app"
    echo "✓ Installed. Launch with: open -a SecondScreen"
fi
