#!/bin/bash
# Redraws the README's images in docs/images from the app's own views, with made-up data.
#
#   ./Scripts/readme-images.sh
#
# `--snapshot` quits before the app starts and reads no logins. A sandbox makes sure of it: no network,
# an empty home folder, and no access to the folders where real logins and history are kept.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/home" "$WORK/shots" docs/images

swift build --product Headroom
cat > "$WORK/no-logins.sb" <<SB
(version 1)
(allow default)
(deny network*)
(deny file-read*
  (subpath "$HOME/.claude") (subpath "$HOME/.config") (subpath "$HOME/.gemini") (subpath "$HOME/.t3")
  (subpath "$HOME/Library/Application Support") (subpath "$HOME/Library/Cookies")
  (subpath "$HOME/Library/Keychains") (subpath "$HOME/Library/Preferences"))
; The checkout itself may be in one of those.
(allow file-read* (subpath "$PWD"))
SB
env -i PATH=/usr/bin:/bin HOME="$WORK/home" CFFIXED_USER_HOME="$WORK/home" TMPDIR="$WORK/" \
  sandbox-exec -f "$WORK/no-logins.sb" "$(swift build --show-bin-path)/Headroom" --snapshot "$WORK/shots" --clear

sips -s format png -Z 256 Resources/AppIcon.icns --out docs/images/icon.png >/dev/null
swift Scripts/readme-images.swift "$WORK/shots" docs/images
ls -l docs/images
