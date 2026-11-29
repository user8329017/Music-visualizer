#!/bin/bash
# Builds Resonance.app into ./build (no Xcode required — Command Line Tools are enough).
set -euo pipefail
cd "$(dirname "$0")"

APP=build/Resonance.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -swift-version 5 -parse-as-library \
  -target arm64-apple-macos14.2 \
  Sources/*.swift \
  -o "$APP/Contents/MacOS/Resonance"

cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/Shaders.metal "$APP/Contents/Resources/Shaders.metal"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

codesign --force --sign - "$APP" >/dev/null
echo "Built $APP"
