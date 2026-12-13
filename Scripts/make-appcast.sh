#!/bin/bash
# Writes the feed that tells installed copies about a new version. make-release.sh runs it.
#
#   ./Scripts/make-appcast.sh <app> <zip of the app> <address the zip will have>
#
# The zip is signed with Sparkle's key from the keychain, or the one in SPARKLE_KEY_FILE.
# Updates.swift reads the three sparkle: lines, and only ever the first version, so there's just one.
set -euo pipefail
APP=${1:?usage: make-appcast.sh app zip address} ZIP=${2:?} ADDRESS=${3:?}
TOOLS="$(cd "$(dirname "$0")/.." && pwd)/.build/artifacts/sparkle/Sparkle/bin"
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Contents/Info.plist"; }
if [ -n "${SPARKLE_KEY_FILE:-}" ]; then KEY=(--ed-key-file "$SPARKLE_KEY_FILE"); else KEY=(--account headroom); fi
SIGNATURE=$("$TOOLS/sign_update" "${KEY[@]}" "$ZIP")
cat <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Headroom</title>
    <item>
      <title>$(plist CFBundleShortVersionString)</title>
      <pubDate>$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
      <sparkle:version>$(plist CFBundleVersion)</sparkle:version>
      <sparkle:shortVersionString>$(plist CFBundleShortVersionString)</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$(plist LSMinimumSystemVersion)</sparkle:minimumSystemVersion>
      <enclosure url="$ADDRESS" $SIGNATURE type="application/octet-stream"/>
    </item>
  </channel>
</rss>
XML
