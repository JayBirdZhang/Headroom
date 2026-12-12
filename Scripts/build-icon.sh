#!/bin/bash
# Makes Resources/AppIcon.icns from design/AppIcon.icon, which opens in Apple's Icon Composer.
# The app ships this flat file. The layered one adds 1.6 MB for an icon that's never in the Dock.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="$(mktemp -d)"
xcrun actool "$PWD/design/AppIcon.icon" --compile "$OUT" --app-icon AppIcon --platform macosx \
  --minimum-deployment-target 14.0 --output-partial-info-plist "$OUT/info.plist" >/dev/null
cp "$OUT/AppIcon.icns" Resources/AppIcon.icns
python3 Scripts/optimize-icns.py Resources/AppIcon.icns
