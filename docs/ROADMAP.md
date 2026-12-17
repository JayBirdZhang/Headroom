# Roadmap

What would make Headroom better.

Size is a guess at the work: S is an hour or two, M a day, L several days.

## 1.1

| # | Feature | Why | Size |
|---|---|---|---|
| 12 | **Cursor, GitHub Copilot and Grok** (Done — Beta) | Ported from Tinybar (`6cc9029`) with monthly window labels/alerts, Grok session history in schema v3, and a seventh palette color (ADR 0021). Still Beta until tested with real accounts. | M each |
| 13 | **More than one account** (Done) | Claude, Codex, Copilot and Grok via config folders; separate or grouped dials, rename, 8-dial compact layout, and per-login history databases (ADR 0020). | L |
| 17 | **Which screen** (Done) | Follow the pointer across displays by default, or pin one display in Settings with automatic clamshell fallback and full-screen Space handling (ADR 0022). | M |

## After that

| # | Feature | Why | Size |
|---|---|---|---|
| 14 | **Better alerts** | Choose when to be told: at 80% and at 95%, for five-hour limits too. | M |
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
3. **Who it's for.** Added Codex in 1.0 marked Beta until verified with real use, and dropped its Beta tag in 1.1. Cursor, Copilot, and Grok start as Beta until verified live. Then see who uses the app.
4. **Claude's limits.** Headroom reads them with Claude Code's login, which Anthropic's terms don't clearly allow.
   The README says so.
5. **The first public version is 1.0.**

## Not planned

- Anything that renews another app's login (ADR 0001).
- A server, accounts or analytics.
- A keyboard shortcut.
- Windows or Linux. The notch is the point.
