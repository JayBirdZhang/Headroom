# Updates with Sparkle, loaded only when there's one

Headroom uses undocumented answers from Anthropic and Google, so an old copy breaks when they change. It has to update itself. Writing an updater means verifying signatures and replacing a running app, and a mistake there lets someone else's code in. Sparkle has done that for most Mac apps for years, so it's the one dependency.

**It isn't linked.** The app reads the feed itself once a day, one small file, and loads the framework only when there's a newer version in it. Linked at launch, the app idled at 13.48 MB instead of 13.35 MB and launched with 14.73 MB at its peak instead of 14.66 MB (median of 5 to 7 runs, M4). That's within the spread, so loading it late isn't a big saving. It's kept because it's never worse, and Sparkle's updater and its connections to the installer aren't there either until they're needed. `build-app.sh` stops if Sparkle gets linked by accident.

**Nothing is trusted before Sparkle has checked it.** What the app reads from the feed only decides whether to load Sparkle. Sparkle reads the feed again, and checks the update's EdDSA signature before it opens the archive.

**No windows of its own.** Settings says what's going on in one row, so Sparkle's windows, their translations and the XPC services for sandboxed apps are left out of the bundle.

**It waits until nothing is open.** The update is downloaded, then installed when the glance or the last window closes, or when the app quits. There's no timer for it. Sparkle's own daily timer is off, because the app would have to keep Sparkle loaded for it.

**A self-signed certificate.** It doesn't get past Gatekeeper, so people click Open Anyway once. It does give every version the same identity, so macOS keeps the permissions people gave. An Apple Developer ID can replace it later (`docs/RELEASING.md`): Sparkle accepts a new certificate as long as its own key is the same.
