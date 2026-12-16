#!/usr/bin/env bash
# Builds "build/Slack To-dos.app" (release, universal: Apple silicon and Intel, ad-hoc signed).
# The version comes from the VERSION file.
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="Slack To-dos"
APP="build/${APP_NAME}.app"
VERSION="$(tr -d '[:space:]' < VERSION)"
ARCHS=(--arch arm64 --arch x86_64)

echo "→ Compiling (release)…"
swift build -c release --disable-sandbox "${ARCHS[@]}"
BIN_DIR="$(swift build -c release --disable-sandbox "${ARCHS[@]}" --show-bin-path)"

echo "→ Assembling ${APP}…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/SlackTodos" "$APP/Contents/MacOS/SlackTodos"
cp Sources/SlackTodos/Resources/companion.js Sources/SlackTodos/Resources/companion.css "$APP/Contents/Resources/"

echo "→ Drawing icon…"
rm -rf build/AppIcon.iconset
swift scripts/make-icon.swift build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>${APP_NAME}</string>
  <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
  <key>CFBundleIdentifier</key><string>local.slacktodos.companion</string>
  <key>CFBundleExecutable</key><string>SlackTodos</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticTermination</key><false/>
  <key>NSSupportsSuddenTermination</key><false/>
</dict>
</plist>
PLIST

echo "→ Signing (ad hoc)…"
codesign --force --sign - --timestamp=none "$APP"
codesign --verify --strict "$APP"

echo "✓ Built $(pwd)/${APP}"
