# Plan

## What it shows
**Glance (hover the notch):** each app's primary limit drawn as a ring of 40 lines or 15 blocks
(Rings by default, or Meters in Settings), with the time left until it resets (or how old a stale
reading is after 30 minutes) and a small mark where steady use would be. Lit segments are white, and
for the secondary window in the supplier's color. Pointing at one turns it into its secondary limit
when it has one (weekly, 30-day, monthly, etc.); Antigravity's also lights one segment at the level of Claude's
separate allowance. With only one app, its two limits stand side by side (or just the one its plan has),
and pointing at either colors its lit segments by model with an estimate from this Mac's history. When
two dials or fewer are shown, the panel narrows around the notch and the Dashboard button becomes an icon.
By default, Headroom watches every connected display and opens where your pointer is (or you can pin one display in Settings, falling back in clamshell mode).
Another Claude, Codex, Gemini, Copilot or Grok Build login (**Add an account** in Settings, then its config folder, or Google's sign-in for Gemini) gets a dial of its own,
or with Group accounts on, one dial per app showing all its logins' total, with "×2".
The glance holds up to 8 dials: all the same size, four to a row. A fourth in a row makes it wider, and a fifth dial starts a second row.
Only providers found on this Mac show by default. A sentence appears on top only when a hidden weekly or monthly limit
is used up or will run out early, and red only means that. Click anywhere for the dashboard, the gear
for Settings, or the power button to quit.

**Dashboard (click the glance):** a time-range control, total cost at API prices, smooth lines (by maker,
or by model when everything in the range comes from one maker; Line by default, or stacked Bars in Settings)
that can show cost or tokens, a model list, most used first, that filters everything, density by weekday and hour,
and agent time, tool calls and lines changed. Point at a day to see that day; click it to see its hours. Click a
square of the density grid for its tokens, cost, how often and by which models.

**Settings (the gear, a short window that scrolls):** look (Rings or Meters) and chart (Line or Bars), each drawn in a card, palette, which limits to
show, their order (drag a row, or hold ⌘ and drag a gauge in the glance), their names (double-click, or right-click), more logins (once there's a second: Group accounts), sign-ins and Keychain consent (with **Allow** or clear next steps when a reading fails), alerts, display choice (when multiple displays exist or one is pinned), moving the pointer out
from behind the notch, open at login, updates, and reporting a bug (pre-filled GitHub issue or Google Form, shown
and editable before opening the browser).

**First run (once, before the hello, which comes out of the notch once the window has shrunk into it):** where the app lives (the notch, or the top edge without one), Rings or Meters and
Line or Bars drawn side by side with made-up numbers, what was found on this Mac, a button to sign in to Gemini, and open
at login. Looking for providers only checks for files. Nothing reads a login until the glance opens, and Claude's is read
through `security`, which Claude Code already allows, so macOS normally asks nothing; the window says it may. It shows
when there's no saved choice and no `limits.json`, and never with `--demo` alone. `--first-run` shows it again, and with
`--demo` it saves nothing.

## Where numbers come from
| | Limits | Tokens and cost |
|---|---|---|
| Claude | Claude Code's login, Anthropic's usage endpoint | `~/.claude/projects` |
| Codex | Codex CLI's `~/.codex/auth.json`, ChatGPT's usage endpoint | `~/.codex/sessions` and `archived_sessions` |
| Gemini app | gemini.google.com's own usage request, signed in through a Google window in the app (or with the browser's login) | not available |
| Added logins | Claude (`CLAUDE_CONFIG_DIR`), Codex (`CODEX_HOME`), Copilot (`COPILOT_HOME`), Grok Build (`GROK_HOME`) from the folder you chose; Gemini from another Google sign-in of Headroom's own | The same, from that folder (Claude, Codex, Grok), in its own database |
| Antigravity | `agy login --status` then `agy -p /usage --output-format json` (browser blocked; `agy login` from Settings on request) | conversation databases (desktop, CLI, T3 Code) |
| Older Cursor plans (Beta) | Cursor's `state.vscdb` (`Cursor Safe Storage` Keychain or browser cookie when opted in), `cursor.com/api/usage-summary` | not available |
| Copilot (Beta) | Copilot CLI `config.json`, editor plugins, or `gh` (when opted in), `copilot_internal/user` | not available |
| Grok Build (Beta) | Grok CLI's `~/.grok/auth.json` (read-only, never refreshed), `cli-chat-proxy.grok.com/v1/billing` & `settings` | `~/.grok/sessions` (uses reported costs) |

When Claude's, Codex's, Copilot's or Grok's login is missing, expired or rejected, Settings offers **Sign in**. It opens Terminal with that
app's own command (`claude auth login`, `codex login`, `copilot login`, `grok login`) and reads the limits again once it ends.

When Claude's, Codex's, Cursor's, Copilot's or Grok's service returns an error, their public status page is asked once, so the glance can say
"Service issue". A used-up limit's "is back" notification is handed to macOS, which holds it until the reset.

While alerts are on, Claude, Codex and Grok (when enabled) are checked about every 20 minutes in the
background (pure file tokens, no subprocesses or Keychain prompts). Antigravity is only checked when the glance opens, and at most every 5 minutes: asking it
starts Google's `agy` CLI, and its maintainers ask apps not to run it unattended.

## Cost rules
- Prices come from models.dev.
- Claude's one-hour cache writes cost twice the input price. Five-minute ones use `cache_write`.
- Advisor calls are in `message.usage.iterations` with `type: "advisor_message"` and their own
  `model`. They are not in the top-level counts, so they are added under that model.
- Claude models used through Antigravity are priced from Anthropic's table.
- Codex models are priced from OpenAI's table.
- Grok turns use Grok's own reported `costUsdTicks` from session logs rather than estimating from price tables.
