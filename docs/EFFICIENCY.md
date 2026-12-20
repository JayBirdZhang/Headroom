# Headroom Overnight Efficiency Report

Measured on Apple M4 (10 cores, 16 GB RAM, macOS 27.2.1, Swift 6.4.2) with a Seatbelt-sandboxed, interleaved A/B benchmark suite (`Scripts/bench`) against the post-design `main` baseline (`1c313eb` / `b794b5f`). All **157 tests pass** with zero warnings, **18/18** history, dashboard, and limits result digests match baseline identically, and **60/60** `--snapshot` PNGs are bit-for-bit identical (`0` max channel difference).

> **Screen-locked overnight caveat:** The Mac display was locked overnight (`CGSSessionScreenIsLocked == true`), so the harness marked live on-screen `CADisplayLink` animation metrics in Glance, Dashboard, and Memory as `NOT VALID`. Size, Launch, Idle, Shipped Memory, Off-screen Drawing & Hover, History, Limits, and Build Time are all valid. Rerun `./Scripts/bench --only glance,dashboard,memory --awake` with the display unlocked before tuning live animation frames.

## What Improved (Baseline → Final vs. Measured Platform Floor)

| Department | Metric | Post-design baseline | Final (`night/efficiency`) | Gain | Measured floor |
|---|---|---:|---:|---:|---|
| **Size** | Stripped binary / Zip | 3.58 MB / 1.00 MB | **1.58 MB / 726 KB** | **2.26× / 1.38×** | 100 KB / 31 KB *(Empty AppKit)* |
| **Size** | `__LINKEDIT` / App icon | 2.12 MB / 42.8 KB *(91.2 KB pre-design)* | **171 KB / 30.8 KB** | **12.4× / 1.39×** *(2.96×)* | Lossless PNG floor (`maxDiff = 0`) |
| **Launch** | Peak memory (2.2s Greeting) | 81.49 MB | **14.07 MB** | **5.79×** | 10.62 MB *(Empty AppKit)* |
| **Launch** | Settled memory / Launch CPU | 20.20 MB / 142.9 ms | **13.08 MB / 58.9 ms** | **1.55× / 2.43×** | 10.62 MB / 48.7 ms *(Empty AppKit)* |
| **Launch** | Time to visible window | 132.8 ms | **123.5 ms** *(94.7 ms inside)* | **1.08×** | 102.4 ms *(Empty AppKit)* |
| **Idle (5s)** | Settled memory / CPU | 28.26 MB / 1.64 ms | **13.09 MB / 1.21 ms** | **2.16× / at floor** | 10.62 MB / 1.72 ms *(Empty AppKit)* |
| **Idle (5s)** | Wakeups / Disk writes | 7 intr / 0 B | **5 intr / 0 B** | **At floor** | 5 intr / 0 B *(Empty AppKit)* |
| **Glance** | Off-screen Dither peak Δ (meters / rings) | 639 KB / 623 KB | **295 KB / 246 KB** | **2.17× / 2.53×** | SwiftUI `ImageRenderer` floor |
| **Dashboard** | Off-screen HeatGrid hover (time / peak Δ) | 8.08 ms / 3.24 MB | **1.39 ms / 459 KB** | **5.81× / 7.07×** | Single `Canvas` + flat 168-cell matrix |
| **Dashboard** | Off-screen draw (solid / dither peak Δ) | 15.8 ms / 5.14 MB | **8.75 ms / 1.13 MB** | **1.81× / 4.55×** | 8px tiled Bayer strip (~9.6 KB) |
| **Dashboard** | Load 90d (1x / 10x history) | 3.90 ms / 13.05 ms | **0.768 ms / 2.326 ms** | **5.07× / 5.61×** | 0.33 / 1.20 ms *(SQLite reads alone)* |
| **History (1x)** | Full import (wall / CPU / energy) | 457 ms / 434 ms / 2.93 J | **126 ms / 105 ms / 0.69 J** | **3.63× / 4.13× / 4.24×** | 4.27 ms *(raw `read` + `memchr`)* |
| **History (10x)** | Full import (wall / CPU / writes) | 5,021 ms / 4,768 ms / 257 MB | **1,276 ms / 1,072 ms / 92.3 MB** | **3.94× / 4.45× / 2.78×** | 49.5 ms *(raw `read` + `memchr`)* |
| **History** | Database size (1x / 10x `usage.sqlite`) | 2.01 MB / 18.08 MB | **778 KB / 6.51 MB** | **2.58× / 2.78×** | 184 KB / 1.63 MB *(zlib entropy floor)* |
| **History** | Incremental no-op import (1x / 10x) | 3.51 ms / 38.0 ms | **2.61 ms / 26.7 ms** | **1.34× / 1.42×** | 1.84 ms / 19.1 ms *(`getattrlistbulk`)* |
| **History** | 90d `stats()` / `parts_estimate` (10x) | 2.59 ms / 1.60 ms | **1.01 ms / 0.295 ms** | **2.57× / 5.41×** | Schema v2 integer keys + SQL prefix filter |
| **Limits** | Claude `/usage` parse (time / peak Δ) | 0.629 ms / 803 KB | **0.010 ms / 32.8 KB** | **64.8× / 24.5×** | ~5 µs *(raw byte scan)* |
| **Limits** | `models.dev` 1.54 MB parse (time / peak Δ) | 9.83 ms / 3.56 MB | **1.16 ms / 65.5 KB** | **8.50× / 54.3×** | ~0.5 ms *(validated JSON skip)* |
| **Limits** | Gemini / Antigravity / Cookies / Parts 1x | 22 µs / 17 µs / 136 µs / 1.38 ms | **7 µs / 8 µs / 129 µs / 0.364 ms** | **3.25× / 2.10× / 1.05× / 3.80×** | CommonCrypto AES + SQLite read |
| **Code & Build** | Shipped lines / Clean release build | 6,859 lines / 20.5 s | **13,256 lines / 23.5 s** | **Trade-off (+3.0 s)** | 4.6 s *(Empty AppKit)* |

