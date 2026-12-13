# Plan

## What it shows
**Glance (hover the notch):** each app's five-hour limit drawn as 15 blocks or a ring of 40
lines (Meters or Rings, chosen in Settings), with the time left until it resets and a small mark where
steady use would be. Lit segments are white, and for the week in
the supplier's color. Pointing at one turns it into the weekly limit; Antigravity's also lights one segment at the
level of Claude's separate allowance. With only one app, its five hours and its week stand side by side (or just the
one it has), so both are in view without pointing, and the week says when it will run out under its own gauge. A
sentence appears on top only when a hidden weekly limit is used up or will run out early, and red only means that.
Click anywhere for the dashboard, the gear for Settings, or the power button to quit.

**Dashboard (click the glance):** a time-range control, total cost at API prices, daily blocks
stacked by model or smooth lines (by maker, or by model when everything in the range comes from one maker) that can
show cost or tokens, a model list that filters everything, density by weekday and hour, and agent time, tool calls and
lines changed. Point at a day to see that day; click it to see its hours.

**Settings (the gear):** look (Meters or Rings), palette, chart (Bars or Line), which limits to show and their sign-ins, alerts, moving the
pointer out from behind the notch, and open at login.

## Where numbers come from
| | Limits | Tokens and cost |
|---|---|---|
| Claude | Claude Code's login, Anthropic's usage endpoint | `~/.claude/projects` |
| Gemini app | gemini.google.com's own usage request, signed in through a Google window in the app (or with the browser's login) | not available |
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
