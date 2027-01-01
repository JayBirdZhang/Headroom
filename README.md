<p align="center">
  <img src="docs/images/icon.png" width="128" alt="Headroom app icon">
</p>

<h1 align="center">Headroom</h1>

<p align="center">
  <b>Your AI usage, in the notch.</b><br>
  See how much of your Claude, Codex, Gemini, Antigravity, Grok Build and Copilot limits you've used, and whether they're on track for the reset.
</p>

<p align="center">
  <a href="https://github.com/JayBirdZhang/Headroom/releases/latest"><img src="docs/images/badge-release.svg" height="28" alt="Release: 1.3.0"></a>
  <img src="docs/images/badge-macos.svg" height="28" alt="macOS 14 or later">
  <img src="docs/images/badge-size.svg" height="28" alt="Download: 2.5 MB">
  <a href="LICENSE"><img src="docs/images/badge-license.svg" height="28" alt="License: GPL-3.0"></a>
</p>

<p align="center">
  <img src="docs/images/hero.png" width="896" alt="Headroom open under a MacBook's notch, with a ring each for Claude, Gemini and Antigravity">
</p>

Move your cursor to the notch and your limits open under it. Each ring is a five-hour limit, and the small pointer
is where steady use would be by now. Point at a ring for its week, and how much of it you can still use before it
resets. Move away and it's gone.

## Install