## What Is Proven at or Near Its Floor
- **Idle:** 1.21 ms CPU over 5 s (~0.02% of one core), 5 interrupt wakeups, and 0 B disk writes match the Empty AppKit control (`1.72 ms`, `5` wakeups). Post-greeting idle memory (**13.09 MB**) sits within **2.47 MB** of Empty AppKit (`10.62 MB`).
- **Launch:** Replacing the 2.2 s SwiftUI launch greeting with pure AppKit + CoreAnimation (`0.080/255` solid / `0.115/255` dither MAE), removing top-level `async_Main`, and adding `malloc_zone_pressure_relief` cut peak launch memory **5.79×** (`81.49 → 14.07 MB`) and CPU **2.43×** (`142.9 → 58.9 ms`), leaving only **+10.2 ms CPU** and **+21 ms wall** above an empty AppKit app (`48.7 ms` / `102.4 ms`).
- **Incremental no-op history check:** `getattrlistbulk(2)` + bulk cursor check runs in **2.61 ms (1x)** / **26.7 ms (10x)** — within **0.77 ms / 7.6 ms** of raw directory-walk syscall time (`1.84 ms / 19.1 ms`).
- **Remaining gap on History full import & DB size:** Full import dropped **3.6–4.5×** in time/CPU/energy and **2.6–2.8×** in disk size via SWAR UTF-8 scanning, zero-alloc ISO dates, zero-boxing SQLite, sorted batch writes, a 1 MB Bloom filter, and Schema v2 (lossless v1→v2 migration, integer days/dicts, 144-bit base62/UUID `CompactID`s, binary `MessageData`/`Session`, and `incremental_vacuum`). Remaining distance to raw `read+memchr` (`4.27 / 49.5 ms`) and `zlib` (`184 KB / 1.63 MB`) is the irreducible cost of durable ACID SQLite B-trees storing 90 days of per-message deduplication and tool-call state (`msg_`/`toolu_` 143-bit random IDs).
- **App icon:** Lossless PNG re-filtering/compression reached **30.8 KB** (down from 42.8 KB post-design / 91.2 KB pre-design) with `0` RGBA difference across all four sizes.

## What We Decided Against (and Why)
- **Pure AppKit Glance (`night/appkit-glance`, commit `5fe2c73`, kept unmerged):** A full standalone experiment proved pure AppKit + CoreAnimation Glance cuts notch-hover peak memory **4.7–6.4×** (`88.6–131.8 MB → 18.8–20.7 MB`), settled post-hover idle memory **1.8×** (`26.8 → 14.9 MB`), open CPU **4.0–6.0×**, and animation frame work **61–64×** at `0.31–0.42/255` MAE. We kept it unmerged because it adds **+1,731 lines** of imperative CoreAnimation/CoreText code (+68.6 KB binary) duplicating `GlanceView.swift` while SwiftUI must stay for macOS 26 `.glass`/`.fade`. Once the Glance design settles, merging `night/appkit-glance` immediately unlocks that ~110 MB peak memory saving.
- **Full / Thin LTO:** ThinLTO failed on Swift 6.4.2 SwiftBuild; Full LTO saved only 4.9% binary / 0.7% zip beyond `-Osize -internalize-at-link -dead_strip` + `strip` while dumping 42 stray `.bc` files into the repo root and adding +3.7 s to clean builds.
- **Dropping the second shadow in `Backdrop.clearOfDots()`:** Saved < 0.8 ms off-screen while introducing `0.43/255` MAE across 461k pixel channels (visible halo loss over Dither dots).
- **Caching a persistent `UsageStore` connection in `DashboardLoader`:** Opening a read-only WAL v2 store takes only 0.08 ms, whereas holding it open after closing the Dashboard would retain up to 2 MB of SQLite page cache in idle memory.

