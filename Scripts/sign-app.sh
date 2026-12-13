#!/bin/bash
# Signs an app from the inside out: Sparkle's two helpers, Sparkle, then the app. build-app.sh runs it.
#
#   ./Scripts/sign-app.sh build/Headroom.app
#
# SIGN_IDENTITY is the certificate's name; without one, the app is signed ad hoc, which is enough for this Mac.
# SIGN_KEYCHAIN looks for it in one keychain only. A "Developer ID" certificate also turns on what Apple's
# notarization asks for: the hardened runtime and a timestamp. The hardened runtime needs a certificate with a team,
# or the app couldn't load Sparkle, so a self-signed one goes without.
set -euo pipefail
APP=${1:?usage: sign-app.sh app}
IDENTITY=${SIGN_IDENTITY:--}
FLAGS=(--force --sign "$IDENTITY")
[ -z "${SIGN_KEYCHAIN:-}" ] || FLAGS+=(--keychain "$SIGN_KEYCHAIN")
case "$IDENTITY" in
  "Developer ID"*) FLAGS+=(--options runtime --timestamp) ;;
  *) FLAGS+=(--timestamp=none) ;;
esac
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
for part in "$SPARKLE/Versions/B/Autoupdate" "$SPARKLE/Versions/B/Updater.app" "$SPARKLE" "$APP"; do
  codesign "${FLAGS[@]}" "$part" 2>&1 | grep -v "replacing existing signature" || [ "${PIPESTATUS[0]}" = 0 ]
done
codesign --verify --deep --strict "$APP"
