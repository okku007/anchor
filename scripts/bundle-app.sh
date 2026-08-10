#!/usr/bin/env bash
# Assembles a .app bundle around a SwiftPM executable.
#
# SwiftPM cannot produce .app bundles, and a menu-bar app needs LSUIElement in an
# Info.plist. Assembling the bundle invalidates the signature the linker applied, so
# this re-signs ad-hoc. Ad-hoc signing is mandatory on Apple silicon just to execute;
# it is NOT a Gatekeeper workaround and must never be described as one.
set -euo pipefail

EXECUTABLE="${1:?usage: bundle-app.sh <executable> <app-name> <bundle-id> [ui-element]}"
APP_NAME="${2:?missing app name}"
BUNDLE_ID="${3:?missing bundle id}"
UI_ELEMENT="${4:-false}"

APP="build/${APP_NAME}.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$EXECUTABLE" "$APP/Contents/MacOS/${APP_NAME}"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
    <key>CFBundleName</key><string>${APP_NAME}</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><${UI_ELEMENT}/>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP"
echo "built $APP"
