# Plan

## What it shows
**Glance (hover the notch):** one headline sentence, then each app's five-hour limit drawn as 20
blocks of 5% or a ring of 40 lines (Meters or Rings, chosen in Settings). They are coloured by
which models used the window, estimated from this Mac's history, with a small mark where steady use
would be. Pointing at one turns it into the weekly limit; Antigravity's also names how much of
Claude's separate allowance is used. Red only means a limit runs out early or is used up. Click anywhere
for the dashboard, or the gear for Settings.

**Dashboard (click the glance):** a time-range control, total cost at API prices, daily blocks
stacked by model that can show cost or tokens, a model list that filters everything, density by
weekday and hour, and agent time, tool calls and lines changed. Point at a day to see that day;
click it to see its hours.

**Settings (the gear):** look (Meters or Rings), palette, background (Solid, Dither, Glass or Glass fade; also in the notch's right-click menu), which limits to show, alerts, moving the
pointer out from behind the notch, and open at login.

## Where numbers come from
| | Limits | Tokens and cost |
|---|---|---|
| Claude | Claude Code's login, Anthropic's usage endpoint | `~/.claude/projects` |
| Gemini app | gemini.google.com's own usage request, with the browser login | not available |
| Antigravity | `agy login --status` then `agy -p /usage --output-format json` (browser blocked; `agy login` from Settings on request) | conversation databases (desktop, CLI, T3 Code) |

While alerts are on, Claude is checked about every 20 minutes in the background. Antigravity is
only checked when the glance opens, and at most every 5 minutes: asking it starts Google's `agy`
CLI, and its maintainers ask apps not to run it unattended.

## Cost rules
- Prices come from models.dev.
- Claude's one-hour cache writes cost twice the input price. Five-minute ones use `cache_write`.
- Advisor calls are in `message.usage.iterations` with `type: "advisor_message"` and their own
  `model`. They are not in the top-level counts, so they are added under that model.
- Claude models used through Antigravity are priced from Anthropic's table.
