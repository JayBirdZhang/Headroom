# Read-only access to provider credentials

Headroom uses the logins that the official clients already keep: Claude Code's OAuth token and, if the user prefers it for the Gemini web app, browser session cookies (ADR 0005). It never refreshes a token, never writes to a client's credential store, and never calls an endpoint that changes account state, such as sending a prompt. When a login has expired, the Provider turns stale, with a hint to run the CLI or sign in again, and that client renews its own login.

We accept stale data so that Headroom's traffic looks like the client's own read-only traffic, which keeps the risk of an account being flagged low. Rotating a refresh token behind a CLI's back can also sign the user out of that CLI.

The one exception is the app's own Google sign-in for the Gemini web app (ADR 0005). That session belongs to Headroom and to no other client, so renewing it can't sign anyone out.

Where a Provider exposes no readable token, Headroom runs the client itself for a single read-only call and lets it handle its own login: `agy -p /usage --output-format json` for Antigravity. Headroom never sees a Google token.

When Claude's or Codex's login no longer works, Settings can open Terminal with that client's own sign-in command. It runs only when the user presses the button, and the client still writes its own login.

## Consequences

- If a CLI sits unused until its login expires, that Provider's limits go stale. That is intended, not a bug to fix with a refresh flow.
- If staleness becomes a real problem, revisit it with a new ADR rather than quietly adding refresh logic.
