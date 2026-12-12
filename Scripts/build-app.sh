#!/bin/bash
# Builds build/Usage Checker.app for this Mac, ad-hoc signed unless SIGN_IDENTITY is set.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product UsageChecker
BIN="$(swift build -c release --product UsageChecker --show-bin-path)/UsageChecker"
APP="build/Usage Checker.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/UsageChecker"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign "${SIGN_IDENTITY:--}" "$APP"
echo "Built $APP"
