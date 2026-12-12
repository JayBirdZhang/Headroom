# Task 1: make UsageCore small and correct

`Sources/UsageCore` is a copy of Tinybar's data layer with 7 providers. We need 3. Do the parts in
order and commit locally after each, with a plain imperative message.

## Part 1. Cut
- `ProviderID` keeps exactly `claude`, `gemini`, `antigravity`, in that order. Today's `.gemini` is
  really Antigravity (it runs `agy`), so rename it to `.antigravity` everywhere, including files and
  types: `GeminiProvider` becomes `AntigravityProvider`, `GeminiHistory` becomes
  `AntigravityHistory`, and the `Gemini` folder becomes `Antigravity`. The new `.gemini` means the
  Gemini web app. Someone else writes its provider, so only add the case: displayName "Gemini",
  cliCommand nil, loginHint "sign in at gemini.google.com", hasActivity false.
- Remove Codex, Cursor, Copilot, Grok, OpenCode, CLIProxyAPI, claude-swap, multiple accounts and
  pools, extra login folders, banked resets, plan value, status page incidents, release checks and
  limit alerts, with their tests and tables. `LimitWindow.poolRefill` and similar leftovers go too.
- Keep `ClaudeProvider` (Claude Code's login and the usage endpoint, without its browser fallback
  and `ClaudeWebAPI`), `AntigravityProvider`, `UsageStore` with Claude and Antigravity ingestion,
  `ProjectResolver` only if the store truly needs it, activity stats (agent time, tool calls, lines
  added, the weekday and hour heat map), `StatsSummary` and `UsageSummary` where still useful,
  `PricingService` and `PriceTable`, `LogWatcher`, `LimitForecast`, the SQLite helpers and `HTTP`.
- Keep `Sources/UsageCore/Cookies` with its Chromium reading code and `CredentialDatabase`. The
  Gemini provider will use them. Drop `BrowserFallback`.
- The app has never shipped, so `UsageStore` needs one fresh schema, with no migrations or backfill
  jobs. Keep `HistoryImport` in `Sources/UsageChecker` for the one job left: the first full import
  in a child process. Keep `usage-cli` with `limits`, `ingest [db]`, `usage [db]` and `stats [db]`.
- Delete the `docs/adr` files that no longer apply and correct the ones that stay.

## Part 2. Fix Claude's cost
See "Cost rules" in `docs/PLAN.md`.
- Split cache writes. `message.usage.cache_creation.ephemeral_1h_input_tokens` is the one-hour part
  of `cache_creation_input_tokens`; the rest is five-minute. Store it separately (for example
  `TokenCounts.cacheWrite1h`) and price it at twice the model's input price. Total tokens must not
  change.
- Count advisor calls. `message.usage.iterations` is an array. Entries with `type`
  `"advisor_message"` have their own `model`, `input_tokens`, `output_tokens`,
  `cache_read_input_tokens`, `cache_creation_input_tokens` and maybe `cache_creation`. They are not
  in the message's top-level counts, so record each as its own usage under its own model. Entries
  with type `"message"` are the top-level counts: ignore them.
- The existing rule holds for both. One message id appears on many lines and in several files
  (streaming, resumed and forked sessions); the latest copy replaces earlier ones, and nothing is
  counted twice. Give each advisor call a stable key from the message id and its position, and drop
  stale ones on replacement. Advisor calls add tokens and cost, but not prompts, tool calls,
  responses or agent time.
- Tests: one-hour against five-minute pricing; an advisor call under another model; the same message
  repeated with growing usage; the same message copied into a second file; reading one file twice.

## Part 3. Antigravity history
- Read conversation databases from all of these that exist, with no setting:
  `~/.gemini/antigravity-cli/conversations`, `~/.gemini/antigravity/conversations`,
  `~/.gemini/antigravity-acp/conversations` and every
  `~/.t3/userdata/providers/antigravity/<any>/antigravity-acp/conversations`. Resolve them through
  `Paths` with an injectable home, so tests use a temporary folder. A conversation in two roots
  counts once (the response id key does this; add a test). `LogWatcher` watches them all, and a root
  that appears after launch is picked up on the next refresh.
- Price Antigravity's models from models.dev's `google` table, and Claude models used through it
  (names starting with `claude`) from the `anthropic` table. Test both.

## Part 4. Daily use by model
Add a small public pure function that takes `[DailyUsage]` and a `PriceTable`. For a range of N days
ending today it returns one entry per day, empty days included, with tokens and cost per provider
and model, plus totals per provider and model sorted by cost. Test it, including a model with no
price.

## Done means
`swift build` has no warnings from our code, `swift test` passes and everything is committed. Aim
well under 5,500 lines in `Sources/UsageCore`. Don't weaken or delete a test for behaviour we keep.

Finish with a short report: the commits, lines in `Sources/UsageCore` before and after, the exact
public signatures the app should call (limits, history import and refresh, daily by model, stats),
and anything you were unsure about or left undone.
