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

# Ad-hoc sign so macOS can track Screen Recording permission for this bundle.
codesign --force --deep --sign - "$APP" >/dev/null
codesign --verify --deep --strict "$APP"
echo "✓ Signed (ad-hoc): $APP"

if [[ "${1:-}" == "--install" ]]; then
    echo "▸ Installing to /Applications/SecondScreen.app…"
    rm -rf "/Applications/SecondScreen.app"
    ditto "$APP" "/Applications/SecondScreen.app"
    echo "✓ Installed. Launch with: open -a SecondScreen"
fi
