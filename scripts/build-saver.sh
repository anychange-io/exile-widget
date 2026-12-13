#!/bin/zsh
# Builds the Exile screen saver: build/Exile.saver
#   scripts/build-saver.sh            build
#   scripts/build-saver.sh --install  build and copy to ~/Library/Screen Savers
set -euo pipefail
cd "${0:A:h}/.."

OUT=build/Exile.saver
rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS"

# The saver shares the widget's samplers (CPU, memory, network, power, temperatures).
swiftc -O -module-name ExileSaver -emit-library -o "$OUT/Contents/MacOS/ExileSaver" \
  -target "$(uname -m)-apple-macos14.0" \
  -framework ScreenSaver -framework IOKit \
  Saver/ExileSaver.swift Sources/ExileWidget/Samplers.swift Sources/ExileWidget/Thermal.swift

cat > "$OUT/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.exile.saver</string>
  <key>CFBundleName</key><string>Exile</string>
  <key>CFBundleDisplayName</key><string>Exile</string>
  <key>CFBundleExecutable</key><string>ExileSaver</string>
  <key>CFBundlePackageType</key><string>BNDL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>NSPrincipalClass</key><string>ExileSaverView</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
</dict>
</plist>
PLIST

codesign --force --sign - "$OUT" >/dev/null 2>&1
echo "Built: $OUT"

if [[ "${1:-}" == "--install" ]]; then
  mkdir -p "$HOME/Library/Screen Savers"
  rm -rf "$HOME/Library/Screen Savers/Exile.saver"
  cp -R "$OUT" "$HOME/Library/Screen Savers/"
  # A running legacy host keeps the old code loaded.
  pkill -x legacyScreenSaver 2>/dev/null || true
  echo "Installed: $HOME/Library/Screen Savers/Exile.saver"
fi
