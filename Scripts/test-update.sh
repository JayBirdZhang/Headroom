#!/bin/bash
# Has an old version of Headroom update itself to a new one, for real, and checks the result.
#
#   ./Scripts/test-update.sh
#
# Both are release builds with an ID, a certificate and an update key of their own, made here and deleted afterwards.
# The feed is on this Mac. A first try offers the update signed with the wrong key, which has to be refused.
#
# Sparkle starts the new version itself, from outside any sandbox, so the sandbox is inside the app: its executable is
# a tiny launcher that can only start the real one with made-up data, away from your logins and history. The notch
# opens for a moment. Your own Headroom isn't touched.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
WORK="$ROOT/.build/update-test"
ID=io.github.jaybirdzhang.Headroom.test
APP="$WORK/installed/Headroom.app"
SERVER="" STARTED=""
LOGS="$ROOT/.build/update-test-logs"
stop() { mkdir -p "$LOGS"; cp "$WORK"/*.log "$LOGS" 2>/dev/null || true; printf 'error: %s\n(logs are in %s)\n' "$1" "$LOGS" >&2; exit 1; }
# Only what runs from this test's own folder, and one at a time.
running() { ps -axwwo pid=,comm= | awk -v path="$APP/Contents/MacOS/Headroom-app" '{ pid = $1; sub(/^ *[0-9]+ /, ""); if ($0 == path) print pid }'; }
quit() { local pid; for pid in $(running) $STARTED; do kill "$pid" 2>/dev/null || true; done; STARTED=""; }
clean() {
  quit
  [ -z "$SERVER" ] || kill "$SERVER" 2>/dev/null || true
  launchctl remove "$ID-sparkle-updater" 2>/dev/null || true
  [ ! -f "$WORK/test.keychain-db" ] || security delete-keychain "$WORK/test.keychain-db"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$APP" 2>/dev/null || true
  # Sparkle's installer runs outside the sandbox, and keeps its own files under the test's ID.
  defaults delete "$ID" 2>/dev/null || true
  rm -rf "$HOME/Library/Caches/$ID" "$HOME/Library/HTTPStorages/$ID" "$WORK"
}
trap clean EXIT
rm -rf "$WORK"
mkdir -p "$WORK"/{installed,feed,home,tmp,new}

echo "Making a certificate, a key and two versions…"
KEYCHAIN="$WORK/test.keychain-db"
security create-keychain -p test "$KEYCHAIN"
security unlock-keychain -p test "$KEYCHAIN"
KEYCHAIN_PASSWORD=test ./Scripts/make-certificate.sh "Headroom Test Signing" "$KEYCHAIN"
export SIGN_IDENTITY="Headroom Test Signing" SIGN_KEYCHAIN="$KEYCHAIN"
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

cat > "$WORK/guard.sb" <<SB
(version 1)
(allow default)
(deny network-outbound (remote ip))
(allow network-outbound (remote ip "localhost:$PORT"))
(deny file-read* (subpath "$HOME"))
(allow file-read-metadata (subpath "$HOME"))
(allow file-read* (subpath "$WORK"))
(deny file-write* (subpath "$HOME"))
(allow file-write* (subpath "$WORK"))
(deny mach-lookup (global-name "com.apple.SecurityServer") (global-name "com.apple.securityd.xpc"))
SB
cat > "$WORK/launcher.c" <<'C'
#include <stdlib.h>
#include <unistd.h>
int main(int argc, char **argv) {
    setenv("HOME", WORK "/home", 1);
    setenv("CFFIXED_USER_HOME", WORK "/home", 1);
    setenv("TMPDIR", WORK "/tmp/", 1);
    char *words[] = {"sandbox-exec", "-f", WORK "/guard.sb", WORK "/installed/Headroom.app/Contents/MacOS/Headroom-app",
                     "--demo", argc > 1 ? argv[1] : 0, 0};
    execv("/usr/bin/sandbox-exec", words);
    return 1;
}
C
clang -arch arm64 -arch x86_64 -DWORK="\"$WORK\"" -o "$WORK/launcher" "$WORK/launcher.c"

RELEASE="$WORK/new" ./Scripts/build-app.sh >/dev/null 2>&1 || stop "the build failed."
version() {
  local plist="$1/Contents/Info.plist"
  mv "$1/Contents/MacOS/Headroom" "$1/Contents/MacOS/Headroom-app" 2>/dev/null
  cp "$WORK/launcher" "$1/Contents/MacOS/Headroom"
  plutil -replace CFBundleIdentifier -string "$ID" "$plist"
  plutil -replace CFBundleVersion -string "$2" "$plist"
  plutil -replace CFBundleShortVersionString -string "0.0.$2" "$plist"
  plutil -replace SUFeedURL -string "http://127.0.0.1:$PORT/appcast.xml" "$plist"
  plutil -replace SUPublicEDKey -string "$PUBLIC_KEY" "$plist"
  plutil -replace NSAppTransportSecurity -json '{"NSAllowsLocalNetworking": true}' "$plist"
  # sign-app.sh signs the app last, so what's next to its executable goes first.
  codesign --force --sign "$SIGN_IDENTITY" --keychain "$KEYCHAIN" --timestamp=none "$1/Contents/MacOS/Headroom-app" 2>/dev/null
  ./Scripts/sign-app.sh "$1"
}
ditto "$WORK/new/Headroom.app" "$APP"
version "$APP" 1
version "$WORK/new/Headroom.app" 2
(cd "$WORK/new" && ditto -c -k --norsrc --noextattr --keepParent Headroom.app "$WORK/feed/Headroom.zip")
offer() { SPARKLE_KEY_FILE="$1" ./Scripts/make-appcast.sh "$WORK/new/Headroom.app" "$WORK/feed/Headroom.zip" "http://127.0.0.1:$PORT/Headroom.zip" > "$WORK/feed/appcast.xml"; }
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$WORK/feed" 2> "$WORK/server.log" &
SERVER=$!
installed() { plutil -extract CFBundleVersion raw "$APP/Contents/Info.plist" 2>/dev/null || true; }

echo "Offering an update signed with the wrong key…"
offer "$WORK/wrong-key"
env -i PATH=/usr/bin:/bin "$APP/Contents/MacOS/Headroom" --check-updates 2> "$WORK/first.log" &
STARTED=$!
sleep 15
grep -q "GET /Headroom.zip" "$WORK/server.log" || stop "it never downloaded the update: $(tail -3 "$WORK/first.log")"
[ "$(installed)" = 1 ] || stop "it installed an update with the wrong signature!"
[ "$(running)" = "$STARTED" ] || stop "it isn't running any more."
quit
sleep 2
echo "  Refused, and still running."

echo "Offering the real one…"
offer "$WORK/key"
OLD_CERTIFICATE=$(codesign -dr- "$APP" 2>/dev/null)
env -i PATH=/usr/bin:/bin "$APP/Contents/MacOS/Headroom" --check-updates 2> "$WORK/second.log" &
STARTED=$!
for _ in $(seq 60); do
  sleep 1
  NOW=$(running)
  if [ "$(installed)" = 2 ] && [ -n "$NOW" ] && [ "$NOW" != "$STARTED" ]; then break; fi
done
[ "$(installed)" = 2 ] || stop "it's still version 1 after a minute: $(tail -3 "$WORK/second.log")"
echo "  Version 2 is in place."
codesign --verify --deep --strict "$APP" || stop "the new version's signature is broken."
[ "$(codesign -dr- "$APP" 2>/dev/null)" = "$OLD_CERTIFICATE" ] || stop "the new version is signed by someone else."
echo "  It has the same certificate, and its signature is whole."
[ -n "$NOW" ] && [ "$NOW" != "$STARTED" ] || stop "the new version didn't start."
sleep 4
[ "$(running)" = "$NOW" ] || stop "the new version started, but didn't last."
ps -o args= -p "$NOW" | grep -q -- --demo || stop "the new version runs without --demo."
echo "  It started by itself, and is still running."
echo "Updates work."
