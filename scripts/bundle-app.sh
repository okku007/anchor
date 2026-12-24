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
ICON="${5:-assets/logo/AppIcon.icns}"

APP="build/${APP_NAME}.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$EXECUTABLE" "$APP/Contents/MacOS/${APP_NAME}"

# Optional so the script still assembles a runnable bundle before an icon exists. Without
# one macOS falls back to the generic blank document in Finder, the Dock and Cmd-Tab.
ICON_KEY=""
if [ -f "$ICON" ]; then
    cp "$ICON" "$APP/Contents/Resources/AppIcon.icns"
    ICON_KEY="<key>CFBundleIconFile</key><string>AppIcon</string>"
fi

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
    ${ICON_KEY}

    <!-- TCC judges the bundle, not the code. The CLI has always inherited the
         terminal's grants, which is why every hardware pass through Stage 2 passed
         while a bundle without these keys was broken in two different ways. -->

    <!-- Reading BlackHole is microphone access as far as TCC is concerned. Without
         this key the capture is never authorised and the HAL hands the engine silent
         buffers: head tracking looks alive and there is no sound. -->
    <key>NSMicrophoneUsageDescription</key>
    <string>Spatial audio reads the sound your Mac is already playing from the BlackHole virtual device so it can render it around your head. Your earbuds' own microphone is never opened.</string>

    <!-- requestReconnect() reaches IOBluetooth to cycle the earbuds' link when the
         head-tracking sensor stops reporting. Without this key TCC does not refuse the
         call - it kills the process, which also skips RenderSession.stop() and leaves
         the system output stranded on BlackHole. -->
    <key>NSBluetoothAlwaysUsageDescription</key>
    <string>Reconnecting your earbuds cycles their Bluetooth link, which is what brings the head-tracking sensor back when it stops reporting.</string>
</dict>
</plist>
PLIST

# SwiftPM puts each target's resources in a sibling .bundle beside the executable, and
# Bundle.module resolves them through the main bundle's resource path. Copying only the
# binary produces an app that launches and then cannot find the HRIR table. Only this
# package's own: a build folder from before the rename still has the old bundles in it.
for bundle in "$(dirname "$EXECUTABLE")"/anchor_*.bundle; do
    [ -e "$bundle" ] || continue
    cp -R "$bundle" "$APP/Contents/Resources/"
done

codesign --force --sign - "$APP"
echo "built $APP"
