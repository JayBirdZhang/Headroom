#!/bin/bash
# Packs Headroom.app into a disk image that opens to the app, an arrow and Applications. make-release.sh runs it.
#
#   ./Scripts/make-dmg.sh <folder>/Headroom.app <image>.dmg
#
# Nothing shows up in Finder while it works: the images are mounted hidden, in a temporary folder.
set -euo pipefail
APP=${1:?usage: make-dmg.sh app image.dmg}
DMG=${2:?usage: make-dmg.sh app image.dmg}
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK=$(mktemp -d)
MOUNT="$WORK/mount"
trap '[ ! -d "$MOUNT" ] || hdiutil detach -quiet -force "$MOUNT" 2>/dev/null || true; rm -rf "$WORK"' EXIT
# macOS 27 warns that hdiutil's attach is on its way out. Its replacement isn't in macOS 15, which builds this too.
mount() { mkdir -p "$MOUNT"; hdiutil attach "$1" "$2" -quiet -nobrowse -noautoopen -mountpoint "$MOUNT" 2>/dev/null; }
unmount() { for _ in 1 2 3 4 5; do hdiutil detach -quiet "$MOUNT" 2>/dev/null && return; sleep 1; done; hdiutil detach -force "$MOUNT"; }

NOTE="macOS stops it the first time, because it doesn't know the developer.
In System Settings, Privacy & Security, click Open Anyway. You only do this once."
case "${SIGN_IDENTITY:-}" in "Developer ID"*) NOTE="" ;; esac
swift "$HERE/dmg-background.swift" "$WORK" "$NOTE"
mkdir -p "$WORK/stage/.background"
tiffutil -cathidpicheck "$WORK/background.png" "$WORK/background@2x.png" -out "$WORK/stage/.background/background.tiff" >/dev/null 2>&1
ditto --norsrc --noextattr "$APP" "$WORK/stage/Headroom.app"
ln -s /Applications "$WORK/stage/Applications"

hdiutil create -quiet -srcfolder "$WORK/stage" -volname Headroom -fs HFS+ -format UDRW -ov "$WORK/open.dmg"
mount "$WORK/open.dmg" -readwrite
"$HERE/dmg-layout.py" "$MOUNT"
rm -rf "$MOUNT/.fseventsd" "$MOUNT/.Trashes"
unmount
rm -f "$DMG"
hdiutil convert -quiet "$WORK/open.dmg" -format ULMO -o "$DMG"
# Only with an Apple certificate. macOS won't open a downloaded image signed with any other, but opens an unsigned one.
# The app inside is signed either way.
case "${SIGN_IDENTITY:-}" in "Developer ID"*) codesign --sign "$SIGN_IDENTITY" --timestamp ${SIGN_KEYCHAIN:+--keychain "$SIGN_KEYCHAIN"} "$DMG" ;; esac

# What people will get: the layout is there, and the app inside is the one that was signed.
hdiutil verify -quiet "$DMG"
mount "$DMG" -readonly
"$HERE/dmg-layout.py" --check "$MOUNT"
codesign --verify --deep --strict "$MOUNT/Headroom.app"
unmount
echo "Disk image: $DMG"
