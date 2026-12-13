#!/bin/bash
# Run once, by hand, before the first release. It explains itself and asks before it does anything.
# Running it again changes nothing that's already there.
set -euo pipefail
cd "$(dirname "$0")/.."
IDENTITY="Headroom Signing"
ACCOUNT=headroom
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
BACKUP="$HOME/Signing keys/Headroom"
KEYS=.build/artifacts/sparkle/Sparkle/bin/generate_keys

bold() { printf '\n\033[1m%s\033[0m\n' "$1"; }
bold "Setting up Headroom's signing"
cat <<TEXT

Releases are signed with two keys, and only you have them. This makes both, once:

  1. A certificate called "$IDENTITY", in your login keychain.
     Every release is signed with it, so macOS can tell that an update comes from the same place as the app it
     replaces, and keeps the permissions people gave it. It's free and self-signed, so it doesn't make macOS trust
     the app: people still click Open Anyway the first time.

  2. Sparkle's update key, also in your login keychain (as "Private key for signing Sparkle updates", account
     "$ACCOUNT"). Headroom only installs updates signed with it. Its public half goes into Resources/Info.plist,
     where everyone can see it. That's how it's meant to work.

It also writes a backup of both, locked with a password you choose:

     $BACKUP

  If you lose the keys and the backup, the copies people already have can never update again. If someone else gets
  them, they can send those people an update. So:
     - save the password in your password manager,
     - copy the folder to a USB stick or another place that isn't this Mac,
     - never put it in the repository, a chat or an email.

Nothing is sent anywhere. Nothing else in your keychain is read or changed.
macOS may ask for your Mac's password, so that signing works later without asking each time.

TEXT
read -r -p "Go ahead? [y/N] " answer
case "$answer" in [yY]*) ;; *) echo "Nothing was changed."; exit 0 ;; esac

if [ ! -x "$KEYS" ]; then
  echo "Getting Sparkle's tools…"
  swift package resolve >/dev/null
fi
has_certificate() { security find-identity -p codesigning "$KEYCHAIN" | grep -q "\"$IDENTITY\""; }
public_key() { "$KEYS" --account "$ACCOUNT" -p 2>/dev/null; }
has_key() { public_key | grep -Eq '^[A-Za-z0-9+/]{43}=$'; }

if has_certificate && [ ! -f "$BACKUP/Headroom Signing.p12" ]; then
  echo "\"$IDENTITY\" is in your keychain, but its backup isn't in $BACKUP. Put the backup there if you have it." >&2
  echo "Otherwise make one in Keychain Access: My Certificates, \"$IDENTITY\", File, Export Items." >&2
fi
CERTIFICATE="$BACKUP/Headroom Signing.p12"
KEY="$BACKUP/Sparkle key.encrypted"
# Never a new key over the only copy of the old one: nobody's Headroom would accept it.
if { [ -f "$CERTIFICATE" ] && ! has_certificate; } || { [ -f "$KEY" ] && ! has_key; }; then
  echo "There's a backup in $BACKUP already. Restore it instead of making new keys: see READ ME.txt in there." >&2
  exit 1
fi
cipher() { /usr/bin/openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -pass env:BACKUP_PASSWORD "$@"; }
# Whether the password opens what an earlier try left behind, so the two never end up with different ones.
opens_backup() {
  [ ! -f "$CERTIFICATE" ] || /usr/bin/openssl pkcs12 -noout -in "$CERTIFICATE" -passin env:BACKUP_PASSWORD 2>/dev/null || return 1
  [ ! -f "$KEY" ] || cipher -d -in "$KEY" >/dev/null 2>&1
}

if ! has_certificate || [ ! -f "$KEY" ]; then
  umask 077
  mkdir -p "$BACKUP"
  bold "A password for the backup"
  if [ -f "$CERTIFICATE" ] || [ -f "$KEY" ]; then echo "The one you chose last time. Nothing shows while you type."
  else echo "At least 12 characters. Nothing shows while you type. Save it in your password manager now."; fi
  while :; do
    read -r -s -p "Password: " password; echo
    read -r -s -p "Again: " again; echo
    export BACKUP_PASSWORD=$password
    if [ "$password" != "$again" ]; then echo "Those two aren't the same."
    elif [ ${#password} -lt 12 ]; then echo "That's shorter than 12 characters."
    elif ! opens_backup; then echo "That isn't the password of the backup in $BACKUP."
    else break; fi
  done
  cat > "$BACKUP/READ ME.txt" <<TEXT
Headroom's signing keys, made $(date +%Y-%m-%d). Both are locked with the password in your password manager.
Whoever has these and the password can send updates to everyone who has Headroom.

To put them back on a new Mac, copy this folder to "Signing keys" in your home folder, open Terminal in Headroom's folder and run:

1. The certificate. It asks for the backup's password, then for the Mac's.
   security import ~/"Signing keys/Headroom/Headroom Signing.p12" -k ~/Library/Keychains/login.keychain-db -T /usr/bin/codesign
   security set-key-partition-list -S apple-tool:,apple:,codesign: -s -l "$IDENTITY" ~/Library/Keychains/login.keychain-db

2. Sparkle's key. It asks for the backup's password.
   swift package resolve
   (umask 077; key=\$(mktemp -d); trap 'rm -rf "\$key"' EXIT
   /usr/bin/openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -in ~/"Signing keys/Headroom/Sparkle key.encrypted" -out "\$key/key" &&
   $KEYS --account $ACCOUNT -f "\$key/key")
TEXT

  if ! has_certificate; then
    bold "The certificate"
    echo "If it asks for a password, it means the one you log in to this Mac with."
    ./Scripts/make-certificate.sh "$IDENTITY" "$KEYCHAIN" "$CERTIFICATE"
    echo "Made \"$IDENTITY\"."
  fi

  if [ ! -f "$KEY" ]; then
    bold "Sparkle's key"
    if ! has_key; then "$KEYS" --account "$ACCOUNT" >/dev/null; fi
    WORK=$(mktemp -d)
    trap 'rm -rf "$WORK"' EXIT
    "$KEYS" --account "$ACCOUNT" -x "$WORK/key" >/dev/null
    cipher -salt -in "$WORK/key" -out "$WORK/locked"
    mv "$WORK/locked" "$KEY"
    rm -rf "$WORK"
  fi
  echo "Made, and backed up."
fi

has_certificate || { echo "error: the certificate isn't in the keychain. Nothing can be released yet." >&2; exit 1; }
has_key || { echo "error: Sparkle's key isn't in the keychain. Nothing can be released yet." >&2; exit 1; }
umask 022
PLIST=Resources/Info.plist
/usr/libexec/PlistBuddy -c "Delete :SUPublicEDKey" "$PLIST" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $(public_key)" "$PLIST"

bold "Done"
cat <<TEXT
The public key is in $PLIST. Commit it:

  git add $PLIST && git commit -m "The key that updates are signed with"

Then copy "$BACKUP" somewhere that isn't this Mac.
TEXT
