#!/bin/bash
# Отдельный бандл форка MyWaveBar Yandex Music для установки рядом с MyWaveBar.
# Ad-hoc подпись — достаточно для локального запуска на Apple Silicon.
set -euo pipefail
cd "$(dirname "$0")"

BIN="mywavebar"
APP="MyWaveBar Yandex Music.app"

if [ ! -x "$BIN" ]; then
  echo "missing built binary '$BIN' — run ./build.sh first" >&2
  exit 1
fi

VERSION=$(grep '^let APP_VERSION' main.swift | sed 's/.*"\(.*\)".*/\1/')

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$BIN" "$APP/Contents/MacOS/$BIN"
[ -f assets/MyWaveBar.icns ] && cp assets/MyWaveBar.icns "$APP/Contents/Resources/MyWaveBar.icns"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>            <string>MyWaveBar Yandex Music</string>
  <key>CFBundleDisplayName</key>     <string>MyWaveBar Yandex Music</string>
  <key>CFBundleIdentifier</key>      <string>io.github.westakofgit.mywavebar</string>
  <key>CFBundleVersion</key>         <string>${VERSION}</string>
  <key>CFBundleShortVersionString</key> <string>${VERSION}</string>
  <key>CFBundleExecutable</key>      <string>${BIN}</string>
  <key>CFBundleIconFile</key>        <string>MyWaveBar</string>
  <key>CFBundlePackageType</key>     <string>APPL</string>
  <key>LSMinimumSystemVersion</key>  <string>13.0</string>
  <key>LSUIElement</key>             <true/>
  <key>NSHighResolutionCapable</key> <true/>
</dict>
</plist>
EOF

codesign --force --sign - "$APP"
echo "packaged: $(pwd)/$APP (v${VERSION})"
