#!/bin/bash
# Makes everything a release needs, in build/releases/<version>. See docs/RELEASING.md.
#
#   ./Scripts/make-release.sh notes.md [--reason "why it's slower, heavier or bigger"] [--no-bench]
#
# --no-bench is for a small release: it still compares sizes, but doesn't time anything.
#
# The version and build number come from Resources/Info.plist. It never pushes, tags or publishes: it ends by printing
# the commands that do. Keep build/releases, because the next release is measured against this one.
#
# Moving to an Apple Developer ID takes two settings and no changes here:
#   SIGN_IDENTITY="Developer ID Application: …" NOTARY_PROFILE=headroom ./Scripts/make-release.sh notes.md
# where the profile comes from `xcrun notarytool store-credentials headroom`.
set -euo pipefail
cd "$(dirname "$0")/.."
stop() { printf 'error: %s\n' "$1" >&2; exit 1; }
step() { printf '\n%s\n' "$1"; }
usage() { stop 'usage: make-release.sh notes.md [--reason "why it'"'"'s slower, heavier or bigger"] [--no-bench]'; }
NOTES="" REASON="" TIMED=1
while [ $# -gt 0 ]; do
  case "$1" in
    --reason) REASON=${2:-}; [ -n "$REASON" ] || usage; shift 2 ;;
    --no-bench) TIMED=""; shift ;;
    -*) usage ;;
    *) [ -z "$NOTES" ] || usage; NOTES=$1; shift ;;
  esac
done
[ -n "$NOTES" ] || usage
[ -s "$NOTES" ] || stop "there's nothing in $NOTES. Write what's new in this version there."

REPO=JayBirdZhang/Headroom
TOOLS=.build/artifacts/sparkle/Sparkle/bin
export SIGN_IDENTITY=${SIGN_IDENTITY:-Headroom Signing}
plist() { /usr/libexec/PlistBuddy -c "Print :$1" Resources/Info.plist 2>/dev/null; }
VERSION=$(plist CFBundleShortVersionString) BUILD=$(plist CFBundleVersion)
ALL=build/releases
OUT="$ALL/$VERSION"

# Everything that would stop it later is checked first.
PUBLIC_KEY=$(plist SUPublicEDKey) || stop "Info.plist has no update key yet. Run ./Scripts/setup-signing.sh once."
security find-identity -p codesigning ${SIGN_KEYCHAIN:+"$SIGN_KEYCHAIN"} | grep -qF "\"$SIGN_IDENTITY\"" \
  || stop "the certificate \"$SIGN_IDENTITY\" isn't in your keychain. Run ./Scripts/setup-signing.sh, or restore its backup."
[ -x "$TOOLS/generate_keys" ] || swift package resolve
if [ -z "${SPARKLE_KEY_FILE:-}" ]; then
  [ "$("$TOOLS/generate_keys" --account headroom -p 2>/dev/null)" = "$PUBLIC_KEY" ] \
    || stop "the update key in your keychain isn't the one in Info.plist. Restore its backup: people's copies only accept that one."
fi
case "$SIGN_IDENTITY" in
  "Developer ID"*) [ -n "${NOTARY_PROFILE:-}" ] || stop "a Developer ID release has to be notarized, so set NOTARY_PROFILE too." ;;
esac
[ -z "$(git status --porcelain -- Sources Resources Scripts Package.swift Package.resolved LICENSE THIRD_PARTY_NOTICES.md)" ] \
  || stop "there are changes that aren't committed. A release has to match its source."
# The newest one, whatever order they were made in.
PREVIOUS=$(cd "$ALL" 2>/dev/null && ls -d */sizes.txt 2>/dev/null | cut -d/ -f1 | grep -vxF "$VERSION" | sort -V | tail -1 || true)
size() { awk -v key="$1" '$1 == key { print $2 }' "$2/sizes.txt"; }
if [ -n "$PREVIOUS" ] && [ "$BUILD" -le "$(size build "$ALL/$PREVIOUS")" ]; then
  stop "build $BUILD isn't newer than $PREVIOUS's. Raise CFBundleVersion in Info.plist, or nobody gets the update."
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
# The notes may be the ones from last time, in the folder that's about to go.
cp "$NOTES" "$WORK/notes.md"

step "Testing"
swift test 2>&1 | tail -1

step "Building $VERSION ($BUILD) for Apple Silicon and Intel"
rm -rf "$OUT"
mkdir -p "$OUT"
cp "$WORK/notes.md" "$OUT/notes.md"
RELEASE="$OUT" ./Scripts/build-app.sh | tail -1
APP="$OUT/Headroom.app"
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
for binary in "$APP/Contents/MacOS/Headroom" "$SPARKLE/Sparkle" "$SPARKLE/Autoupdate" "$SPARKLE/Updater.app/Contents/MacOS/Updater"; do
  [ "$(lipo -archs "$binary" | tr ' ' '\n' | sort | xargs)" = "arm64 x86_64" ] || stop "$binary isn't for both kinds of Mac."
done

