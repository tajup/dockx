#!/bin/zsh
# Zips the built app for distribution and prints its SHA-256.
set -e
cd "$(dirname "$0")/.."
APP=build/Build/Products/Release/DockX.app
VER=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
mkdir -p dist
ditto -c -k --keepParent "$APP" "dist/DockX-$VER.zip"
shasum -a 256 "dist/DockX-$VER.zip" | tee "dist/DockX-$VER.zip.sha256"
