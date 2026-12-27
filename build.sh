#!/bin/sh
# Builds WindowCycle.app next to this script. Pass --install to copy it to /Applications.
set -eu
cd "$(dirname "$0")"

APP=WindowCycle.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/"

# Icon
TMP=$(mktemp -d)
swift make-icon.swift "$TMP/icon.png"
mkdir "$TMP/AppIcon.iconset"
for s in 16 32 128 256 512; do
  sips -z $s $s "$TMP/icon.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
  d=$((s*2)); sips -z $d $d "$TMP/icon.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$TMP/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$TMP"

clang -O2 -mmacosx-version-min=13.0 -Wall -Wextra -Wl,-dead_strip -fobjc-arc \
  -F/System/Library/PrivateFrameworks \
  -framework AppKit -framework Carbon -framework ServiceManagement -framework ScreenCaptureKit -framework SkyLight \
  -o "$APP/Contents/MacOS/WindowCycle" main.m
# A real certificate keeps the permissions across rebuilds. Without one,
# macOS sees each build as a new app and asks again.
IDENTITY=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
codesign --force --sign "${IDENTITY:--}" "$APP"
echo "Built $(pwd)/$APP"

if [ "${1:-}" = "--install" ]; then
  pkill -x WindowCycle 2>/dev/null || true
  rm -rf /Applications/WindowCycle.app
  cp -R "$APP" /Applications/
  open /Applications/WindowCycle.app
  echo "Installed /Applications/WindowCycle.app"
fi
