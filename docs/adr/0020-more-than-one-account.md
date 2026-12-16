# More than one account

People keep a work and a personal Claude login, or two Codex logins. Each one has its own limits, so each gets its own gauge.

## Where a second login lives

Both CLIs keep one login per config folder, and are pointed at another folder with an environment variable. Headroom asks for that folder, and never guesses one.

- **Claude Code:** `CLAUDE_CONFIG_DIR`. Anthropic's docs say to give each account its own folder. On macOS the login is in the Keychain item `Claude Code-credentials-<hash>`, where the hash is the first 8 hex digits of SHA-256 of the folder exactly as `CLAUDE_CONFIG_DIR` spells it. `~/x`, `/Users/me/x` and `/Users/me/x/` are three different items. Headroom keeps the absolute path, and tries that spelling, with a trailing slash, and the `~/` spelling, each with and without the slash. Elsewhere it's `<folder>/.credentials.json`.
- **Codex:** `CODEX_HOME`. The login is `<folder>/auth.json`, read the way ADR 0018 reads the default one.

An added account reads only its own folder's file and its own Keychain items. It never falls back to the unsuffixed item or `~/.claude`, which would show the same login twice. A folder that is the default one, or one already added, is turned down.

Some older Claude Code versions shared one Keychain item between folders. An added folder from one of them has no item of its own, so its gauge says "Sign in" until Claude Code signs in there again. That needs checking with real logins.

## What's read, and what isn't

Logins stay read-only (ADR 0001). Adding an account adds no new kind of read: the same file, the same `security find-generic-password`, the same usage request, for one more folder. Finding accounts stays `stat()`-only (ADR 0018). Headroom never writes to the folder.

When a login is missing, **Sign in** opens Terminal with `CLAUDE_CONFIG_DIR=<folder> claude auth login` or `CODEX_HOME=<folder> codex login`, so the CLI signs in to that folder and not the default one.

History from an added folder (`projects`, `sessions`, `archived_sessions`) is counted in the dashboard too, since it's the same kind of file Headroom already reads. History doesn't say which login made it, so a provider with two accounts shows no model split in the glance.

## Names

The first account keeps its provider's name and its ids (`claude`, `claude.session`), so saved order, hidden gauges and alerts carry on. An added one gets an id like `claude-2`.

The default name comes only from what's already read: a Codex login's email (from the `id_token` Headroom already parses), or the folder's own name (`~/.claude-work` → "Claude (Work)"). Otherwise it's "Claude 2". Any account can be renamed. Bug reports name the provider and a number, never an account name, email or folder.

## Grouped or separate

Separate is the default: one dial per account. Grouped shows one dial per app. Its five hours are those of the account that has used most of its five hours, and pointing at it shows the week of the account that has used most of its week. So the dial is never emptier than any account behind it. It's labelled with that account's name and "+1". Every account is still read, the warning sentence and notifications still look at each one, and the dashboard lists them all.

## A glance that stays small

The glance shows up to 3 apps, as before. Their accounts can add dials, up to 8. Up to three dials keep their size. Four or more get smaller dials, four to a row, in two rows at most, inside the same 400-point width. Holding ⌘ to drag works in one row only; Settings can always reorder.

## Left out

- **Gemini app:** the app keeps one Google session of its own (ADR 0005). A second one means a second set of Google cookies on disk, which isn't worth it yet.
- **Antigravity:** read through `agy`, which keeps one login and has no documented setting for another folder. Running it with another `HOME` could make it write there.

Cursor, Copilot and Grok can use the same model: an account is a provider plus a folder, and a provider says whether it can read one.

## Adding one

Someone with one account sees nothing new. The way in is quiet: right-click Claude or Codex in Settings and choose **Add Another Claude Login…** (or Codex). Once a provider has two accounts, their rows get a menu for rename, remove and adding another, and Settings shows the Group switch.
