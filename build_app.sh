#!/usr/bin/env bash
# Build the standalone native macOS app: dist/cncontrol.app
set -euo pipefail
cd "$(dirname "$0")"

APP="dist/cncontrol.app"
ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macos14.0"

echo "==> Building cncontrol.app ($TARGET)"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/bin"

swiftc -O -swift-version 5 -parse-as-library \
  -target "$TARGET" \
  tools/app.swift \
  tools/voiceprint.swift \
  tools/audio_io.swift \
  tools/hud_ui.swift \
  -o "$APP/Contents/MacOS/cncontrol" \
  -framework AppKit \
  -framework AVFoundation \
  -framework ScreenCaptureKit \
  -framework Security \
  -framework CoreGraphics \
  -framework ImageIO \
  -framework UniformTypeIdentifiers \
  -framework CoreML \
  -framework Accelerate \
  -framework AudioToolbox \
  -framework SwiftUI

if [[ ! -x bin/skyctl ]] || [[ tools/skyctl.swift -nt bin/skyctl ]]; then
  echo "==> Building skyctl"
  swiftc -O tools/skyctl.swift -o bin/skyctl
fi
cp bin/skyctl "$APP/Contents/Resources/bin/skyctl"
cp server.py "$APP/Contents/Resources/server.py"
cp assets/voiceprint_fbank.bin "$APP/Contents/Resources/voiceprint_fbank.bin"
cp assets/readme/logo.png "$APP/Contents/Resources/logo.png"
if [[ ! -d assets/EcapaEmbedding.mlmodelc ]]; then
  echo "missing assets/EcapaEmbedding.mlmodelc" >&2
  exit 1
fi
cp -R assets/EcapaEmbedding.mlmodelc "$APP/Contents/Resources/EcapaEmbedding.mlmodelc"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>CFBundleExecutable</key><string>cncontrol</string>
  <key>CFBundleIdentifier</key><string>com.local.cncontrol</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>cncontrol</string>
  <key>CFBundleDisplayName</key><string>cncontrol</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>cncontrol 需要使用麦克风进行实时语音对话。</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

if [[ -f "assets/AppIcon.icns" ]]; then
  cp "assets/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
  /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$APP/Contents/Info.plist" >/dev/null
fi

codesign --force --sign - "$APP" >/dev/null 2>&1 || true

echo "==> Built: $APP"
