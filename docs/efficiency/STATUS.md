# Headroom Overnight Efficiency Status

Updated: 2026-12-12 03:13 PST

## Done
- Merged design round from `main` (`7119c37`: `Greeting.swift`, 4 backgrounds, updated `AppIcon.icns`, `GlassShot.swift`).
- Built and verified platform floor control apps (`Scripts/bench_controls/empty-appkit`, `Scripts/bench_controls/empty-swiftui`, `Scripts/bench-floors`) and saved `docs/efficiency/floors.json`.
- Built and calibrated full 9-department Seatbelt-sandboxed benchmark suite (`Scripts/bench`, `Sources/Headroom/BenchDriver.swift` under `#if HEADROOM_BENCH`, 1x/10x/100x synthetic fixtures).
- Recorded and archived full baseline (`docs/efficiency/baseline.json` + `.build/bench/artifacts/baseline`).
- Completed & reviewed (ready to integrate with review fixes & A/B benchmark):
  - History Engine Part 1 (`27a7c295`): SWAR UTF-8 `JSONScanner`, `ClaudeLogParser`, `parseISODate`, `DayKey`/`StatKey`/`ModelName`, `JSONLReader` buffer reuse, `AntigravityHistory` Proto.
  - Pure AppKit/CoreAnimation launch `Greeting` (`027d1ed`): eliminates eager SwiftUI launch load (~81.6 MB -> ~13.5 MB peak, 0.08/255 MAE).
  - Dashboard/Backdrop UI (`5bb5d1e9`): 8px tiled `Dither` strip, single-Canvas `HeatGrid`, `ViewData` scalar totals & cached formatters, `BarChart`/`RollingText` (0.000/255 MAE).

## In Progress
- Integrating History Engine Part 1 (`27a7c295`) + fixing all 4 blocking review findings and running A/B benchmark.
- **Gemini 4 Carbon**: Binary size / build flags / `SafeStorage` 62 KB fix / `CryptoKit` removal / `BrowserCookies` single-open / lossless `AppIcon.icns` + `DashboardLoader`/`UsageModel` optimizations.
- **Claude Sonnet 5.5**: Cross-company review of AppKit Greeting (`027d1ed`) and Dashboard/Backdrop (`5bb5d1e9`).

## Next
- History Engine Part 2: SQLite batching (`daily_usage`, `daily_long_context`, `daily_stat` aggregated in memory per batch), direct zero-boxing SQLite statements, `getattrlistbulk` directory walk + single-query bulk cursor load, fast binary/manual `MessageStats` & `Session` codec -> target 10x–50x full import speedup & 2x–5x incremental speedup!
- History Engine Part 3 (DB Size): Schema v2 compact storage (integer day/model IDs, compact binary `claude_message.stats` & `file_cursor.state`, binary UUIDs in `claude_event`, `auto_vacuum = INCREMENTAL`, seamless v1 -> v2 migration with full tests) -> target 5x–10x smaller `usage.sqlite`!
- Limits Engine: streaming `JSONScanner` for 1.54 MB `PriceTable.parse` (target 20x–50x faster, 20x less peak memory!), fast `ClaudeUsageAPI` & `AntigravityCLI` & `GeminiAppAPI` parsing!
- Integrate & A/B-benchmark AppKit Greeting (`027d1ed`), Dashboard/Backdrop (`5bb5d1e9`), Size/Icon/Build Script, and `DashboardLoader`/`UsageModel`.
- Optional `night/appkit-glance` experiment branch if warranted to measure pure-AppKit Glance vs SwiftUI Glance memory/latency trade-off.
- Final full A/B verification (1x, 10x, 100x history + all 9 departments + snapshot pixel diff), `docs/EFFICIENCY.md`, `docs/efficiency/report.html` (`html_preview` + `html_render`), and send summary to coordinator thread.
