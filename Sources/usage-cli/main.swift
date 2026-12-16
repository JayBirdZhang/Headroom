import Foundation
import UsageCore

// Developer tool: exercises UsageCore without the UI.
//   usage-cli limits [--provider=<id>]  fetch limits
//   usage-cli ingest [db]               ingest logs into a store
//   usage-cli usage [db]                print usage summaries
//   usage-cli stats [db]                print raw activity counters

let args = CommandLine.arguments.dropFirst()
let command = args.first ?? "limits"
let dbURL = args.dropFirst().first(where: { !$0.hasPrefix("--") }).map { URL(fileURLWithPath: $0) }
    ?? Paths.appSupport.appendingPathComponent("usage.sqlite")

func printWindows(_ s: ProviderSnapshot) {
    for w in s.windows {
        let runOut = if let reserve = w.reservePercent(asOf: s.fetchedAt) {
            "  lasts until reset" + (Format.reserve(reserve).map { ", \($0)" } ?? "")
        } else if let at = w.runOutTime(asOf: s.fetchedAt) {
            "  runs out in \(Format.countdown(to: at))"
        } else {
            ""
        }
        print(String(format: "  %-24@ %5.1f%% left  resets in %@%@",
                     w.title as NSString, w.remainingPercent, Format.countdown(to: w.resetsAt) as NSString, runOut as NSString))
    }
}

func printLimits() async {
    let only = args.first { $0.hasPrefix("--provider=") }.map { String($0.dropFirst(11)) }
    let optedIn = args.contains("--opted-in")
    // Gemini makes macOS ask for the browser's key, so it runs only when named.
    let providers: [any UsageProvider] = [
        ClaudeProvider(), CodexProvider(), AntigravityProvider(),
        CursorProvider(isOptedIn: { optedIn }), CopilotProvider(isOptedIn: { optedIn }), GrokProvider(),
    ] + (only == "gemini" ? [GeminiAppProvider()] : [])
    for provider in providers where only == nil || provider.id.rawValue == only {
        do {
            let s = try await provider.fetch()
            print("\(provider.id.displayName) \(s.plan ?? "") [source: \(s.source.rawValue)]")
            printWindows(s)
            if let e = s.extraUsage {
                print(String(format: "  extra usage: %.2f / %@ %@", e.used, e.limit.map { String(format: "%.2f", $0) } ?? "∞", e.currency))
            }
        } catch {
            print("\(provider.id.displayName) error: \(error.localizedDescription)")
        }
    }
}

func ingest() async throws {
    let store = try UsageStore(path: dbURL)
    let start = Date()
    let r = try await store.ingestAll { p in
        if p.filesDone % 5000 < 200 || p.filesDone == p.filesTotal {
            FileHandle.standardError.write("  \(p.filesDone)/\(p.filesTotal)\n".data(using: .utf8)!)
        }
    }
    print(String(format: "files=%d bytes=%.1fMB records=%d in %.1fs",
                 r.filesScanned, Double(r.bytesRead) / 1e6, r.recordsAdded, Date().timeIntervalSince(start)))
}

func usage() async throws {
    let store = try UsageStore(path: dbURL)
    let pricing = PricingService()
    let prices = await pricing.refreshIfNeeded()
    for days in [1, 7, 30] {
        var models: [String: (tokens: Int64, cost: Double?)] = [:]
        for row in try await store.daily(since: DayKey.daysAgo(days - 1)) {
            let sum = models["\(row.provider.rawValue) \(row.model)"] ?? (0, nil)
            let cost = prices.cost(row)
            models["\(row.provider.rawValue) \(row.model)"] = (
                sum.tokens + row.tokens.total, cost == nil ? sum.cost : (sum.cost ?? 0) + cost!)
        }
        print("\(days)d: \(Format.cost(models.values.reduce(0) { $0 + ($1.cost ?? 0) }))")
        for (name, sum) in models.sorted(by: { $0.value.tokens > $1.value.tokens }) {
            print("   \(name): \(Format.tokens(sum.tokens)) \(Format.cost(sum.cost))")
        }
    }
}

/// Raw activity counters per provider and key since a day (default: everything).
func stats() async throws {
    let store = try UsageStore(path: dbURL)
    let since = args.first { $0.hasPrefix("--since=") }.map { String($0.dropFirst(8)) } ?? "0000"
    var totals: [String: Int64] = [:]
    for row in try await store.stats(since: since) {
        let key = row.key.hasPrefix(StatKey.hourPrefix) ? "hour.*" : row.key.hasPrefix(StatKey.hourTokensPrefix) ? "tokens.hour.*" : row.key
        if StatKey.isMaximum(row.key) {
            totals["\(row.provider.rawValue) \(key)"] = max(totals["\(row.provider.rawValue) \(key)"] ?? 0, row.value)
        } else {
            totals["\(row.provider.rawValue) \(key)", default: 0] += row.value
        }
    }
    for (k, v) in totals.sorted(by: { $0.key < $1.key }) { print("\(k) = \(v)") }
}

switch command {
case "limits": await printLimits()
case "ingest": try await ingest()
case "usage": try await usage()
case "stats": try await stats()
default: print("usage: usage-cli [limits [--provider=<id>] [--opted-in]|ingest|usage|stats] [db-path]")
}
