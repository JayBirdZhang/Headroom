# Headroom Overnight Efficiency Status

Updated: 2026-12-12 08:22 PST
Status: **COMPLETE — Ready for review and merge**

## Branch State
- Branch: `night/efficiency` (up to date with `main` `1c313eb`, not merged, not pushed)
- Final code commit: `82dba42` (followed by docs/report commit)
- Standalone experiment branch (not merged): `night/appkit-glance` (`5fe2c73`)
- Unit tests (`swift test`): **157 passed, 0 failed, 0 compiler warnings** (131 `UsageCoreTests` + 26 `HeadroomTests`)
- Result digest parity: **18 / 18** history, dashboard, and limits digests 100% identical to baseline (`b794b5f`)
- Visual pixel parity: **60 / 60** `--snapshot` PNGs bit-for-bit identical (`0` max channel diff) vs baseline; AppKit launch Greeting `0.080/255` MAE (solid) / `0.115/255` MAE (dither); lossless `AppIcon.icns` `0` max RGBA diff

## Summary of Kept Steps (All Cross-Company Reviewed)
1. `3a2e94d`: SWAR UTF-8 `JSONScanner`, zero-copy `ClaudeLogParser`, zero-alloc `parseISODate`, cached `DayKey`/`ModelName`/`StatKey`, reused `JSONLReader.Buffer`, buffered `AntigravityHistory` Proto
2. `0ddb814`: Pure AppKit + CoreAnimation 2.2s launch `Greeting` (eliminating eager SwiftUI launch load)
3. `f3c8ba1`: 8px horizontally-tiled Bayer `Dither` strip, single-`Canvas` `HeatGrid` + `Equatable` isolation, zero-alloc `ViewData` totals & cached `When` formatters, allocation-light `BarChart`/`RollingText`
4. `a86ec83`: Release `-Osize -internalize-at-link -dead_strip -exported_symbols_list /dev/null` + `strip`, flattened `SafeStorage` (69 KB → 756 B), replaced `CryptoKit` with `CommonCrypto`, single-open `BrowserCookies`, lossless `AppIcon.icns`
5. `5c7b2c2`: Shared `PricingService`, optimized `DashboardLoader.parts`, `UsageModel` coalescing & demo guard, off-MainActor `HistoryImport`, precomputed `GeminiAppAPI` query
6. `77d6384`: Zero-boxing SQLite + read-only open, `getattrlistbulk(2)` directory walker, `TokenBatch`/`StatBatch` + `INSERT OR IGNORE`, streaming `PriceTable`/`Claude`/`Antigravity`/`Gemini` parsers, SQL prefix filter in `parts`
7. `96b5fd8`: Single-pass `DashboardLoader.build` + zero-alloc ASCII `ModelFamily`, iterative `JSONScanner.skipValue`, zero-alloc `SafeStorage.decryptUTF8`, removed dead `AntigravityCLI.Report: Decodable`, synchronous `main.swift` + `malloc_zone_pressure_relief`
8. `82dba42`: History Schema v2 (`CompactCoding`, `HistorySchema`, `StringTable`, sorted batch inserts, 1 MB Bloom filter, `auto_vacuum = INCREMENTAL`, lossless v1→v2 migration)

## Deliverables Produced
- `docs/EFFICIENCY.md`
- `docs/efficiency/report.html` (self-contained, light & dark, previewed with `html_preview` and rendered inline with `html_render`)
- `docs/efficiency/final-ab.json`, `docs/efficiency/baseline.json`, `docs/efficiency/floors.json`, `docs/efficiency/log.json`, `docs/efficiency/models.json`
