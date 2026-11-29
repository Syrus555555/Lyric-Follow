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
