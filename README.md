<p align="center">
  <img src="docs/images/icon.png" width="128" alt="Headroom app icon">
</p>

<h1 align="center">Headroom</h1>

<p align="center">
  <b>Your AI usage, in the notch.</b><br>
  See how much of your Claude, Codex, Gemini, Antigravity, Cursor, Copilot and Grok limits you've used, and whether they're on track for the reset.
</p>

<p align="center">
  <a href="https://github.com/JayBirdZhang/Headroom/releases/latest"><img src="docs/images/badge-release.svg" height="28" alt="Release: 1.0.2"></a>
  <img src="docs/images/badge-macos.svg" height="28" alt="macOS 14 or later">
  <img src="docs/images/badge-swift.svg" height="28" alt="Swift 6">
  <img src="docs/images/badge-size.svg" height="28" alt="Download: 2.2 MB">
  <a href="LICENSE"><img src="docs/images/badge-license.svg" height="28" alt="License: GPL-3.0"></a>
</p>

<p align="center">
  <img src="docs/images/hero.png" width="896" alt="Headroom open under a MacBook's notch, with a ring each for Claude, Gemini and Antigravity">
</p>

Move your cursor to the notch and your limits open under it. Each ring is a five-hour limit. The small pointer is
where steady use would be by now, and dragging your cursor onto each ring shows you your weekly usage. Move away from the notch and it's gone.

## Features

- **Every limit at a glance.** Five hours first, and the week when you hover over it. Monthly plans (Cursor, Copilot, Grok) show their month directly. With one provider you see both limits, and pointing shows which models used them.
- **Only the important stuff.** Color and a short warning appear when a limit will run out early. Optional notifications tell you then, and when a used-up limit is back.
- **More than one login.** Work and personal Claude, Codex, Copilot or Grok logins: a dial each, or one per app.
- **Any display.** Follows your pointer across screens by default, or pins to one display in Settings (falling back when your lid is closed).
- **What it would have cost.** A dashboard adds up your tokens at API prices, by model, day and hour. You can still see usage by tokens too.
- **Yours to look at.** Rings or meters, lines or bars, and six palettes.
- **Tiny.** 2.2 MB to download, and no CPU use while it waits.

<table>
  <tr>
    <td width="50%"><img src="docs/images/glance-one.png" alt="Claude's five-hour and weekly limits side by side in the smaller panel when it's the only provider"></td>
    <td width="50%"><img src="docs/images/glance-week.png" alt="Antigravity's ring showing its weekly limit"></td>
  </tr>
  <tr>
    <td align="center">One provider: five hours and week side by side</td>
    <td align="center">Hover over a limit for its week</td>
  </tr>
  <tr>
    <td width="50%"><img src="docs/images/glance-warning.png" alt="A sentence saying that Antigravity's week is used up and when it's back"></td>
    <td width="50%"><img src="docs/images/glance-meters.png" alt="The same limits drawn as meters"></td>
  </tr>
  <tr>
    <td align="center">A warning when you need one</td>
    <td align="center">Meters instead of rings</td>
  </tr>
  <tr>
    <td width="50%"><img src="docs/images/glance-accounts.png" alt="Five smaller dials in two rows: two Claude logins, two Codex logins and Antigravity"></td>
    <td width="50%"><img src="docs/images/glance-grouped.png" alt="The same logins grouped into one dial per app, each showing their total, with ×2 or ×3"></td>
  </tr>
  <tr>
    <td align="center">More than one login: a dial each</td>
    <td align="center">Or grouped, one per app</td>
  </tr>
</table>

## Dashboard

Click the glance for the last 7, 30 or 90 days. Point at a day for its numbers, click it for its hours, or pick a
model to see it alone. Click a square in the hours grid to see which models used that hour.

<p align="center">
  <img src="docs/images/dashboard.png" width="840" alt="The dashboard: cost over 30 days as smooth lines, use by weekday and hour, agent time, tool calls and lines changed">
</p>

<table>
  <tr>
    <td width="50%"><img src="docs/images/dashboard-day.png" alt="One day, hour by hour"></td>
    <td width="50%"><img src="docs/images/dashboard-bars.png" alt="The same 30 days as stacked bars by model"></td>
  </tr>
  <tr>
    <td align="center">One day, hour by hour</td>
    <td align="center">Stacked bars instead of lines</td>
  </tr>
</table>

## Palettes

<p align="center">
  <img src="docs/images/palettes.png" width="884" alt="The same chart in the Makers, Catppuccin, Tokyo Night, Lagoon, Orchid and Apple palettes">
</p>

Lagoon and Orchid maintain clarity even if you're color blind.

<details>
<summary><b>See the Settings window</b></summary>
<br>
<p align="center">
  <img src="docs/images/settings.png" width="480" alt="Settings: rings or meters, line or bars, palette, which limits to show, alerts and opening at login">
</p>
</details>

<sub>Every picture here is drawn from the app's own views with made-up data.</sub>

## Install

You need macOS 14 (Sonoma) or later, on Apple Silicon or Intel.

