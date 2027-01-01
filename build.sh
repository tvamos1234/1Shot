#!/bin/bash
set -e
cd "$(dirname "$0")"
APP="$HOME/Applications/1Shot.app"
mkdir -p "$APP/Contents/MacOS"

swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos13.0" main.swift LiquidGlass.swift ScreenshotPreview.swift PaneResizing.swift -o "$APP/Contents/MacOS/1Shot"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>1Shot</string>
  <key>CFBundleIdentifier</key><string>local.1shot</string>
  <key>CFBundleName</key><string>1Shot</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
</dict></plist>
EOF

codesign --force --sign - "$APP"
open "$APP"
echo "Installed to $APP. Press Control+Option+S."
