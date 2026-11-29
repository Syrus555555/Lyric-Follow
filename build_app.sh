#!/bin/bash
# Builds LyricFollow.app into ./build. Run on a Mac with Xcode or the Command Line Tools installed.
set -euo pipefail
cd "$(dirname "$0")"

echo "Compiling (release)…"
swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"

APP="build/LyricFollow.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/LyricFollow" "$APP/Contents/MacOS/LyricFollow"
cp Resources/Info.plist "$APP/Contents/Info.plist"

# App icon: build AppIcon.icns from Resources/AppIcon.png (1024x1024).
if [ -f Resources/AppIcon.png ]; then
  ICONSET="build/AppIcon.iconset"
  rm -rf "$ICONSET"; mkdir -p "$ICONSET"
  for sz in 16 32 128 256 512; do
    sips -z $sz $sz Resources/AppIcon.png --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
    sips -z $((sz*2)) $((sz*2)) Resources/AppIcon.png --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
  plutil -replace CFBundleIconFile -string "AppIcon" "$APP/Contents/Info.plist"
fi

# Stamp the build number (set by GitHub Actions) so the in-app updater can compare versions.
if [ -n "${BUILD_NUMBER:-}" ]; then
  plutil -replace CFBundleVersion -string "$BUILD_NUMBER" "$APP/Contents/Info.plist"
  plutil -replace CFBundleShortVersionString -string "1.$BUILD_NUMBER" "$APP/Contents/Info.plist"
fi

# Ad-hoc signature so macOS will show the microphone / speech permission prompts.
codesign --force --deep --sign - "$APP"

echo ""
echo "Done: $(pwd)/$APP"
echo "Open it with:  open \"$APP\"   (or drag it into /Applications)"
