# Headroom: rules for anyone working in this repo

A tiny macOS app. Hover the notch to see how much of your Claude, Gemini and Antigravity
limits you've used, and whether you're on pace. Click for a small dashboard.
Read `docs/PLAN.md` before you start.

## Boundaries
- Work only inside this checkout. Don't create, edit or delete anything outside it.
- Don't read personal data: no `~/.claude`, `~/.gemini`, `~/.t3`, `~/Library`, browser profiles or
  Keychain, and don't run `agy`, `claude` or `ardia`. Tests use fixtures you write.
- Don't launch the app or `usage-cli`. Both read real logins. `swift build` and `swift test` are fine.
- Don't install anything, add a package dependency, push, or open a pull request.
- `.local/` holds personal drafts. Don't read it or commit it.

## Engineering
- Swift 6, macOS 14+, SwiftPM, no dependencies.
- `Sources/UsageCore` has no UI. `Sources/Headroom` is the app.
- Read-only logins: never refresh, write or print a token or cookie. The one exception is the app's own
  Google session for Gemini (`docs/adr/0005`), which it saves and renews itself. Never print that either.
- 0% CPU when idle: no repeating timer under 5 minutes, no polling, no global mouse monitor.
- Keep Settings small: an option must change something you can see and be worth a row.
- Every parsing or pricing change comes with a test. `swift test` must pass.

Headroom is GPL-3.0-or-later (`LICENSE`). The data code started as a copy of Tinybar (MIT): keep its notice, and
the others', in `THIRD_PARTY_NOTICES.md`, and add one for anything else you borrow.

`Scripts/readme-images.sh` redraws the README's pictures with made-up data. It's the one way to run the app's
binary here, because it reads no logins. Run it when a change shows in them.
