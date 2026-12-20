# Cursor, GitHub Copilot and Grok

## Scope and Beta status

Headroom 1.1 adds **Cursor**, **GitHub Copilot** and **Grok** (Roadmap #12). Copilot (`COPILOT_HOME`) and Grok (`GROK_HOME`) also plug into multi-account support (ADR 0020), while Cursor keeps one login. None of the three have been tested against live accounts yet, so all three carry the **Beta** badge in Settings (Codex's Beta badge was dropped in 1.1 after live verification), and every provider stays hidden until a login is found or turned on in Settings.

## Cursor

Cursor became the **Grok Build** desktop app on 30 November 2026 ([announcement](https://grok.com/news/cursor-is-now-grok-build)), and the Grok CLI and Cursor's CLI became [one Grok Build CLI](https://docs.grok.com/build/whats-new). New customers have one weekly limit, shared with Grok. [Older Cursor plans](https://docs.grok.com/build/agents-window/account/pricing/legacy-cursor-plans) keep monthly limits of their own.

So Headroom has one name, **Grok Build**, with the cube logo both products now use. Settings offers it once, and it reads the CLI's login (`grok`). An older plan's login in Cursor's app (`cursor`) is still found by itself. It's called Grok Build too when it's the only one, and "Cursor plan" when both are here, as they are two separate limits. The ids stay, so saved order and settings carry on. Someone whose older plan is only signed in in a browser can't turn it on from Settings any more, unless they had already. Whether `cursor.com` still answers after moving to the new subscription, and whether the app's data folder moves, isn't documented and is untested.

- **Local login first:** Cursor (an Electron/VS Code fork) writes `cursorAuth/accessToken` in `~/Library/Application Support/Cursor/User/globalStorage/state.vscdb` (`ItemTable`). Headroom copies the database and any `-wal` sidecar to a temporary directory before opening SQLite read-only (`CredentialDatabase.read(..., cloneFirst: true)`).
- **Stat-cached detection:** `isConfigured()` caches `stat()` signatures of both `state.vscdb` and `state.vscdb-wal` per path so repeated scans don't re-clone SQLite unless a file changed, and `refreshLimits` skips re-probing already-detected Cursor on glance opens and unrelated targeted polls.
- **Explicit Keychain consent:** encrypted values (`cursor-safe-storage:v1:`) are left untouched by automatic detection and background refreshes (`needsConsent` -> **Allow** in Settings). Decryption via `Cursor Safe Storage` and browser cookie fallback (`WorkosCursorSessionToken` on `cursor.com`) run only after the user enables Cursor or clicks **Allow** (ADR 0005).
- **API:** sends the session cookie read-only to `https://cursor.com/api/usage-summary`. Only the plan's billing-cycle limit appears as the main monthly gauge; `Auto` and `API models` stay model-specific (`isModelSpecific: true`). On-demand spend beyond the plan is read into `extraUsage`, while accounts with no bounded quota report typed `noPlan` errors (`"unlimited"` / `"no usage limit"`).

## GitHub Copilot

- **Login discovery without prompts:** `CopilotLogins` checks in order:
  1. Copilot CLI's `config.json` (`$COPILOT_HOME` or `~/.copilot`), using an inline token first, else `gh` by case-matched username, else macOS Keychain (`copilot-cli`) only when opted in (`shownGauges.contains("copilot")`).
  2. Editor plugins (`~/.config/github-copilot/apps.json` and `hosts.json`, JSON5 comments allowed).
  3. GitHub CLI's active user (`$GH_CONFIG_DIR` or `~/.config/gh/hosts.yml`) only when opted in, so non-Copilot GitHub users do not get an unwanted `"No plan"` gauge.
- **Never refresh `gh` tokens:** `CopilotLogins.ghToken` runs `gh auth token --help` first, passes `--no-refresh` when supported, and returns `nil` if `--help` fails. Keychain refusals are cached per account for the process lifetime.
- **Pinned API hosts & no redirects:** `CopilotUsageAPI` sends Bearer tokens only to `https://api.github.com` or `https://api.<host>` for `*.ghe.com` (plus loopback in tests), refusing HTTP redirects. A 403 body containing `"rate limit"` maps to `.rateLimited(retryAfter:)`; other 403s map to `.unauthorized`; 404 and unmetered seats map to `.noPlan`.

## Grok

- **Never refresh tokens (ADR 0001):** Grok CLI's refresh tokens are single-use, so renewing one in Headroom would sign the CLI out. Headroom only reads `$GROK_HOME/auth.json` (`~/.grok/auth.json`) and ignores older `web_login` / `grok` entries and custom deployments (via env vars or `[auth]`/`[grok_com_config]`/`[endpoints]` in Grok TOML configs across `$GROK_HOME` and `/etc/grok`). An `api_key` entry returns `isConfigured() == false` and throws `.apiKeyOnly` on fetch.
- **Endpoints:** sends the token to `https://cli-chat-proxy.grok.com/v1/billing?format=credits` and `settings`. Proto3 omitted zero usage is treated as `0` only on explicit weekly or monthly full periods; ended periods throw `noPlan("period ended")`. Team accounts returning 400/403/404 throw `noPlan("team account")`.
- **History and reported cost (Schema v3):** History schema bumps from v2 to v3, adding `grok_cursor`, `grok_record`, `grok_key`, and `grok_child` while preserving existing v2 tables. `ingestGrok` parses `~/.grok/sessions` logs, folds foreground and background child turns without double-counting (reconciling children that arrive before or after their parent), records hourly totals in `daily_stat`, normalizes model names, and stores Grok's reported `costUsdTicks` directly. `UsageStore.daily` and `DashboardLoader` show `reportedCost` instead of guessing from API tables, flagging `hasUnpricedTokens` when any turn with tokens lacks a cost.
- **Alerts:** Grok's token file requires no subprocesses or Keychain prompts, so background 20-minute alert polling checks `.claude`, `.codex`, and `.grok` when enabled.

## Monthly windows and palettes

- **Flexible monthly windows:** `LimitWindow.monthSeconds(endingAt:)` measures the exact calendar month ending at reset. Single monthly windows (Cursor, Copilot Paid, Grok Monthly) label `"Month"`; multi-window plans such as Copilot Free keep `"Chat"` and `"Completions"`. Monthly and multi-day windows share `.week` pace, alert, and expiry semantics, switching reset dates from weekdays to `"on <Month Day>"` once 7 or more days away so weekday names never repeat ambiguously.
- **Seventh color (`ModelFamily.grok` / `Maker.xai`):** every palette gains a seventh color (`0xD38A94` in Lagoon since it was softened in 1.2.0, `0x6C8448` in Orchid), verified with the existing CIE ΔE2000 color-blind separation tests.
