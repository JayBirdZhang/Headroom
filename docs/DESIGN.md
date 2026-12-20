# How Headroom looks

**A dark instrument panel.** Headroom is a piece of black hardware that grows out of the notch. Every
amount is a row of small lit segments, and the unlit ones show what's left.

In three words: **dark, segmented, calm.**

This is a direction, not a rulebook. It explains what the app does today, so that a new part has
something to match. A better idea beats it: try the idea, look at it, then update this page.

## What it leans on today
- **The notch's black, throughout.** The glance, the dashboard and Settings share it, so they read as one
  object. It's plain black, so that the only colors are the ones that mean something.
- **Tiles for amounts.** Rings, meters, chart bars, model shares and the hour grid are built from lit and
  unlit tiles (`Tile`, `Surface.unlit`). Their corners come from GitHub's contribution graph: about a fifth
  of the short side, two points at most.
- **Crisp corners for what's measured, round ones for what you press.**
- **The glance is white until you point — unless there's one app.** White is the five hours. The week takes its
  supplier's color, orange for Claude, green for OpenAI and blue for Google in the Makers palette. With one app, five
  hours and the week stand side by side under its single name (and in the launch greeting and Settings preview too),
  and pointing at either colors its lit segments by model and names their estimated shares underneath. Whenever two
  dials or fewer are shown, the panel narrows around the notch and the Dashboard button becomes a filled icon button.
  Coral is a limit that runs out early or is used up.
- **In the dashboard color mostly names a model.** A green and red mark lines added and removed. The rest is
  white and grey.
- **One leading number per screen,** set wide like the lettering on audio gear (`Font.figure`).
- **Words only when they help, and only once.** A limit's line always says when it resets, and turns coral if it won't last until then. With two or
  more apps the week is out of view, so the glance grows a sentence when one is used up or will be too soon; resting
  on a gauge shows the week and when it resets, because the pace mark already says whether it will last. With one app
  the week is in view, so there is no top sentence and each limit carries its own reset time (sharing one
  line when both say the same thing, such as "Sign in" or "Reading").
- **A button with words is filled in,** and lights up only while it's pointed at.
- **Buttons beside the notch.** That row is there anyway, so the panel needs no other, and the edge of the
  screen stops the pointer on them.
- **Pace marks sit outside the graphic,** a small pointer, so they're never lost among lit segments.
- **Time left, not clock times.** "Resets in 1 hr 30 min". Forecasts are rounder, because they are guesses.
- **Quick motion.** Segments light in turn and digits roll, in about a third of a second.
- **A hello from the notch.** At launch the notch opens for two seconds with the app's name and the current
  levels. The first time, the welcome window comes first and shrinks into the notch, and then it says hello.
- **A choice of looks is shown, not named.** The first-run window and Settings draw each look in a card of its own, so it's clear there
  are others. The chosen one has a brighter outline and a check.
- **The icon is a gauge.** It swings out of the corner in the five Makers colors, a little brighter than in the app. The blocks before the
  needle are lit and the ones after it are dim, so it shows what's used and what's left.
- **Detail on pointing.** A gauge turns from five hours to the week. A chart bar shows its unlit segments
  and puts its amount in the header.

## What the user has asked for
These came from them directly, about the thing named:
- Opening and loading animations short and modest; rolling digits with less dissolve.
- Five hours first, the week when pointing at a gauge. No second ring or bar for it.
- Claude in Antigravity inside Antigravity's graphic: one tile at its level, in Claude's color. The glance's text never
  mentions it.
- The glance's sentence only for what's pressing, and no text when nothing is.
- What's left until a reset, not the time of it.
- A button in the glance to quit.
- The glance as minimal as possible: no model colors or legend, few colors, and a smaller panel.
- A color that tells the week from the five hours: the supplier's. One blue for all, and the color of the most
  used model, were tried and dropped.
- A Dashboard button that looks like one.
- A smooth line chart like T3 Code's as another way to draw the dashboard's chart: one line for each maker, or one
  line for each model when the whole range comes from one maker.
- With one provider, show its five hours and its week side by side, in a narrower panel for two dials or fewer, and
  show the estimated per-model split on hover. Rings and Line are the defaults for new installs.
- Providers in an order of their own, by dragging: a row in Settings, or a gauge in the glance with ⌘ held. The others
  make room as it passes them halfway. Arrow buttons were dropped.
- Both looks side by side in Settings, like in the first-run window, instead of a switch between two words.
- Chart bars without rounded tops, with a line at zero, and a highlight the size of the bar.
- Muted palettes, all about as vivid as Makers (the favourite and the default) and Tokyo Night. Catppuccin and
  Apple were dropped as too close to Tokyo Night, and Lagoon was softened.
- Only a dial's graphic turns it to the week, not its name or time.
- A glance that's closing can only be opened again from the notch itself, and a pointer passing along the menu bar doesn't open it.
- One **Add an account** row in Settings whose button opens into one outlined strip of providers, logo and name, sliding out of it to the left while the words make room and the button turns into a cross. The row keeps its height, instead of a button for every app or a system menu. The same one-colour logos sit beside the names under "In the notch". Those rows are dragged by their names, with a hand pointer and a line of text to say so, as a grip on each was one control too many. Removing one turns its row into the question, not a system alert.
- Numbers that only ever slide. A new digit never fades in.
- Segmented bars, with segments a little thicker than the first version.
- The hour grid after GitHub's contribution graph, and the same corners elsewhere.
- An icon that clearly measures usage, in the palette's colors. The notch, bar, letter and doorway icons
  were tried and dropped.
- Plain black as the only background. Dither, full Glass and a glass fade were tried and dropped: the
  wallpaper showing through tinted the model colors and made text hard to read.
