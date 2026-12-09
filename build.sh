#!/bin/sh
set -e
cd "$(dirname "$0")"

APP=WGMenu.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

swiftc -O -o "$APP/Contents/MacOS/WGMenu" Sources/*.swift

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>WGMenu</string>
  <key>CFBundleIdentifier</key><string>local.wgmenu</string>
  <key>CFBundleExecutable</key><string>WGMenu</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
  <key>NSLocationUsageDescription</key><string>WGMenu reads the Wi-Fi name to connect tunnels automatically.</string>
  <key>NSLocationWhenInUseUsageDescription</key><string>WGMenu reads the Wi-Fi name to connect tunnels automatically.</string>
</dict>
</plist>
EOF

# Ad-hoc signature of the whole bundle (needed for notifications)
codesign --force --sign - "$APP"

echo "OK -> $(pwd)/$APP"
echo "Run: open $APP"
