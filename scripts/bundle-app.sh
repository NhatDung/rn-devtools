#!/usr/bin/env bash
# Packages the SwiftUI executable as a double-clickable "RN DevTools.app" with the app icon.
# Usage: scripts/bundle-app.sh   (outputs build/RN DevTools.app)
set -euo pipefail
cd "$(dirname "$0")/.."

APP="build/RN DevTools.app"
[ -d swift/RndtFFI.xcframework ] || ./scripts/build-xcframework.sh
[ -f assets/AppIcon.icns ] || { swift scripts/make-icon.swift . && iconutil -c icns build/AppIcon.iconset -o assets/AppIcon.icns; }

# Universal app only when the Rust library holds both slices; otherwise build for the host arch.
ARCH_FLAGS=()
if [ "$(lipo -archs build/librndt_ffi.a 2>/dev/null | wc -w)" -gt 1 ]; then ARCH_FLAGS=(--arch arm64 --arch x86_64); fi
(cd swift && swift build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"})
BIN="$(cd swift && swift build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --show-bin-path)/RNDevTools"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/RNDevTools"
cp assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Version from APP_VERSION (CI passes the tag, e.g. v1.2.3), else the nearest tag, else 0.0.0.
VERSION="${APP_VERSION:-$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || echo 0.0.0)}"
VERSION="${VERSION#v}"
BUILD="$(git rev-list --count HEAD 2>/dev/null || echo 1)"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>RN DevTools</string>
  <key>CFBundleDisplayName</key><string>RN DevTools</string>
  <key>CFBundleIdentifier</key><string>dev.rndt.RNDevTools</string>
  <key>CFBundleExecutable</key><string>RNDevTools</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>CFBundleURLTypes</key>
  <array><dict>
    <key>CFBundleURLName</key><string>dev.rndt.RNDevTools</string>
    <key>CFBundleURLSchemes</key><array><string>rndevtools</string></array>
  </dict></array>
</dict>
</plist>
PLIST

# Ad-hoc signature so Gatekeeper/launch services accept the bundle locally.
codesign --force --deep --sign - "$APP"
echo "Built $APP"
