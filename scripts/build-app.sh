#!/bin/zsh
# Builds "build/Exile Widget.app" (release, ad-hoc signed).
# Usage: scripts/build-app.sh [--install]   (--install copies it to ~/Applications)
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
BIN="$(swift build -c release --show-bin-path)/ExileWidget"

APP="build/Exile Widget.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/ExileWidget"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.exile.widget</string>
  <key>CFBundleName</key><string>Exile Widget</string>
  <key>CFBundleDisplayName</key><string>Exile Widget</string>
  <key>CFBundleExecutable</key><string>ExileWidget</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSBluetoothAlwaysUsageDescription</key><string>Exile Widget uključuje i isključuje Bluetooth iz svog kontrolnog panela.</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP"
echo "Built: $APP"

if [[ "${1:-}" == "--install" ]]; then
  mkdir -p "$HOME/Applications"
  pkill -x ExileWidget 2>/dev/null || true
  rm -rf "$HOME/Applications/Exile Widget.app"
  cp -R "$APP" "$HOME/Applications/"
  echo "Installed: $HOME/Applications/Exile Widget.app"
fi