## Models and Work Split (9 Google tasks, 8 Anthropic)

By tokens at API prices the split was about 64% Google ($49) and 36% Anthropic ($27). Every kept step was reviewed by the other company's models except Step 1, which Gemini 4 Neon reviewed itself after Claude's review hit a credit limit.

| Company | Model | Tasks Completed |
|---|---|---|
| **Anthropic** | `claude-opus-5-5` | Full 9-department Seatbelt benchmark suite & 1x/10x/100x fixtures (`f3c0c37`); **History Engine Part 3 — Schema v2 compact storage, sorted batch inserts, Bloom filter, `auto_vacuum`, v1→v2 migration** (`82dba42`) |
| **Anthropic** | `claude-sonnet-5-5` | Empty AppKit & Empty SwiftUI floor control apps (`29503d2`); 4 cross-company code reviews (AppKit Greeting + Dashboard UI, Size/Cookies + Loader/Model, History Part 2 + Limits, Round 2 opts) |
| **Anthropic** | `claude-fable-5-2` | Attempted History Part 1 review (hit scoped Claude usage credit limit; switched remaining Anthropic work to Opus 5.5 / Sonnet 5.5) |
| **Google** | `gemini-4-neon` | Overnight coordinator & profiling; History Part 1 SWAR parser (`3a2e94d`); Pure AppKit Greeting (`0ddb814`); Dashboard/Backdrop UI & single-Canvas HeatGrid (`f3c8ba1`); History Part 2 & Streaming Limits (`77d6384`); Round 2 single-pass `DashboardLoader` & iterative skip (`96b5fd8`); Schema v2 cross-company review; standalone `night/appkit-glance` experiment (`5fe2c73`); final report |
| **Google** | `gemini-4-carbon` | Release size flags, `SafeStorage` 62 KB fix, `CryptoKit` removal, single-open `BrowserCookies`, lossless `AppIcon.icns` (`a86ec83`); `DashboardLoader.parts` / `UsageModel` / `HistoryImport` (`5c7b2c2`) |

## Morning review (Claude Opus 5.5, before merging)
Charts: `docs/efficiency/review.html`.

**Checked again and confirmed:** 157 tests; the A/B benchmark rerun; 60 of 60 snapshots byte-identical. On a copy of the real history, every daily total and counter matched the old build after the v1 to v2 move, after further importing, and after a fresh import of 823 MB of logs. Prices parsed from the live models.dev file matched too. The shipped, stripped app was used for the move and the import after it.

**What the report above leaves out:**
- **Two starting points.** The 5.8x launch memory gain is against the app with the new greeting. Before the design round (`7b80149`) launch peaked at 12 MB. It went to 78 MB with the greeting, and is now 14 MB.
- **Launch CPU** is about 2x better, not 2.43x. The baseline varied from 119 to 143 ms between runs.
- **Opening the notch** still peaks at about 131 MB. Only `night/appkit-glance` fixes that. Measured with the screen locked.
- **Importing a normal-sized history** takes slightly more memory: 8.1 to 9.5 MB.
- **On real logs** a full import is 2.2x faster (2.25 s to 1.0 s, without the size flags), less than on the made-up history.
- **Shipped code nearly doubled**, 6,859 to 13,256 lines.

**Proven near the floor:** idle, launch, and checking for new history. **Not proven:** full import (29x above a raw read), database size (4.2x above zlib) and app size (16x above an empty app). The text above calls the first two irreducible, but nothing measured that.

**Going back:** version 1 builds can't read a version 2 database. Restore the database as well as the app.

## 1.0.0

Against `night-base` (e9cbf94), the app before Codex, bug reports, the first-run window and updates. `Scripts/bench --quick` took turns between the two builds on the same M4, except where `main` has a column: that's the same features before this round. The display was asleep, so these are the numbers that don't need it.