# No extended attributes: they'd come out as stray files and break the signature. Level 9 shrinks the update archive.
pack() {
  rm -f "$2"
  local dest; dest="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
  (cd "$(dirname "$1")" && zip -9 -y -q -r -X "$dest" "$(basename "$1")")
}
notarize() { xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait; }
if [ -n "${NOTARY_PROFILE:-}" ]; then
  step "Notarizing"
  pack "$APP" "$OUT/Headroom.zip"
  notarize "$OUT/Headroom.zip"
  xcrun stapler staple "$APP"
fi

step "Packing"
pack "$APP" "$OUT/Headroom.zip"
ditto -x -k "$OUT/Headroom.zip" "$WORK"
codesign --verify --deep --strict "$WORK/Headroom.app"
./Scripts/make-dmg.sh "$APP" "$OUT/Headroom.dmg"
if [ -n "${NOTARY_PROFILE:-}" ]; then
  notarize "$OUT/Headroom.dmg"
  xcrun stapler staple "$OUT/Headroom.dmg"
fi
./Scripts/make-appcast.sh "$APP" "$OUT/Headroom.zip" "https://github.com/$REPO/releases/download/v$VERSION/Headroom.zip" > "$OUT/appcast.xml"
xmllint --noout "$OUT/appcast.xml"
(cd "$OUT" && shasum -a 256 Headroom.dmg Headroom.zip > checksums.txt)

bytes() { stat -f %z "$1"; }
cat > "$WORK/sizes.txt" <<TEXT
build $BUILD
download $(bytes "$OUT/Headroom.dmg")
update $(bytes "$OUT/Headroom.zip")
app $(find "$APP" -type f -exec stat -f %z {} + | awk '{ sum += $1 } END { print sum }')
binary $(bytes "$APP/Contents/MacOS/Headroom")
TEXT

step "Measuring"
if [ -n "$TIMED" ]; then
  BENCH=(--quick --only size,launch,memory,idle --save-artifacts "$OUT/bench" --out "$OUT/bench.json")
  # The last one that was timed, which may not be the last release.
  BENCHED=$(cd "$ALL" && ls -d */bench/manifest.json 2>/dev/null | cut -d/ -f1 | grep -vxF "$VERSION" | sort -V | tail -1 || true)
  [ -z "$BENCHED" ] || BENCH+=(--compare "$ALL/$BENCHED/bench")
  ./Scripts/bench "${BENCH[@]}" 2> "$OUT/bench.txt" || { tail -5 "$OUT/bench.txt" >&2; stop "the benchmark didn't finish."; }
else
  echo '{"departments": {}}' > "$OUT/bench.json"
fi
mb() { awk -v n="$1" 'BEGIN { printf "%.2f MB", n / 1e6 }'; }
printf '\n%-22s %12s %12s\n' "" "${PREVIOUS:-}" "$VERSION"
while read -r key label; do
  before=""
  [ -z "$PREVIOUS" ] || before=$(mb "$(size "$key" "$ALL/$PREVIOUS")")
  printf '%-22s %12s %12s\n' "$label" "$before" "$(mb "$(size "$key" "$WORK")")"
done <<TEXT
download Disk image
update Update
app App on disk
binary Headroom itself
TEXT

if WORSE=$(./Scripts/worse.py "$OUT/bench.json" ${PREVIOUS:+"$ALL/$PREVIOUS/sizes.txt" "$WORK/sizes.txt"}); then
  echo "Nothing got clearly worse."
else
  printf '\nWorse than %s:\n%s\n' "$PREVIOUS" "$WORSE"
  [ -n "$REASON" ] || stop "find out why. If it's worth it, run this again with --reason \"…\""
fi
# Written last, so a release that stopped doesn't become the one to beat.
cp "$WORK/sizes.txt" "$OUT/sizes.txt"
if [ -n "$REASON" ]; then printf -- '- **%s.** %s\n' "$VERSION" "$REASON" >> docs/RELEASING.md; fi

DOWNLOAD=$(awk -v n="$(size download "$OUT")" 'BEGIN { printf "%.1f MB", n / 1e6 }')
swift Scripts/make-badges.swift "$VERSION" "$DOWNLOAD"
sed -i '' -E \
  -e "s/alt=\"Release: [^\"]*\"/alt=\"Release: $VERSION\"/" -e "s/alt=\"Download: [^\"]*\"/alt=\"Download: $DOWNLOAD\"/" \
  -e "s/^- \*\*Tiny\.\*\* [0-9.]+ MB/- **Tiny.** $DOWNLOAD/" README.md

step "Headroom $VERSION is ready in $OUT. Nothing has been published."
cat <<TEXT
Open $OUT/Headroom.dmg and try the app. Then:

  git add README.md docs && git commit -m "Release $VERSION"
  git push origin main
  gh release create v$VERSION $OUT/Headroom.dmg $OUT/Headroom.zip $OUT/appcast.xml $OUT/checksums.txt \\
    --repo $REPO --target main --title "Headroom $VERSION" --notes-file $OUT/notes.md
TEXT
