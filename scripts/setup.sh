#!/usr/bin/env bash
# Builds the app from source and puts it in /Applications.
#
# Build-from-source is the primary channel on purpose: a locally built binary is never
# quarantined, so no Gatekeeper warning ever appears and nobody is ever asked to
# "just sign it yourself" - which would mean trusting something they had not checked.
set -euo pipefail

cd "$(dirname "$0")/.."

if ! command -v swift >/dev/null; then
    echo "Xcode command line tools are needed: xcode-select --install"
    exit 1
fi

if ! system_profiler SPAudioDataType 2>/dev/null | grep -qi blackhole; then
    echo "BlackHole 2ch is not installed. Get it from"
    echo "  https://existential.audio/blackhole/"
    echo "and run this again."
    exit 1
fi

swift build -c release
./scripts/bundle-app.sh .build/release/XM5App XM5HeadTracking dev.slothiesmooth.xm5 true

# Asked to quit rather than killed: a running copy holds the system output, and only a
# clean shutdown gives it back. Killing it here would leave the user in silence with a
# new build sitting in /Applications.
if pgrep -x XM5HeadTracking >/dev/null; then
    echo "Quitting the running copy first..."
    osascript -e 'tell application "XM5HeadTracking" to quit' >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do
        pgrep -x XM5HeadTracking >/dev/null || break
        sleep 0.25
    done
fi

rm -rf /Applications/XM5HeadTracking.app
cp -R build/XM5HeadTracking.app /Applications/
open /Applications/XM5HeadTracking.app

echo "Installed. The icon is in your menu bar."
