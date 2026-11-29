#!/bin/zsh
# Regenerates the app icons from build_svg.py: iOS + watchOS (full-bleed 1024) and the
# macOS sizes (rounded body on transparent). Rendering is headless Chromium.
set -euo pipefail
cd "${0:A:h}"
CHROME=$(ls -d ~/Library/Caches/ms-playwright/chromium_headless_shell-*/chrome-headless-shell-mac-arm64/chrome-headless-shell | tail -1)
python3 -I build_svg.py
for n in icon icon-mac; do
  "$CHROME" --headless --disable-gpu --hide-scrollbars --default-background-color=00000000 \
    --window-size=1024,1024 --screenshot="$PWD/render-$n.png" "file://$PWD/$n.svg" 2>/dev/null
done
APP=../../App/Assets.xcassets/AppIcon.appiconset
WATCH=../../Watch/Assets.xcassets/AppIcon.appiconset
# iOS and watchOS icons must be opaque.
sips -s format jpeg render-icon.png --out render-icon.jpg >/dev/null
sips -s format png render-icon.jpg --out "$APP/AppIcon-1024.png" >/dev/null
cp "$APP/AppIcon-1024.png" "$WATCH/AppIcon-1024.png"
for s in 16 32 128 256 512; do
  sips -z $s $s render-icon-mac.png --out "$APP/mac-$s@1x.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) render-icon-mac.png --out "$APP/mac-$s@2x.png" >/dev/null
done
echo "icons written"
