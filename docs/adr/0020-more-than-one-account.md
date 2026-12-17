# More than one account

People keep a work and a personal login for Claude, Codex, Copilot or Grok. Each one has its own limits, so each gets its own gauge.

## Where a second login lives

These CLIs keep one login per config folder, and are pointed at another folder with an environment variable. Headroom asks for that folder, and never guesses one.

- **Claude Code:** `CLAUDE_CONFIG_DIR`. Anthropic's docs say to give each account its own folder. On macOS the login is in the Keychain item `Claude Code-credentials-<hash>`, where the hash is the first 8 hex digits of SHA-256 of the folder exactly as `CLAUDE_CONFIG_DIR` spells it. `~/x`, `/Users/me/x` and `/Users/me/x/` are three different items. Headroom keeps the absolute path, and tries that spelling, with a trailing slash, and the `~/` spelling, each with and without the slash. Elsewhere it's `<folder>/.credentials.json`.
- **Codex:** `CODEX_HOME`. The login is `<folder>/auth.json`, read the way ADR 0018 reads the default one.
- **Copilot:** `COPILOT_HOME`. Reads only `<folder>/config.json` (inline token, `gh` matched by login name with `--no-refresh`, or the `copilot-cli` Keychain item for that user, opted in because the user added the folder). It never falls back to editor plugins or `gh`'s active user. Multiple users inside a single `config.json` or `gh` config aren't split automatically.
- **Grok:** `GROK_HOME`. Reads `<folder>/auth.json` read-only without refreshing its single-use refresh token, the same way ADR 0021 reads the default one.

An added account reads only its own folder's file and its own Keychain items. It never falls back to the unsuffixed item or the default folder, which would show the same login twice. A folder that is the default one, or one already added, is turned down.

Some older Claude Code versions shared one Keychain item between folders. An added folder from one of them has no item of its own, so its gauge says "Sign in" until Claude Code signs in there again. That needs checking with real logins.

## What's read, and what isn't

Logins stay read-only (ADR 0001). Adding an account adds no new kind of read: the same file, the same `security find-generic-password`, the same usage request, for one more folder. Finding accounts stays `stat()`-only (ADR 0018). Headroom never writes to the folder.

When a login is missing, **Sign in** opens Terminal with `CLAUDE_CONFIG_DIR=<folder> claude auth login`, `CODEX_HOME=<folder> codex login`, `COPILOT_HOME=<folder> copilot login` or `GROK_HOME=<folder> grok login`, so the CLI signs in to that folder and not the default one.

History from an added folder (Claude's `projects`, Codex's `sessions` and `archived_sessions`, Grok's `sessions`) is counted in the dashboard too, kept in a database of its own beside the main one (`usage-claude-2.sqlite`, `usage-grok-2.sqlite`, etc.). The main database keeps daily totals by day, provider and model, which can't be split by login later, so a separate file is what lets **Remove** take that login's history with it. The dashboard adds the files together. A message copied between two logins' folders would count twice; separate logins don't share sessions, so it isn't expected. A provider with two accounts still shows no model split in the glance.

## Names

The first account keeps its provider's name and its ids (`claude`, `claude.session`), so saved order, hidden gauges and alerts carry on. An added one gets an id like `claude-2`.

The default name is short: the folder's own name when it's a word of up to 8 letters (`~/.claude-work` → "Claude Work"), otherwise "Claude 2". Never an email: it doesn't fit a dial, and Headroom doesn't keep one. Any account can be renamed. Bug reports name the provider and a number, never an account name or folder.

## Grouped or separate

Separate is the default: one dial per account. Grouped shows one dial per app, named for the app with "×2", and each limit is the logins' total: the average of what each has used, so 100% and 0% read 50%. Plans can differ in size, but Headroom only knows percentages, so every login counts the same. Monthly windows (Copilot, Grok) average the same way, keeping `"Month"` when all accounts are monthly (or `"Limit"` if window periods differ). The total resets when the first login does, since some of it comes back then, and runs out early only if every login does. Every account is still read, the warning sentence and notifications still look at each one, so a login that's out still says so, and the dashboard lists them all.

## A glance that stays small

The glance shows every enabled dial, up to 8, in order. Up to three keep their size. Four or more get smaller dials, four to a row, in two rows at most, inside the same 400-point width. Holding ⌘ to drag works in one row only; Settings can always reorder.

## Left out

- **Gemini app:** the app keeps one Google session of its own (ADR 0005). A second one means a second set of Google cookies on disk, which isn't worth it yet.
- **Antigravity:** read through `agy`, which keeps one login and has no documented setting for another folder. Running it with another `HOME` could make it write there.
- **Cursor:** one desktop app (`~/Library/Application Support/Cursor/User/globalStorage/state.vscdb`) and one browser cookie (`cursor.com`), with no config folder for a second login.

## Adding one

Someone with Claude, Codex, Copilot or Grok found sees one line in Settings: **Another login** with a "+ Claude", "+ Codex", "+ Copilot" or "+ Grok" button for each one that's found. Once a provider has two accounts, their rows get a menu to rename and remove, and Settings shows the Group switch.
