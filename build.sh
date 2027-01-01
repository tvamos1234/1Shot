#!/bin/bash
set -e
cd "$(dirname "$0")"
APP="$HOME/Applications/ShotShelf.app"
mkdir -p "$APP/Contents/MacOS"

swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos13.0" main.swift -o "$APP/Contents/MacOS/ShotShelf"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>ShotShelf</string>
  <key>CFBundleIdentifier</key><string>local.shotshelf</string>
  <key>CFBundleName</key><string>ShotShelf</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
</dict></plist>
EOF

codesign --force --sign - "$APP"
open "$APP"
echo "Installed to $APP. Press Control+Option+S."
