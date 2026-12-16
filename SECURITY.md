# Security

## Reporting a vulnerability

Report security issues privately through [GitHub's private vulnerability reporting](https://github.com/JayBirdZhang/Headroom/security/advisories/new) on the **Security** tab — never in a public issue or the bug-report form.

## What Headroom reads and sends

Headroom has no server, no accounts, and no tracking. Everything stays on your Mac except these read-only requests (all over an ephemeral `URLSession` that blocks cross-origin redirects on authenticated calls):

- **Claude:** reads Claude Code's OAuth token from `.credentials.json` or the `Claude Code-credentials` Keychain item via `/usr/bin/security`, read-only without renewing it, and sends it to `https://api.anthropic.com/api/oauth/usage` with a `User-Agent` identifying itself as Claude Code (`claude-cli/<version> (external, cli)`). Reads `~/.claude/projects` locally for token and activity counts only; prompts and replies aren't stored.
- **Another Claude or Codex login (only if you add one):** the same reads for the folder you choose: its `.credentials.json` and its own `Claude Code-credentials-<hash>` Keychain items, or its `auth.json`, and its history. Never the default login in its place. A Codex login's email, already in its `id_token`, is kept in `limits.json` as the gauge's name. **Sign in** opens Terminal with `CLAUDE_CONFIG_DIR=<folder> claude auth login` or `CODEX_HOME=<folder> codex login`.
- **Codex (Beta):** reads the Codex CLI's OAuth token from `~/.codex/auth.json` (read-only) and sends it to `https://chatgpt.com/backend-api/wham/usage`. Reads `~/.codex/sessions` and `archived_sessions` locally for counts only.
- **Gemini (off by default):** signs in through Google in a non-persistent `WKWebView` and stores only the required Google session cookies in `~/Library/Application Support/Headroom/gemini-session.json` (mode `0600`, excluded from backups, unencrypted — see `docs/adr/0005-browser-cookie-consent.md`), sending them only to `https://gemini.google.com` and `https://accounts.google.com/RotateCookies`. Turning Gemini off deletes the file. If you instead opt in to your browser's login, cookies are read without saving them.
- **Service status:** only after Claude's or Codex's own service has returned an error, asks `https://status.claude.com/api/v2/status.json` or `https://status.openai.com/api/v2/status.json`, without a login.
- **Signing in to Claude or Codex:** only when you press **Sign in**, opens Terminal with `claude auth login` or `codex login`. Headroom doesn't see what you enter or change the login itself.
- **Antigravity:** runs `agy` (`agy login --status`, `agy -p /usage --output-format json`) so Headroom never reads Antigravity tokens, and reads local conversation databases for token counts only.
- **Prices:** fetches `https://models.dev/api.json` without credentials at most once a day.
- **Updates:** once a day (unless turned off in Settings) and when you click Check now, fetches `appcast.xml` from the latest release on `https://github.com/JayBirdZhang/Headroom`; a newer version is downloaded from there and installed only if its signature matches the key in the app. Nothing about you or your Mac is sent beyond the request itself.
- **Bug reports:** nothing is sent by the app; it shows editable plain text and opens a pre-filled GitHub or Google Form link in your browser.
