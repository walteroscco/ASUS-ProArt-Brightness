#!/bin/bash
# Builds and installs "ProArt Brightness" in ~/Applications. Needs no admin rights.
# Uninstall: turn off "Open at login", quit the app, and move it to the Trash.
set -euo pipefail

[ "$(uname -s)" = Darwin ] || { echo "Run this on your Mac."; exit 1; }
if [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" != 1 ]; then
  echo "This Mac has an Intel processor, which needs a different method. Use the free app MonitorControl instead:"
  echo "https://github.com/MonitorControl/MonitorControl"
  exit 1
fi
if [ "$(sw_vers -productVersion | cut -d. -f1)" -lt 13 ]; then echo "macOS 13 or later is required."; exit 1; fi
if ! xcode-select -p >/dev/null 2>&1; then
  echo "Apple's Command Line Tools are needed to build the app. Click Install in the window that opens,"
  echo "wait for it to finish, then run this script again."
  xcode-select --install || true
  exit 1
fi

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
app="$work/ProArt Brightness.app"
mkdir -p "$app/Contents/MacOS"

cat > "$app/Contents/Info.plist" <<'PLIST_END'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.proart-brightness</string>
<key>CFBundleName</key><string>ProArt Brightness</string>
<key>CFBundleExecutable</key><string>ProArtBrightness</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.9</string>
<key>CFBundleVersion</key><string>10</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST_END

echo "Building..."
xcrun clang -arch arm64 -mmacosx-version-min=13.0 -O2 -fobjc-arc -Wno-deprecated-declarations \
  "$here/main.m" -o "$app/Contents/MacOS/ProArtBrightness" \
  -framework Cocoa -framework IOKit -framework CoreDisplay -framework QuartzCore -framework ServiceManagement
codesign --force --sign - "$app"

target="$HOME/Applications/ProArt Brightness.app"
pkill -x ProArtBrightness 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -x ProArtBrightness >/dev/null || break; sleep 0.3; done
mkdir -p "$HOME/Applications"
rm -rf "$target"
cp -R "$app" "$target"

echo; echo "Monitors found:"
"$target/Contents/MacOS/ProArtBrightness" --list || true
open "$target"
echo; echo "Installed version 1.9. Look for the sun icon in the menu bar."
