# Releasing

## Once
Run `./Scripts/setup-signing.sh`. It says what it makes and asks first. Then commit `Resources/Info.plist` and copy
`~/Signing keys` somewhere that isn't this Mac.

## Every time
1. In `Resources/Info.plist`, raise `CFBundleShortVersionString` (1.0.2) and `CFBundleVersion` (always one more).
   Updates go by the second. Commit.
2. Write what's new in a file, such as `build/notes.md`.
3. `./Scripts/make-release.sh build/notes.md`. It tests, builds for both kinds of Mac, makes the disk image, the
   update and its feed, and measures them against the last release. If something got worse it stops. When that's worth
   it, run it again with `--reason "why"`, which is kept below. For a small release, `--no-bench` compares only sizes.
4. Open the disk image from `build/releases/<version>` and try the app.
5. Run the commands it printed. Nothing is public before that.

Keep `build/releases`: the next release is measured against it.

Installed copies read `appcast.xml` from the latest release on GitHub. The repository has to be public for that. Until
then they find nothing and stay quiet.

## Testing updates
`./Scripts/test-update.sh` has an old version update itself to a new one, after refusing one with the wrong signature.
Sparkle's installer can't run in a sandbox, so a stand-in with the app's update code takes Headroom's place, and can't
read a login. Nothing shows on screen. Your own Headroom isn't touched.

## With an Apple Developer ID
`xcrun notarytool store-credentials headroom` once, then:

```bash
SIGN_IDENTITY="Developer ID Application: …" NOTARY_PROFILE=headroom ./Scripts/make-release.sh build/notes.md
```

That turns on the hardened runtime, notarizes and staples the app and the disk image, and drops the note about Open
Anyway. Two things go with it: take the Open Anyway steps out of the README, and expect macOS to ask for its
permissions once more, because the certificate changed. Sparkle allows the change as long as its own key stays the same.

## Heavier on purpose
- **1.0.0.** Sparkle adds 0.9 MB to the app on one kind of Mac, and 1.9 MB when it's built for both. It's what keeps old
  copies working when a provider changes its limits. It isn't loaded until there's an update, so launch and idle
  memory stay the same.
- **1.0.2.** The disk image grows by 0.04 MB for signing in from Settings, service status and the notification when a limit is back. Not timed, as it's a small release.
- **1.1.0.** Adds Cursor, Copilot and Grok (with Grok session history in schema v3), multi-account support and per-login databases, multi-display watching, ranked dashboard models, and hours-grid details (+0.25 MB DMG, +3 MB idle footprint).
- **1.2.0.** The disk image grows by 0.04 MB, and the app by 0.02 MB, all of it in the Intel half: drawing with shapes takes more code there, and the provider logos and undo in Settings add some. The Apple Silicon half is smaller. Both windows use far less memory for it.
