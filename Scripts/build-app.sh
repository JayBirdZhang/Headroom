#!/bin/bash
# Builds build/Headroom.app for this Mac, ad-hoc signed unless SIGN_IDENTITY is set (see sign-app.sh).
# ICON=design/AppIcon-levels.icns brings back the first icon.
#
# With RELEASE=<folder> it builds <folder>/Headroom.app instead, for Apple Silicon and Intel and able to update
# itself. That's for make-release.sh. The quick build stays as you made it, with no updates.
set -euo pipefail
cd "$(dirname "$0")/.."
RELEASE=${RELEASE:-}
FLAGS=(
  -c release --product Headroom
  -Xswiftc -Osize
  -Xswiftc -Xfrontend -Xswiftc -internalize-at-link
  -Xswiftc -Xfrontend -Xswiftc -disable-reflection-names
  -Xswiftc -Xfrontend -Xswiftc -mergeable-traps
  -Xlinker -dead_strip
  -Xlinker -exported_symbols_list -Xlinker /dev/null
)
[ -z "$RELEASE" ] || FLAGS+=(--arch arm64 --arch x86_64)
swift build "${FLAGS[@]}"
BIN="$(swift build "${FLAGS[@]}" --show-bin-path)/Headroom"
if otool -L "$BIN" | grep -q Sparkle; then
  echo "error: Sparkle is linked, so it would load at every launch. See Updates.swift." >&2
  exit 1
fi
APP="${RELEASE:-build}/Headroom.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
# A new file, so a Headroom that's running keeps the one it started from.
rm -f "$APP/Contents/MacOS/Headroom"
cp "$BIN" "$APP/Contents/MacOS/Headroom"
strip "$APP/Contents/MacOS/Headroom"
rm -f "$APP/Contents/Info.plist"
cp Resources/Info.plist "$APP/Contents/Info.plist"
[ -n "$RELEASE" ] || /usr/libexec/PlistBuddy -c "Delete :SUFeedURL" "$APP/Contents/Info.plist"
cp "${ICON:-Resources/AppIcon.icns}" "$APP/Contents/Resources/AppIcon.icns"
# The licenses ask to travel with every copy.
cp LICENSE THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/"

# Only what installing an update takes. The app has its own words and buttons for it, and isn't sandboxed, so Sparkle's
# windows, their translations and its XPC services would never be used.
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
rm -rf "$SPARKLE"
ditto --norsrc --noextattr .build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework "$SPARKLE"
for part in Headers PrivateHeaders Modules XPCServices; do rm -rf "${SPARKLE:?}/$part" "$SPARKLE/Versions/B/$part"; done
find "$SPARKLE/Versions/B/Resources" -mindepth 1 -maxdepth 1 ! -name Info.plist -exec rm -rf {} +
for binary in Sparkle Autoupdate Updater.app/Contents/MacOS/Updater; do
  binary="$SPARKLE/Versions/B/$binary"
  [ -n "$RELEASE" ] || lipo "$binary" -thin "$(uname -m)" -output "$binary"
  # The old signature goes with it, and sign-app.sh makes a new one.
  strip -x "$binary" 2>/dev/null
done

./Scripts/sign-app.sh "$APP"
# So Finder notices a new icon.
touch "$APP"
echo "Built $APP"
