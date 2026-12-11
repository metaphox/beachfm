#!/bin/bash
# Build Beach FM.app (needs only the Xcode Command Line Tools) and install it
# into ~/Applications. Usage: bash build.sh
set -euo pipefail
SRC="$(cd "$(dirname "$0")" && pwd)"
APP="$SRC/build/Beach FM.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$SRC/Info.plist" "$APP/Contents/Info.plist"
swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos14.0" \
  "$SRC/BeachFM.swift" -o "$APP/Contents/MacOS/BeachFM"
codesign --force --sign - "$APP"

mkdir -p "$HOME/Applications"
pkill -x BeachFM 2>/dev/null || true
rm -rf "$HOME/Applications/Beach FM.app"
cp -R "$APP" "$HOME/Applications/"
echo "Installed $HOME/Applications/Beach FM.app"
