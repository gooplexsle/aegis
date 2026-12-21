#!/bin/zsh
# 打包 dist/Aegis.app（release 构建 + Info.plist + ad-hoc 签名）。
# 用法：./scripts/bundle.sh
set -euo pipefail
cd "${0:A:h}/.."

BUILD_DIR="$(swift build -c release --show-bin-path)"
swift build -c release --product PetX
BIN="$BUILD_DIR/PetX"
APP_NAME="Aegis"
LEGACY_APP_NAME="PetX"
APP="dist/${APP_NAME}.app"
VERSION="0.1.0"
BUILD=0

for plist in \
  "$APP/Contents/Info.plist" \
  "dist/${LEGACY_APP_NAME}.app/Contents/Info.plist" \
  "dist/CodePet.app/Contents/Info.plist" \
  "dist/ClaudePet.app/Contents/Info.plist" \
  "/Applications/${APP_NAME}.app/Contents/Info.plist" \
  "/Applications/${LEGACY_APP_NAME}.app/Contents/Info.plist" \
  "/Applications/CodePet.app/Contents/Info.plist" \
  "/Applications/ClaudePet.app/Contents/Info.plist" \
  "$HOME/Applications/${APP_NAME}.app/Contents/Info.plist" \
  "$HOME/Applications/${LEGACY_APP_NAME}.app/Contents/Info.plist" \
  "$HOME/Applications/CodePet.app/Contents/Info.plist" \
  "$HOME/Applications/ClaudePet.app/Contents/Info.plist"; do
  [[ -f "$plist" ]] || continue
  previous=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist" 2>/dev/null || echo 0)
  if [[ "$previous" == <-> ]] && (( previous > BUILD )); then
    BUILD=$previous
  fi
done
(( BUILD += 1 ))

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/${APP_NAME}"
cp "Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <!-- 保留原 bundle ID，让 Aegis 沿用已有偏好设置和系统授权。 -->
  <key>CFBundleIdentifier</key><string>local.claudepet</string>
  <key>CFBundleName</key><string>${APP_NAME}</string>
  <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
  <key>CFBundleExecutable</key><string>${APP_NAME}</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD}</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSUserNotificationAlertStyle</key><string>banner</string>
  <key>NSAppleEventsUsageDescription</key><string>Aegis can switch to the Ghostty terminal running Codex when you select a notification.</string>
</dict>
</plist>
PLIST

# A stable designated requirement keeps macOS notification authorization attached
# to this app across local rebuilds instead of binding it to each build's cdhash.
codesign --force --sign - --identifier local.claudepet \
  --requirements '=designated => identifier "local.claudepet"' --timestamp=none "$APP"
codesign --verify --verbose=2 "$APP"
echo "✓ $APP"
