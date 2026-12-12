#!/bin/bash
# Builds build/Headroom.app for this Mac, ad-hoc signed unless SIGN_IDENTITY is set.
# ICON=design/AppIcon-levels.icns brings back the first icon.
set -euo pipefail
cd "$(dirname "$0")/.."
FLAGS=(
  -c release --product Headroom
  -Xswiftc -Osize
  -Xswiftc -Xfrontend -Xswiftc -internalize-at-link
  -Xlinker -dead_strip
  -Xlinker -exported_symbols_list -Xlinker /dev/null
)
swift build "${FLAGS[@]}"
BIN="$(swift build "${FLAGS[@]}" --show-bin-path)/Headroom"
APP="build/Headroom.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# A new file, so a Headroom that's running keeps the one it started from.
rm -f "$APP/Contents/MacOS/Headroom"
cp "$BIN" "$APP/Contents/MacOS/Headroom"
strip "$APP/Contents/MacOS/Headroom"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp "${ICON:-Resources/AppIcon.icns}" "$APP/Contents/Resources/AppIcon.icns"
# The licenses ask to travel with every copy.
cp LICENSE THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/"
codesign --force --sign "${SIGN_IDENTITY:--}" "$APP"
# So Finder notices a new icon.
touch "$APP"
echo "Built $APP"
