<p align="center">
  <img src="docs/images/icon.png" width="128" alt="Headroom app icon">
</p>

<h1 align="center">Headroom</h1>

<p align="center">
  <b>Your AI limits, in the notch.</b><br>
  See how much of your Claude, Gemini and Antigravity limits you've used, and whether they'll last.
</p>

<p align="center">
  <a href="https://github.com/JayBirdZhang/Headroom/releases/latest"><img src="docs/images/badge-release.svg" height="28" alt="Release: 1.0.0"></a>
  <img src="docs/images/badge-macos.svg" height="28" alt="macOS 14 or later">
  <img src="docs/images/badge-swift.svg" height="28" alt="Swift 6">
  <img src="docs/images/badge-size.svg" height="28" alt="Download: 2.1 MB">
  <a href="LICENSE"><img src="docs/images/badge-license.svg" height="28" alt="License: GPL-3.0"></a>
</p>

<p align="center">
  <img src="docs/images/hero.png" width="896" alt="Headroom open under a MacBook's notch, with a ring each for Claude, Gemini and Antigravity">
</p>

Rest the pointer on the notch and Headroom opens under it. Each ring is a five-hour limit. The small
pointer is where steady use would be by now: behind it, you have room to spare. Move away and it's gone.

## Features

- **Every limit at a glance.** Five-hour limits first, and the week when you point. With one provider, both sit side by side in a smaller panel, and pointing shows which models used each.
- **Pace, not just percent.** The mark shows whether you're ahead of steady use or behind it.
- **Speaks up only when it matters.** Color and a short warning appear when a limit is used up or will run out early.
- **What it would have cost.** A dashboard adds up your tokens at API prices, by model, day and hour.
- **What got done.** Agent time, tool calls and lines changed.
- **Optional alerts.** One notification when a weekly limit is going to run out early, at most once a week for each.
- **Yours to look at.** Rings or meters, lines or bars, and six palettes.
- **Tiny.** 2.1 MB to download, and no CPU use while it waits.

<table>
  <tr>
    <td width="50%"><img src="docs/images/glance-one.png" alt="Claude's five-hour and weekly limits side by side in the smaller panel when it's the only provider"></td>
    <td width="50%"><img src="docs/images/glance-week.png" alt="Antigravity's ring showing its weekly limit"></td>
  </tr>
  <tr>
    <td align="center">One provider: five hours and week side by side</td>
    <td align="center">Point at a limit for its week</td>
  </tr>
  <tr>
    <td width="50%"><img src="docs/images/glance-warning.png" alt="A sentence saying that Antigravity's week is used up and when it's back"></td>
    <td width="50%"><img src="docs/images/glance-meters.png" alt="The same limits drawn as meters"></td>
  </tr>
  <tr>
    <td align="center">A warning when you need one</td>
    <td align="center">Meters instead of rings</td>
  </tr>
</table>

## Dashboard

Click the glance to see the last 7, 30 or 90 days. Point at a day for its numbers, click it for its hours, or
pick a model to see it alone.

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

Lagoon and Orchid keep every pair of models apart for color-blind eyes.

<details>
<summary><b>See the Settings window</b></summary>
<br>
<p align="center">
  <img src="docs/images/settings.png" width="480" alt="Settings: look, palette, chart, which limits to show, alerts and opening at login">
</p>
</details>

<sub>Every picture here is drawn from the app's own views with made-up data.</sub>

## Install

You need macOS 14 (Sonoma) or later, on Apple Silicon or Intel.

1. Download [Headroom.dmg](https://github.com/JayBirdZhang/Headroom/releases/latest/download/Headroom.dmg), open it and
   drag Headroom into Applications.
2. Open Headroom. macOS stops it, because it isn't signed with a paid Apple developer account.
3. In System Settings, Privacy & Security, scroll down and click **Open Anyway**. You only do this once.

After that it keeps itself up to date: it checks once a day, and installs a new version while nothing of its own is
open. You can turn that off in Settings, or check whenever you like.

Headroom has no Dock or menu bar icon. It says hello from the notch when it starts, then waits there. On a Mac
without a notch, rest the pointer at the middle of the screen's top edge.

| To | Do this |
|---|---|
| See your limits | Rest the pointer on the notch |
| See a weekly limit | Point at its gauge |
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
| **Claude** | Claude Code's login on this Mac | Claude Code's history |
| **Gemini app** | A Google sign-in window in Headroom | Not available |
| **Antigravity** | Google's `agy` command | Antigravity's conversations, including those from T3 Code |

Sign in to Claude Code or Antigravity as usual and Headroom finds them. Gemini is off until you turn it on in
Settings.

## Privacy

- **No account, no server, no tracking.** Headroom talks only to Anthropic, Google,
  [models.dev](https://models.dev), which lists API prices, and GitHub, for updates.
- **Your history stays on your Mac.** It's read here, and Headroom keeps token counts and totals, never your prompts or
  the replies.
- **Your logins are only read.** Headroom never renews, changes or prints Claude Code's or Antigravity's login.
- **The Gemini sign-in is the exception.** Google has no official way to read those limits, so Headroom keeps a
  session of its own, in a file only your user account can read. It isn't encrypted. Turning Gemini off deletes it.

The reasoning is in [read-only logins](docs/adr/0001-read-only-credentials.md) and
[the Google sign-in](docs/adr/0005-browser-cookie-consent.md).

## FAQ

**Is the cost what I pay?**
No. It's what the same tokens would cost through the API. On a subscription, you pay your plan's price.

**How does it know which models used a limit?**
It estimates. The limits themselves only give one percentage, so Headroom splits it from the history on this Mac.

**Why did a limit stop updating?**
Its login has probably expired. Open Claude Code or sign in to Antigravity again, and Headroom picks it up.

**How light is it?**
About 14 MB of memory while waiting, on an M4. There's no polling: limits refresh when you open the
glance, and Claude's about every 20 minutes if alerts are on. See the [measurements](docs/EFFICIENCY.md).

**Found a bug?**
Open Settings and choose **Report a bug**, or use a [GitHub issue](https://github.com/JayBirdZhang/Headroom/issues/new?template=bug.yml) or the [Google Form](https://docs.google.com/forms/d/e/1FAIpQLScvJkGlOBwQI3JvHHAyL8ovMlIYzxm2XAJmrmlGDR2SG6ohGQ/viewform).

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

Headroom is an independent project. It isn't made or endorsed by Anthropic or Google, and their product names are
their trademarks.

## License

Copyright (C) 2026 JayBirdZhang.

Headroom is free software: you can redistribute it and/or modify it under the terms of the
[GNU General Public License](LICENSE) as published by the Free Software Foundation, either version 3 of the
License, or (at your option) any later version. It is distributed in the hope that it will be useful, but WITHOUT
ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
GNU General Public License for more details.

In short: you may use, change and share it, even for money, but anything you distribute that is based on it must
also be released under the GPL with its full source code.

The parts that come from other projects keep their own licenses; see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). The name "Headroom" and the app icon are not covered by the license.
