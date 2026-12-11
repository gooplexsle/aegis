#!/bin/zsh
# 打包 dist/PetX.app（release 构建 + Info.plist + ad-hoc 签名）。
# 用法：./scripts/bundle.sh
set -euo pipefail
cd "${0:A:h}/.."

BUILD_DIR="$(swift build -c release --show-bin-path)"
swift build -c release --product PetX
BIN="$BUILD_DIR/PetX"
APP_NAME="PetX"
APP="dist/${APP_NAME}.app"
VERSION="0.1.0"
BUILD=0
ICONSET="$(mktemp -d)/${APP_NAME}.iconset"
mkdir -p "$ICONSET"
trap 'rm -rf "${ICONSET:h}"' EXIT

for plist in \
  "$APP/Contents/Info.plist" \
  "dist/CodePet.app/Contents/Info.plist" \
  "dist/ClaudePet.app/Contents/Info.plist" \
  "/Applications/${APP_NAME}.app/Contents/Info.plist" \
  "/Applications/CodePet.app/Contents/Info.plist" \
  "/Applications/ClaudePet.app/Contents/Info.plist" \
  "$HOME/Applications/${APP_NAME}.app/Contents/Info.plist" \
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
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Skins"
cp "$BIN" "$APP/Contents/MacOS/${APP_NAME}"
[[ -d Resources/Skins ]] && cp -R Resources/Skins/ "$APP/Contents/Resources/Skins/"

python3 scripts/pixel/render_app_icon.py Assets/Pixel/coder-base.json Resources/AppIcon.png Resources/MenuBarIcon.png
sips -s format png Resources/MenuBarIcon.png --out "$APP/Contents/Resources/MenuBarIcon.png" >/dev/null
cp Resources/EdgeAvatar.png "$APP/Contents/Resources/EdgeAvatar.png"
for size in 16 32 128 256 512; do
  sips -s format png -z "$size" "$size" Resources/AppIcon.png \
    --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  doubleSize=$((size * 2))
  sips -s format png -z "$doubleSize" "$doubleSize" Resources/AppIcon.png \
    --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <!-- 保留原 bundle ID，让 PetX 继续使用已有偏好设置和系统授权。 -->
  <key>CFBundleIdentifier</key><string>local.claudepet</string>
  <key>CFBundleName</key><string>${APP_NAME}</string>
  <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
  <key>CFBundleExecutable</key><string>${APP_NAME}</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD}</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>${APP_NAME} 需要控制终端 App 以切换到正在等你的那个标签页（只发送"聚焦"指令，不读取终端内容）。</string>
</dict>
</plist>
PLIST

codesign --force --sign - --timestamp=none "$APP"
codesign --verify --verbose=2 "$APP"
echo "✓ $APP"
