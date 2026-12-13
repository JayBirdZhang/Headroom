# Security

## Reporting a vulnerability

Please don't report security issues in a public GitHub issue or through the bug-report form.

Report them privately through [GitHub's private vulnerability reporting](https://github.com/JayBirdZhang/Headroom/security/advisories/new) on this repository's **Security** tab.

## What Headroom reads

Headroom has no server, no accounts, no telemetry, and no analytics. Everything stays on your Mac except the read-only limit and price requests listed below.

- **Claude:** reads Claude Code's existing OAuth token from `<config dir>/.credentials.json` or the `Claude Code-credentials` Keychain item (via `/usr/bin/security`), read-only without refreshing or writing it (`docs/adr/0001-read-only-credentials.md`). Reads local transcripts in `~/.claude/projects` (or `CLAUDE_CONFIG_DIR`) to count tokens and activity locally; prompts and replies are never stored.
- **Codex (Beta):** reads the Codex CLI's existing OAuth token from `$CODEX_HOME/auth.json` (default `~/.codex/auth.json`), read-only without refreshing or writing it (`docs/adr/0018-provider-detection-and-codex.md`). Reads local session logs in `sessions` and `archived_sessions` for token and activity counts.
- **Gemini app (off by default):** when enabled, opens Google's sign-in page in a non-persistent `WKWebView` and stores only the Google session cookies needed for limits in `~/Library/Application Support/Headroom/gemini-session.json` (mode `0600`, excluded from backups, unencrypted — see `docs/adr/0005-browser-cookie-consent.md`). If you instead choose "Use my browser's login", Headroom reads Google cookies from your browser profile (using macOS's Keychain prompt for Chromium Safe Storage) and never saves them. Turning Gemini off deletes `gemini-session.json`.
- **Antigravity:** runs the installed `agy` CLI (`agy login --status` and `agy -p /usage --output-format json`) so Headroom never reads Antigravity tokens. Reads local conversation SQLite databases (`~/.gemini/antigravity*` and `~/.t3/userdata/providers/antigravity`) for token counts only; prompts and replies are skipped (`docs/adr/0017-antigravity-token-history.md`). When you choose Sign in from Settings, Headroom runs `agy login` and holds the one-time sign-in URL in memory only.
- **Local storage:** saves aggregated daily counts, cached limits, and daily price tables in `~/Library/Application Support/Headroom/`.

## What Headroom sends, and where

All network requests use an ephemeral `URLSession` (no cookie jar, no disk cache), and authenticated requests block cross-origin redirects so credentials are never forwarded to another host.

- `https://api.anthropic.com/api/oauth/usage` — Claude Code's OAuth bearer token, to read Claude limits.
- `https://chatgpt.com/backend-api/wham/usage` — Codex CLI's OAuth bearer token (and optional `ChatGPT-Account-Id`), to read Codex limits.
- `https://gemini.google.com` and `https://accounts.google.com/RotateCookies` — Gemini session cookies only, when Gemini is enabled, to read limits and renew Headroom's own session (`https://accounts.google.com/ServiceLogin` is also loaded inside the sign-in window when signing in).
- `https://models.dev/api.json` — unauthenticated request, at most once every 24 hours, for model API prices (`docs/adr/0004-prices-from-models-dev.md`).
- **Bug reports:** Headroom sends nothing itself. Clicking GitHub or Google Form shows every pre-filled field for you to read and edit, then opens the URL in your browser so you decide whether to submit it.
