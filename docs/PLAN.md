# Plan

## What it shows
**Glance (hover the notch):** four weekly limits with a number and a visual: Claude, Gemini app,
Antigravity's Gemini models, Antigravity's Claude models. Each marks where an even pace would be.
Over pace is the only thing that changes colour.

**Dashboard (click the glance):** one time-range control, then total cost at API prices, daily use
stacked by model, each model's share, usage density by weekday and hour, and agent time, tool
calls and lines added. Nothing else.

## Where numbers come from
| | Limits | Tokens and cost |
|---|---|---|
| Claude | Claude Code's login, Anthropic's usage endpoint | `~/.claude/projects` |
| Gemini app | gemini.google.com's own usage request, with the browser login | not available |
| Antigravity | `agy -p /usage --output-format json` | conversation databases (desktop, CLI, T3 Code) |

`agy` is asked only when someone opens the glance, and at most every 5 minutes. A collaborator on
Google's CLI asks apps not to poll it in the background.

## Cost rules
- Prices come from models.dev.
- Claude's one-hour cache writes cost twice the input price. Five-minute ones use `cache_write`.
- Advisor calls are in `message.usage.iterations` with `type: "advisor_message"` and their own
  `model`. They are not in the top-level counts, so they are added under that model.
- Claude models used through Antigravity are priced from Anthropic's table.

## Steps
1. Core: cut unused providers, fix cost, add Antigravity's folders.
2. Gemini app limits.
3. Notch and glance.
4. Dashboard.
5. Measure, then trim.
