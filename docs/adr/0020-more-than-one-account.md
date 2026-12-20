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

**Gemini** has no CLI folder. Its first login is already a Google sign-in of Headroom's own (ADR 0005), so a second one is the same window again, with its cookies in `gemini-2/gemini-session.json` in Headroom's folder: readable by the user alone, left out of backups, and deleted with **Remove**. The email tells the logins apart and stops one from being added twice. Only the first can use the browser's login instead.

## What's read, and what isn't

Logins stay read-only (ADR 0001). Adding an account adds no new kind of read: the same file, the same `security find-generic-password`, the same usage request, for one more folder. Finding accounts stays `stat()`-only (ADR 0018). Headroom never writes to the folder.

When a login is missing, **Sign in** opens Terminal with `CLAUDE_CONFIG_DIR=<folder> claude auth login`, `CODEX_HOME=<folder> codex login`, `COPILOT_HOME=<folder> copilot login` or `GROK_HOME=<folder> grok login`, so the CLI signs in to that folder and not the default one.

History from an added folder (Claude's `projects`, Codex's `sessions` and `archived_sessions`, Grok's `sessions`) is counted in the dashboard too, kept in a database of its own beside the main one (`usage-claude-2.sqlite`, `usage-grok-2.sqlite`, etc.). The main database keeps daily totals by day, provider and model, which can't be split by login later, so a separate file is what lets **Remove** take that login's history with it. The dashboard adds the files together. A message copied between two logins' folders would count twice; separate logins don't share sessions, so it isn't expected. A provider with two accounts still shows no model split in the glance.

## Names

The first account keeps its provider's name and its ids (`claude`, `claude.session`), so saved order, hidden gauges and alerts carry on. An added one gets an id like `claude-2`.

The default name is short: the folder's own name when it's a word of up to 8 letters (`~/.claude-work` → "Claude Work"), otherwise "Claude 2". Never an email: it doesn't fit a dial, and Headroom doesn't keep one. Any row can be renamed, in place: double-click its name, or right-click it. An empty name goes back to the default. Bug reports name the provider and a number, never an account name or folder.

## Grouped or separate

Separate is the default: one dial per account. Grouped shows one dial per app, named for the app with "×2", and each limit is the logins' total: the average of what each has used, so 100% and 0% read 50%. Plans can differ in size, but Headroom only knows percentages, so every login counts the same. Monthly windows (Copilot, Grok) average the same way, keeping `"Month"` when all accounts are monthly (or `"Limit"` if window periods differ). The total resets when the first login does, since some of it comes back then, and runs out early only if every login does. Every account is still read, the warning sentence and notifications still look at each one, so a login that's out still says so, and the dashboard lists them all.

## A glance that stays small

The glance shows every enabled dial, up to 8, in order. They are all the same size, four to a row, in two rows at most. Dials used to shrink from the fourth on, to stay inside 400 points, but one more provider made all of them look different. So a row of four widens the panel by one column, to 524 points, and a fifth dial starts a second row. Holding ⌘ to drag works in one row only; Settings can always reorder.

## Left out

- **Antigravity:** it keeps one Google login at a time, and tools that switch accounts do it by writing another login over it, which Headroom never does. It's read through `agy`, which keeps one login and has no documented setting for another folder. Running it with another `HOME` could make it write there.
- **Cursor:** one desktop app (`~/Library/Application Support/Cursor/User/globalStorage/state.vscdb`) and one browser cookie (`cursor.com`), with no config folder for a second login.

## Adding one

Someone with Claude, Codex, Gemini, Copilot or Grok Build found sees one line in Settings: **Add an account**. **Add** opens into a small button for each app that wasn't found on this Mac and for another login of each that was, sliding out of it along the same row.

Every row has a switch and a **Remove** button, which asks first, in the row itself. The switch hides a dial and always keeps its row, even for a provider that was added by hand and never found. A click on the name does nothing, as it may be the start of a drag or a double-click. **Remove** takes the row away and puts the provider back under **Add**, where it stays even if its login is still found. It never touches another app's login; it deletes only what's Headroom's own, an added login's history and a Gemini sign-in. A right-click offers **Rename** and **Remove** as well. ⌘Z brings a removed login back, with its place, name and history, until Settings closes, and ⇧⌘Z removes it again. A Gemini sign-in still leaves the disk at once and waits in memory only. An added login's history is deleted when Settings closes or the app quits, or at the next launch if it ended some other way. Once a provider has two accounts, Settings shows the Group switch.
