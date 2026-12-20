# Provider detection, failure reasons, and Codex

## Stat-only detection and the 3-gauge cap

Providers that are not installed or configured on a Mac should not occupy room in the glance or trigger background fetches. Detection (`UsageProvider.isConfigured()`) uses only `stat()` checks — no subprocesses, no Keychain prompts, and no launch-time work (detection runs on Settings open and limit refresh).

- Once a provider has been found (or has produced a reading), its id is recorded in `limits.json` (`everFound`) so getting signed out later keeps the gauge visible with `"Sign in"` rather than silently vanishing.
- Explicit Settings toggles (`shownGauges` / `hiddenGauges`, plus legacy `usesGemini`) always override detection.
- The glance is 400 points wide (372 points inside padding), and each gauge column is 110 points wide. Four gauges would overflow or compress the rings and reset labels below legibility, so the glance caps visible gauges at 3 in the user's chosen order (`gaugeOrder`). Settings notes `"First 3 show in the notch"` when more than three are enabled. Since ADR 0020 there's no cap of 3: from the fourth dial they get smaller, up to 8.

## Typed failure reasons and safe diagnostics

`LimitCache.problems` replaces free-form strings with a typed, `Codable` `ReadingProblem` (signed out, not installed, offline, rate limited until a date, unexpected format, or failed), decoding legacy string values from older `limits.json` files without loss. Each problem carries a short, safe-to-publish diagnostic tag (`http 429`, `no primary window`, `network offline`, etc.) — never tokens, emails, paths, account IDs, or response bodies — ready for bug reports. Stale readings keep the 30-minute silent grace window on transient failures, then show the failure and age (e.g. `"Offline · 2h ago"`).

## Codex limits (Beta) and flexible windows

Codex limits are read from `$CODEX_HOME/auth.json` (default `~/.codex/auth.json`) and sent read-only to `https://chatgpt.com/backend-api/wham/usage` with an honest `Headroom` User-Agent. We omit browser cookies, multi-account switching, reset credits, and the `codex app-server` fallback: `app-server` exists mainly to refresh expired logins (violating ADR 0001), spawns a CLI process, and adds code that cannot be exercised without a local Codex install. Headroom only reads file-stored OAuth logins in `auth.json` — it does not read Codex's Keychain credential store (`cli_auth_credentials_store`), and treats API-key-only `auth.json` files as not configured unless explicitly turned on in Settings.

Because some Codex plans expose only one window (weekly-only, 30-day-only, or five-hour-only), gauges no longer assume both a 5-hour and a 7-day window exist. `LimitCache` maps whatever non-model-specific windows a provider returns in order of duration, labels them truthfully from their duration (`"5 hours"`, `"Week"`, `"30 days"`), and omits hover-to-secondary switching when only one window is present.

## Codex history and palettes

Codex rollout JSONL logs in `~/.codex/sessions` and `archived_sessions` are ingested through a streaming `JSONScanner` parser (`CodexLogParser`) into the existing v2 SQLite schema (`ProviderID.codex`, code `3`) with no schema migration:

- Cumulative `total_token_usage` snapshots are deduplicated against `lastTotal`; forked sessions suppress replayed lines at or before the outer `session_meta` timestamp while still advancing `lastTotal` so post-fork repeats are skipped; rewritten files replay from byte 0 while suppressing any total up to the previously seen maximum.
- When neither Codex session folder exists, `ingestAll` skips Codex entirely with zero SQLite queries or allocations.
- OpenAI models map to `ModelFamily.gpt` (`Maker.openai`) with a sixth color in every palette; Lagoon (`#558F61` since 1.2.0) and Orchid (`#E6C255`) were chosen by CIE ΔE2000 calculation across normal, protanopia, deuteranopia, and tritanopia so every pair stays above the existing color-blind separation floors.