Download [Headroom.dmg](https://github.com/JayBirdZhang/Headroom/releases/latest/download/Headroom.dmg), drag
Headroom into Applications and open it. It needs macOS 14 (Sonoma) or later, on Apple Silicon or Intel, and keeps
itself up to date.

## What you get

- **Warnings only when they matter:** when a limit will run out early and, with notifications on, when a used-up one is back.
- **More than one login:** work and personal Claude, Codex, Gemini, Copilot or Grok Build, as a dial each or one per app.
- **A dashboard:** your tokens, or what they'd cost at API prices, by model, day and hour.
- **Your look:** rings or meters, lines or bars, and four palettes.

<p align="center">
  <img src="docs/images/dashboard.png" width="840" alt="The dashboard: cost over 30 days as smooth lines, use by weekday and hour, agent time, tool calls and lines changed">
</p>

<details>
<summary><b>More pictures</b></summary>
<br>
<p align="center">
  <img src="docs/images/glance-one.png" alt="Claude's five-hour and weekly limits side by side in the smaller panel when it's the only provider">
  <img src="docs/images/glance-week.png" alt="Antigravity's ring showing its weekly limit">
  <img src="docs/images/glance-warning.png" alt="A sentence saying that Antigravity's week is used up and when it's back">
  <img src="docs/images/glance-meters.png" alt="The same limits drawn as meters">
  <img src="docs/images/glance-accounts.png" alt="Five dials in two rows: two Claude logins, two Codex logins and Antigravity">
  <img src="docs/images/glance-grouped.png" alt="The same logins grouped into one dial per app, each showing their total, with ×2 or ×3">
  <img src="docs/images/glance-providers.png" width="580" alt="Seven dials in two rows: two Claude logins, Codex, Antigravity, plus monthly dials for an older Cursor plan, Copilot and Grok Build">
  <img src="docs/images/dashboard-day.png" alt="One day, hour by hour">
  <img src="docs/images/dashboard-bars.png" alt="The same 30 days as stacked bars by model">
  <img src="docs/images/palettes.png" width="586" alt="The same chart in the Makers, Tokyo Night, Lagoon and Orchid palettes">
  <img src="docs/images/settings.png" width="480" alt="Settings: rings or meters, line or bars, palette, which limits to show, alerts and opening at login">
</p>
</details>

<sub>Every picture is drawn from the app's own views with made-up data.</sub>

## How to

| To | Do this |
|---|---|
| See your limits | Move the cursor to the notch, or the middle of the top edge on a Mac without one |
| Open the dashboard | Click the glance, or open Headroom again from Spotlight |
| Open Settings or quit | Use the buttons in the glance, or right-click the notch |
| Add another login | **Add an account** in Settings |
| Reorder | Drag in Settings, or hold ⌘ and drag in the glance |
| Rename | Double-click a name in Settings |
| Undo a removal | Press ⌘Z before closing Settings |

## What it reads

| | Limits | Tokens and cost |
|---|---|---|
| **Claude** | Claude Code's login | Claude Code's history |
| **Codex** | Codex's login | Codex's history |
| **Gemini app** | A Google sign-in, if you turn it on | Not available |
| **Antigravity** | Google's `agy` command | Antigravity's conversations, including those from T3 Code |
| **Older Cursor plans** (Beta) | Cursor's stored login (Keychain or browser opt-in if encrypted) | Not available |
| **Copilot** (Beta) | Copilot CLI, editor plugins, or `gh` (when turned on) | Not available |
| **Grok Build** (Beta) | Its CLI's `~/.grok/auth.json` | Its CLI's `~/.grok/sessions` |

Sign in to those apps as usual and Headroom finds them. A login kept in the Keychain waits until you allow it in
Settings. For a second login, choose its folder (Gemini asks you to sign in to Google instead). Beta providers have
only been tested with made-up data, so if you use one, [say how it goes](#faq).

## Privacy

- **No account, no server, no tracking.** Headroom talks only to the providers you use,
  [models.dev](https://models.dev) for API prices, and GitHub for updates.
- **Your history stays on your Mac,** as counts and totals, never your prompts or the replies.
- **Your logins are only read,** never renewed, changed or shown. The one exception is Gemini: Headroom keeps its own
  Google session, in an unencrypted file only your user account can read, and deletes it when you remove Gemini.

[SECURITY.md](SECURITY.md) lists everything it reads and contacts.

## FAQ

**Is the cost what I pay?**
No. It's what the same tokens would cost through the API.

**How does it know which models used a limit?**
It estimates from the history on this Mac. The limit itself is only one percentage.

**Why did a limit stop updating?**
The glance says why. Most often a login has expired: click it, then **Sign in**.

**How light is it?**
About 14 MB of memory while waiting, on an M4, and no CPU. See the [measurements](docs/EFFICIENCY.md).

**Found a bug?**
Open Settings and choose **Report a bug**, or use a [GitHub issue](https://github.com/JayBirdZhang/Headroom/issues/new?template=bug.yml) or the [Google Form](https://docs.google.com/forms/d/e/1FAIpQLScvJkGlOBwQI3JvHHAyL8ovMlIYzxm2XAJmrmlGDR2SG6ohGQ/viewform), which needs no account.

<details>
<summary><b>Build it yourself</b></summary>
<br>

This takes Swift 6, which comes with Xcode 16. A build of your own doesn't update itself.

```bash
git clone https://github.com/JayBirdZhang/Headroom.git
cd Headroom
./Scripts/build-app.sh
cp -R build/Headroom.app /Applications/
open /Applications/Headroom.app
```

`swift test` runs the tests, and `./Scripts/readme-images.sh` redraws the pictures. [`Sources/UsageCore`](Sources/UsageCore)
reads limits, history and prices; [`Sources/Headroom`](Sources/Headroom) is the app.

</details>

## Credits

Headroom started from [Tinybar](https://github.com/ThiloReintjes/tinybar) by Thilo Reintjes and contributors.
Reading the Gemini app's limits follows [CodexBar](https://github.com/steipete/CodexBar). One palette comes from
[Tokyo Night](https://github.com/folke/tokyonight.nvim).

Headroom is an independent project. It isn't made or endorsed by Anthropic, Cursor, GitHub, Google, OpenAI or xAI, and their product names
and logos are their trademarks. The logos are drawn from [Lobe Icons](https://github.com/lobehub/lobe-icons).

## License

Copyright (C) 2026 Jay Zhang. Headroom is free software under the [GNU General Public License](LICENSE), version 3
or later, without any warranty. Anything you distribute that is based on it must also be released under the GPL with
its full source code. Parts from other projects keep [their own licenses](THIRD_PARTY_NOTICES.md). The name
"Headroom" and the app icon are not covered by the license.
