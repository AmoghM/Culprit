#!/bin/zsh
# Builds Culprit.app with the Command Line Tools (no Xcode needed).
# Usage: ./build.sh            -> build/Culprit.app
#        ./build.sh install    -> also copies to /Applications and launches it
set -euo pipefail
cd "$(dirname "$0")"

APP=build/Culprit.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"

swiftc -O -swift-version 5 -target arm64-apple-macos14.0 \
  Sources/*.swift -o "$APP/Contents/MacOS/Culprit"

codesign --force --sign - "$APP"
echo "Built $APP"

if [[ "${1:-}" == "install" ]]; then
  pkill -x Culprit 2>/dev/null || true
  rm -rf /Applications/Culprit.app
  cp -R "$APP" /Applications/
  open /Applications/Culprit.app
  echo "Installed and launched /Applications/Culprit.app"
fi