1. Download [Headroom.dmg](https://github.com/JayBirdZhang/Headroom/releases/latest/download/Headroom.dmg), open it and
   drag Headroom into Applications.
2. Open Headroom. macOS stops it, because it isn't signed with a paid Apple developer account.
3. In System Settings, Privacy & Security, scroll down and click **Open Anyway**. You only do this once.

It keeps itself up to date after that. You can turn that off in Settings.

| To | Do this |
|---|---|
| See your limits | Move the cursor to the notch, or the middle of the top edge on a Mac without one |
| Change their order | Drag them in Settings, or hold ⌘ and drag in the glance |
| Add another login | **Another login** in Settings (Claude, Codex, Copilot or Grok) |
| Open the dashboard | Click the glance, or open Headroom again from Spotlight |
| Open Settings or quit | Use the buttons in the glance, or right-click the notch |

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

</details>

## What it reads

| | Limits | Tokens and cost |
|---|---|---|
| **Claude** | Claude Code's login | Claude Code's history |
| **Codex** (Beta) | Codex's login | Codex's history |
| **Gemini app** | A Google sign-in, if you turn it on | Not available |
| **Antigravity** | Google's `agy` command | Antigravity's conversations, including those from T3 Code |
| **Cursor** (Beta) | Cursor's stored login (Keychain or browser opt-in if encrypted) | Not available |
| **Copilot** (Beta) | Copilot CLI, editor plugins, or `gh` (when turned on) | Not available |
| **Grok** (Beta) | Grok CLI's `~/.grok/auth.json` | Grok CLI's `~/.grok/sessions` |

<p align="center">
  <img src="docs/images/glance-providers.png" width="580" alt="Seven compact dials in two rows: two Claude logins, Codex, Antigravity, plus monthly dials for Cursor, Copilot and Grok">
</p>

Sign in to those apps as usual and Headroom finds them (Keychain-backed logins wait until you allow them in Settings). For a second Claude, Codex, Copilot or Grok login, use **Another login** in Settings and choose its folder (`CLAUDE_CONFIG_DIR`, `CODEX_HOME`, `COPILOT_HOME` or `GROK_HOME`). Headroom reads that folder's login and history the same way, and forgets its history when you remove it. Codex, Cursor, Copilot and Grok are Beta because they have only been tested with made-up data. If you use one, [say how it goes](#faq).

> [!IMPORTANT]
> **These limits have no official way in.** To read Claude's, Headroom uses Claude Code's login and identifies itself
> as Claude Code. Anthropic means that login for its own apps, and its terms don't clearly allow this. Headroom only
> asks how much you've used, and never sends a prompt, but Anthropic could block it or act on an account. If that
> worries you, turn Claude off in Settings. Codex, Gemini, Cursor, Copilot and Grok limits aren't official either.

## Privacy

- **No account, no server, no tracking.** Headroom talks only to the providers you use,
  [models.dev](https://models.dev) for API prices, and GitHub for updates.
- **Your history stays on your Mac.** Headroom keeps token counts and totals, never your prompts or the replies.
- **Your logins are only read,** never renewed, changed or shown. For Gemini, Headroom keeps a Google
  session of its own, in an unencrypted file only your user account can read. Turning Gemini off deletes it.

[SECURITY.md](SECURITY.md) lists what it reads and every address it contacts.

## FAQ

**Is the cost what I pay?**
No. It's what the same tokens would cost through the API. On a subscription, you pay your plan's price.

**How does it know which models used a limit?**
It estimates, from the history on this Mac. The limits themselves are only one percentage.

**Why did a limit stop updating?**
The glance says why. Most often a login has expired: click it, then **Sign in**.

**How light is it?**
About 14 MB of memory while waiting, on an M4. Limits refresh when you open the glance, and about every 20 minutes
if alerts are on. See the [measurements](docs/EFFICIENCY.md).

**Found a bug?**
Open Settings and choose **Report a bug**, or use a [GitHub issue](https://github.com/JayBirdZhang/Headroom/issues/new?template=bug.yml) or the [Google Form](https://docs.google.com/forms/d/e/1FAIpQLScvJkGlOBwQI3JvHHAyL8ovMlIYzxm2XAJmrmlGDR2SG6ohGQ/viewform), which needs no account.

## Development

```bash
swift build                   # build
swift test                    # run the tests, which use only made-up data
./Scripts/readme-images.sh    # redraw the pictures above
```

| | |
|---|---|
| [`Sources/UsageCore`](Sources/UsageCore) | Limits, history and prices. No UI. |
| [`Sources/Headroom`](Sources/Headroom) | The app: the notch, the dashboard and Settings |
| [`docs/PLAN.md`](docs/PLAN.md) | What it shows and where the numbers come from |
| [`docs/DESIGN.md`](docs/DESIGN.md) | How it looks, and why |
| [`docs/ROADMAP.md`](docs/ROADMAP.md) | What's next |
| [`docs/adr`](docs/adr) | Decisions worth remembering |

## Credits

Headroom started from [Tinybar](https://github.com/ThiloReintjes/tinybar) by Thilo Reintjes and contributors.
Reading the Gemini app's limits follows [CodexBar](https://github.com/steipete/CodexBar). Two palettes come from
[Catppuccin](https://catppuccin.com) and [Tokyo Night](https://github.com/folke/tokyonight.nvim).

Headroom is an independent project. It isn't made or endorsed by Anthropic, Cursor, GitHub, Google, OpenAI or xAI, and their product names
are their trademarks.

## License

Copyright (C) 2026 JayBirdZhang. Headroom is free software under the [GNU General Public License](LICENSE), version 3
or later, without any warranty.

You may use, change and share it, even for money, but anything you distribute that is based on it must also be
released under the GPL with its full source code. Parts from other projects keep
[their own licenses](THIRD_PARTY_NOTICES.md). The name "Headroom" and the app icon are not covered by the license.
