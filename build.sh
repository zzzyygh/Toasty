#!/bin/bash
# 构建 Toasty.app（swiftc 直编，不依赖 SwiftPM；图标由 make-icon.swift 生成）
set -euo pipefail
cd "$(dirname "$0")"
APP="Toasty.app"
TMP_ICON="$(mktemp -d)"
trap 'rm -rf "$TMP_ICON"' EXIT
ICONSET="$TMP_ICON/Toasty.iconset"
mkdir -p "$ICONSET"

swift make-icon.swift "$ICONSET/icon_512x512@2x.png" >/dev/null
for s in 16 32 128 256 512; do
  sips -z $s $s "$ICONSET/icon_512x512@2x.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$ICONSET/icon_512x512@2x.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -swift-version 5 -framework AppKit -framework IOKit -o "$APP/Contents/MacOS/Toasty" main.swift
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/Toasty.icns"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Toasty</string>
  <key>CFBundleDisplayName</key><string>Toasty</string>
  <key>CFBundleIdentifier</key><string>com.zzzyy.toasty</string>
  <key>CFBundleExecutable</key><string>Toasty</string>
  <key>CFBundleIconFile</key><string>Toasty</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.2</string>
  <key>CFBundleVersion</key><string>3</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
codesign --force --sign - "$APP" >/dev/null 2>&1 || echo "warn: ad-hoc codesign 失败（不影响命令行运行）"
touch "$APP"
echo "built: $(pwd)/$APP"
