# Roadmap

What Headroom needs before strangers can use it, and what would make it better after that. The repository stays
private until **Before going public** is done.

Size is a guess at the work: S is an hour or two, M a day, L several days.

## Before going public

| # | Feature | Why | Size |
|---|---|---|---|
| 1 | **A stable signature and app ID** | Everything else leans on it. Builds are ad-hoc signed today, so macOS treats each one as a new app: permissions are asked for again, and the Gemini session can't move to the Keychain (ADR 0005). The app ID is still `local.headroom`, and changing it later loses people's settings. | Done |
| 2 | **A release build** | One script that makes a disk image for Apple Silicon and Intel, with version, checksum and release notes. Today's build is for the Mac it runs on. Convert Anything's `make-release.sh` and `make-dmg.sh` can be adapted. | Done |
| 3 | **Automatic updates** | Anthropic and Google change their limits without notice, so an old copy breaks. Check daily, install when the glance is closed, and have a "Check now" and an off switch in Settings. | Done |
| 4 | **Report a bug** | Two buttons in Settings: a GitHub issue, or a Google Form for people without an account. Either opens with the version, Mac model, macOS version and which providers are failing filled in. It shows everything before sending, and never includes tokens, emails, paths or project names. | S |
| 5 | **First run** | Say where the app lives, show which providers were found, offer Gemini, and offer open at login. Today there's a two-second hello and then nothing on screen. | M |
| 6 | **Say why a reading failed** | Signed out, offline, rate limited, CLI not installed and "they changed their format" each need their own words and one clear next step, and the glance should say how old a stale number is. | M |
| 7 | **Codex** | The most used assistant that's missing. Tinybar's code for its limits and history is in this repository's history. | M |
| 8 | **Choose which limits to show** | More than three or four gauges won't fit under the notch. Turning providers on, off and into order has to come with the fifth one, and a provider that isn't installed shouldn't take up room. | M |
| 9 | **Checks on every push** | Build and run the tests on GitHub, so a broken change can't be released. | Done |
| 10 | **Room for one provider** | With one provider, show its five hours and its week side by side, and draw the dashboard's lines by model. Leave out providers that aren't on this Mac. | M |
| 11 | **Clean up what becomes public** | The author's email is in 92 commits and a home folder path is in `docs/efficiency/*.json`. Rewrite Headroom's own commits without them. Add issue templates and `SECURITY.md`. | S |

## Soon after

| # | Feature | Why | Size |
|---|---|---|---|
| 12 | **Cursor, GitHub Copilot and Grok** | Tinybar has working code and decision notes for all three. Copilot counts by month, so gauges need to handle windows other than five hours and a week. | M each |
| 13 | **More than one account** | Work and personal Claude logins are common. One gauge for each, with a name you choose. | L |
| 14 | **Better alerts** | Choose when to be told: at 80%, at 95%, when it will run out early, and when a limit is back. Five-hour limits too. | M |
| 15 | **Service status** | When Claude or Gemini is down, say so in the glance. It saves wondering whether the limit or the service is at fault. | S |
| 16 | **A keyboard shortcut** | Open the glance or dashboard without the pointer. Also the way in for people who can't hover. | S |
| 17 | **Which screen** | Follow the pointer, or stay on one display. It picks the built-in screen today, which is no use with the lid closed. Full-screen apps need checking too. | M |
| 18 | **Accessibility** | VoiceOver through the dashboard's charts, larger text, and Increase Contrast. | M |
| 19 | **Homebrew** | `brew install --cask headroom`, once releases are notarized. | S |

## Later, if people ask

| # | Feature | Why | Size |
|---|---|---|---|
| 20 | **By project** | Which project used the tokens. The history doesn't keep this today, so it only works from the day it's added. | L |
| 21 | **Is the plan worth it?** | Compare the API price with what the plan costs. | S |
| 22 | **A monthly budget** | For people who pay by the token: a limit of your own, with the same pace mark. | M |
| 23 | **Export** | Save the history as CSV, and the dashboard as a picture. | S |
| 24 | **A menu bar item** | An optional number in the menu bar, for Macs without a notch. | M |
| 25 | **Shortcuts and a command** | "How much Claude is left?" for scripts and automations. | M |
| 26 | **Widgets** | The gauges on the desktop and in Notification Center. Needs a signed app group. | L |
| 27 | **Other languages** | Text is written into the views today, so it has to be pulled out first. | L |

## Decided

1. **Signing.** A self-signed certificate for now: no Developer ID, though that may change. So people click Open
   Anyway once, the Gemini session stays in its file (macOS would ask about the Keychain after every update), and
   Homebrew and widgets wait.
2. **Updates.** Sparkle, the one dependency.
3. **Who it's for.** Add Codex, marked Beta until someone who has it confirms it. Then see who uses the app.
4. **Claude's limits.** Headroom reads them with Claude Code's login, which Anthropic's terms don't clearly allow.
   The README says so.

5. **The first public version is 1.0.**

## Not planned

- Anything that renews another app's login (ADR 0001).
- A server, accounts or analytics.
- Windows or Linux. The notch is the point.
