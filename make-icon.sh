#!/bin/bash
# Regenerates Resources/AppIcon.icns from a Haze print.
# Usage: ./make-icon.sh [palette:seed]   (default 0:1 — cobalt core, teal halo, orange ground)
# Preview every option first with:  build/Resonance.app/Contents/MacOS/Resonance --icon /tmp/icons
set -euo pipefail
cd "$(dirname "$0")"
PICK="${1:-0:1}"
[ -x build/Resonance.app/Contents/MacOS/Resonance ] || ./build.sh

TMP=$(mktemp -d)
build/Resonance.app/Contents/MacOS/Resonance --icon "$TMP" "$PICK" >/dev/null
SRC=$(ls "$TMP"/icon_*.png | head -1)
cp "$SRC" Resources/AppIcon.png

SET="$TMP/AppIcon.iconset"
mkdir -p "$SET"
for s in 16 32 128 256 512; do
  sips -z $s $s "$SRC" --out "$SET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) "$SRC" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$SET" -o Resources/AppIcon.icns
rm -rf "$TMP"
echo "Wrote Resources/AppIcon.icns (Haze $PICK). Run ./build.sh to bundle it."
