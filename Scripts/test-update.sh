#!/bin/bash
# Has an old version update itself to a new one, for real, and checks the result.
#
#   ./Scripts/test-update.sh [--new-certificate]
#
# --new-certificate signs the new version with another certificate, as when moving to an Apple Developer ID.
#
# Sparkle's installer can't run in a sandbox, so it isn't Headroom that updates here. It's a stand-in with the same
# Updates.swift, the same Sparkle and the same signing and feed scripts, and nothing that could read a login. Its ID,
# certificate and key are made here and deleted afterwards, and the feed is on this Mac. Nothing shows on screen.
#
# A first try offers the update signed with the wrong key, which has to be refused.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
case "${1:-}" in "") MOVES="" ;; --new-certificate) MOVES=1 ;; *) echo "usage: test-update.sh [--new-certificate]" >&2; exit 1 ;; esac
# Not in the checkout: if that's in Documents, macOS asks whether Sparkle's installer may go there, and it waits.
WORK="$(cd "$(mktemp -d)" && pwd -P)"
ID=io.github.jaybirdzhang.Headroom.test
APP="$WORK/installed/Headroom.app"
SERVER="" STARTED=""
LOGS="$ROOT/.build/update-test-logs"
stop() { mkdir -p "$LOGS"; cp "$WORK"/*.log "$LOGS" 2>/dev/null || true; printf 'error: %s\n(logs are in %s)\n' "$1" "$LOGS" >&2; exit 1; }
# Only what runs from this test's own folder, and one at a time.
running() { ps -axwwo pid=,comm= | awk -v path="$APP/Contents/MacOS/Headroom" '{ pid = $1; sub(/^ *[0-9]+ /, ""); if ($0 == path) print pid }'; }
quit() { local pid; for pid in $(running) $STARTED; do kill "$pid" 2>/dev/null || true; done; STARTED=""; }
clean() {
  quit
  # Or it would write its settings once more on the way out.
  for _ in $(seq 20); do [ -n "$(running)" ] || break; sleep 0.2; done
  [ -z "$SERVER" ] || kill "$SERVER" 2>/dev/null || true
  launchctl remove "$ID-sparkle-updater" 2>/dev/null || true
  [ ! -f "$WORK/test.keychain-db" ] || security delete-keychain "$WORK/test.keychain-db"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$APP" 2>/dev/null || true
  # Sparkle and the stand-in keep a few files under the test's ID.
  defaults delete "$ID" 2>/dev/null || true
  rm -rf "$HOME/Library/Caches/$ID" "$HOME/Library/HTTPStorages/$ID" "$HOME/Library/Preferences/$ID.plist" "$WORK"
}
trap clean EXIT
mkdir -p "$WORK"/{installed,feed,new}

echo "Making a certificate, a key and two versions…"
KEYCHAIN="$WORK/test.keychain-db"
security create-keychain -p test "$KEYCHAIN"
security unlock-keychain -p test "$KEYCHAIN"
KEYCHAIN_PASSWORD=test ./Scripts/make-certificate.sh "Headroom Test Signing" "$KEYCHAIN"
export SIGN_IDENTITY="Headroom Test Signing" SIGN_KEYCHAIN="$KEYCHAIN"
NEW_IDENTITY=$SIGN_IDENTITY
if [ -n "$MOVES" ]; then
  NEW_IDENTITY="Headroom Other Signing"
  KEYCHAIN_PASSWORD=test ./Scripts/make-certificate.sh "$NEW_IDENTITY" "$KEYCHAIN"
fi
cat > "$WORK/key.swift" <<'SWIFT'
import CryptoKit
import Foundation
let key = Curve25519.Signing.PrivateKey()
try! key.rawRepresentation.base64EncodedString().write(toFile: CommandLine.arguments[1], atomically: true, encoding: .utf8)
print(key.publicKey.rawRepresentation.base64EncodedString())
SWIFT
PUBLIC_KEY=$(swift "$WORK/key.swift" "$WORK/key")
swift "$WORK/key.swift" "$WORK/wrong-key" >/dev/null
PORT=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')

RELEASE="$WORK/new" ./Scripts/build-app.sh >/dev/null 2>&1 || stop "the build failed."
cat > "$WORK/core.swift" <<'SWIFT'
import Foundation
extension URLSession { public static let headroom = URLSession(configuration: .ephemeral) }
SWIFT
cat > "$WORK/main.swift" <<'SWIFT'
import AppKit
let log = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().appending(path: "app.log")
func say(_ line: String) {
    guard let file = try? FileHandle(forWritingTo: log) else { return }
    _ = try? file.seekToEnd()
    try? file.write(contentsOf: Data((line + "\n").utf8))
}
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let updates = Updates()!
var isOpen = true
updates.isGlanceOpen = { isOpen }
say("started \(updates.version)\(Updates.isFirstLaunchAfterUpdate() ? " quietly" : "")")
@MainActor func follow() {
    say("\(updates.state)")
    // As if the glance were open when the update is ready, and closed three seconds later.
    if case .ready = updates.state {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            say("closed")
            isOpen = false
            updates.installIfClosed()
        }
    }
    withObservationTracking { _ = updates.state } onChange: { DispatchQueue.main.async { follow() } }
}
follow()
if CommandLine.arguments.contains("--check-updates") { updates.checkNow() }
// Never outlives the test for long.
DispatchQueue.main.asyncAfter(deadline: .now() + 120) { exit(0) }
app.run()
SWIFT
(
  cd "$WORK"
  swiftc -swift-version 6 -parse-as-library -emit-module -emit-library -static -module-name UsageCore core.swift -o libUsageCore.a
  # Like build-app.sh: Sparkle is there to compile against, and isn't linked.
  swiftc -swift-version 6 -Osize -I . -L . -lUsageCore -module-name Headroom -F "$ROOT/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64" \
    -Xlinker -dead_strip -Xlinker -dead_strip_dylibs main.swift "$ROOT/Sources/Headroom/Updates.swift" -o stand-in
) 2> "$WORK/build.log" || stop "the stand-in didn't compile."
! otool -L "$WORK/stand-in" | grep -q Sparkle || stop "Sparkle is linked into the stand-in."
version() {
  local plist="$1/Contents/Info.plist"
  cp "$WORK/stand-in" "$1/Contents/MacOS/Headroom"
  plutil -replace CFBundleIdentifier -string "$ID" "$plist"
  plutil -replace CFBundleVersion -string "$2" "$plist"
  plutil -replace CFBundleShortVersionString -string "0.0.$2" "$plist"
  plutil -replace SUFeedURL -string "http://127.0.0.1:$PORT/appcast.xml" "$plist"
  plutil -replace SUPublicEDKey -string "$PUBLIC_KEY" "$plist"
  plutil -replace NSAppTransportSecurity -json '{"NSAllowsLocalNetworking": true}' "$plist"
  ./Scripts/sign-app.sh "$1"
}
ditto "$WORK/new/Headroom.app" "$APP"
version "$APP" 1
SIGN_IDENTITY=$NEW_IDENTITY version "$WORK/new/Headroom.app" 2
NEW_CERTIFICATE=$(codesign -dr- "$WORK/new/Headroom.app" 2>/dev/null)
(cd "$WORK/new" && ditto -c -k --norsrc --noextattr --keepParent Headroom.app "$WORK/feed/Headroom.zip")
offer() { SPARKLE_KEY_FILE="$1" ./Scripts/make-appcast.sh "$WORK/new/Headroom.app" "$WORK/feed/Headroom.zip" "http://127.0.0.1:$PORT/Headroom.zip" > "$WORK/feed/appcast.xml"; }
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$WORK/feed" 2> "$WORK/server.log" &
SERVER=$!
disown
installed() { plutil -extract CFBundleVersion raw "$APP/Contents/Info.plist" 2>/dev/null || true; }

said() { grep -qF "$1" "$WORK/app.log"; }
start() {
  : > "$WORK/app.log"
  "$APP/Contents/MacOS/Headroom" --check-updates 2> "$WORK/$1.log" &
  STARTED=$!
  disown
}

echo "Offering an update signed with the wrong key…"
offer "$WORK/wrong-key"
start first
for _ in $(seq 30); do sleep 1; ! said failed || break; done
grep -q "GET /Headroom.zip" "$WORK/server.log" || stop "it never downloaded the update."
[ "$(installed)" = 1 ] || stop "it installed an update with the wrong signature!"
said 'failed("0.0.2 couldn' || stop "it didn't say that the update failed."
[ "$(running)" = "$STARTED" ] || stop "it isn't running any more."
quit
sleep 2
echo "  Refused, and still running."

# Only the key is different, so this also shows that the key is why the first one was refused.
echo "Offering the real one…"
offer "$WORK/key"
OLD_CERTIFICATE=$(codesign -dr- "$APP" 2>/dev/null)
start second
for _ in $(seq 60); do
  sleep 1
  NOW=$(running)
  if said "started 0.0.2" && [ -n "$NOW" ] && [ "$NOW" != "$STARTED" ]; then break; fi
done
[ "$(installed)" = 2 ] || stop "it's still version 1 after a minute."
said closed || stop "it didn't wait for the glance to close."
echo "  Version 2 is in place, and waited until nothing was open."
codesign --verify --deep --strict "$APP" || stop "the new version's signature is broken."
[ "$(codesign -dr- "$APP" 2>/dev/null)" = "$NEW_CERTIFICATE" ] || stop "the new version is signed by someone else."
if [ -n "$MOVES" ]; then
  [ "$NEW_CERTIFICATE" != "$OLD_CERTIFICATE" ] || stop "both versions have the same certificate."
  echo "  It moved to the new certificate, and its signature is whole."
else
  [ "$NEW_CERTIFICATE" = "$OLD_CERTIFICATE" ] || stop "the certificate changed."
  echo "  It has the same certificate, and its signature is whole."
fi
[ -n "$NOW" ] && [ "$NOW" != "$STARTED" ] || stop "the new version didn't start."
sleep 4
[ "$(running)" = "$NOW" ] || stop "the new version started, but didn't last."
said "started 0.0.2 quietly" || stop "the new version doesn't know it follows an update."
echo "  It started by itself, knows not to greet, and is still running."
echo "Updates work."
