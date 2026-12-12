# Headroom

A tiny macOS notch app that shows how much of your Claude, Gemini and Antigravity limits you've
used, and whether you're on pace. Hover the notch for a quick glance, or click for a dashboard of
cost and activity by model; see `docs/PLAN.md`.

Build with `./Scripts/build-app.sh`. Needs macOS 14 and Swift 6.

Built on [Tinybar](https://github.com/ThiloReintjes/tinybar) (MIT).

How it should look, and why, is in `docs/DESIGN.md`.

Colors come from [Catppuccin](https://catppuccin.com) (MIT) and
[Tokyo Night](https://github.com/folke/tokyonight.nvim) (Apache 2.0). Apple uses the system's own colors.
Lagoon, Orchid and Makers are our own; the first two also keep every pair of models apart for color-blind eyes.