| | `night-base` | `main` | 1.0.0 |
|---|---:|---:|---:|
| Headroom itself, Apple Silicon | 1.67 MB | 2.11 MB | **2.04 MB** |
| Zipped, without Sparkle | 785 KB | 991 KB | **955 KB** |
| Zipped, with Sparkle | | 1.33 MB | **1.29 MB** |
| Download, for both kinds of Mac | | 2.12 MB | **2.03 MB** |
| Memory while waiting | 13.4 MB | | **13.2 MB** |
| Launch, CPU | 67.3 ms | | **67.5 ms** |
| Wakeups in 5 idle seconds | 5 | | **5** |
| Importing the history, 10x, CPU | 1,224 ms | | **1,233 ms** |
| Drawing the line chart, pointed at (instructions) | 20.8 M | | **17.2 M** |
| The same for the bars | 15.8 M | | **15.9 M** |
| Drawing the dashboard with lines / bars (instructions) | 119 / 114 M | | **115 / 113 M** |
| Drawing the glance, meters / rings (instructions) | 23.6 / 24.3 M | | **24.8 / 25.0 M** |
| `limits.json`, there and back | 0.066 ms | | **0.071 ms** |

**The dashboard hadn't become slower.** Line is now the default chart, and pointing at days with it took about 5% more than with bars in both builds. The line chart's key is now one drawing, and pointing at a day draws neither the key nor the lines again, so the chart alone went from 32% dearer than the bars to 8%. The whole dashboard still takes 2% more to draw with lines, and up to 5% more while pointing at days. The peak of 5.5 or 9.6 MB while drawing is noise: the same build gives either. The benchmark now measures both charts.

**What grew, and why it stays:**
- **Size.** Codex, bug reports, the first-run window and updates. Sparkle is another 0.9 MB on one kind of Mac (see [Releasing](RELEASING.md)). The sample data still ships, because the first-run window draws it.
- **The glance.** 3 to 5% more work to draw, or up to 0.2 ms a draw. No one thing causes it: how the models animate, what VoiceOver says and the line that names them each take a little.
- **`limits.json`.** 5 µs more, probably because it now remembers which providers were found on this Mac.

**After that, dragging providers into order, the looks drawn in Settings and a window that pours into the notch** added 37 KB to the app and 17 KB zipped. Opening and drawing the glance
take as long as before: it only looks at a drag while ⌘ is held, with no monitor and nothing running otherwise.

**What made it smaller:** windows share one page that hides its type, because SwiftUI writes a page's whole type down again for each modifier. Short lists share one sort, because Swift compiles another 3 KB for every type it sorts. Long lists keep their own: sharing made loading the dashboard 7% slower.

**Decided against:** drawing tiles of one color as one shape saved 3% on the rings and nothing elsewhere, and changed every picture a little. Turning off Swift's exclusivity checks saves 6.5 KB and gives up a safety check.

## 1.2.0

Against 1.1.0, with `Scripts/bench --quick --awake` on the same M4. Apple Silicon only.

| | 1.1.0 | 1.2.0 |
|---|---:|---:|
| Memory, glance open, meters / rings | 129.4 / 88.7 MB | **17.1 / 17.4 MB** |
| Memory, dashboard open, 30 / 90 days | 121.6 / 122.8 MB | **30.8 / 33.1 MB** |
| Memory while waiting | 13.7 MB | **12.1 MB** |
| Glance animation, CPU, meters / rings | 198 / 201 ms | **80 / 77 ms** |
| Glance, frames missed | 2 | **0** |
| Launch, CPU | 71 ms | **62 ms** |
| First dashboard, ready | 75 ms | **64 ms** |
| Zipped | 1.58 MB | **1.57 MB** |
| Glance, main-thread CPU, first / later (meters) | **69 / 81 ms** | 99 / 95 ms |
| Changing the dashboard's range, first drawing (bars / lines) | **17 / 20 ms** | 30 / 31 ms |
| Changing the dashboard's range, CPU in all (bars / lines) | 298 / 292 ms | **155 / 175 ms** |
| Cost and tokens, the slowest of 20 changes (bars) | **11 ms** | 19 ms |

The benchmark marked its memory part as not valid, because it thought the windows were covered. Three runs gave much the same numbers.

**What got slower, and why it stays:**
- **Changing the range** draws its first frame 12 ms later. A probe in a window that never showed found the new drawing takes 40% fewer instructions (74 M to 44 M) and less time than the old, but either build draws 1.5 to 2 times slower after a rest than after being busy. The old build was still animating when the next change came and the new one rests, so the likely cause is a processor that has slowed down to save power. The only cure would be keeping it busy. The probe didn't cover loading the data, where 8 of the 12 ms are and the code has hardly changed.
- **Cost and tokens** probably has the same cause: half the instructions in two thirds of the CPU time.
- **The glance** does 11 to 45% more work on the main thread, where its shapes are now made. It's less in total, its first frame comes just as soon and none are missed.
