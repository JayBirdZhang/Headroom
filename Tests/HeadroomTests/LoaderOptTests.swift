import Foundation
import Observation
import Testing
@testable import Headroom
@testable import UsageCore

private func calendar(_ zone: String) -> Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: zone)!
    return cal
}

/// The stats, plus hours for models that have none. Claude's advisor calls are saved with tokens but
/// without a time, so they're spread over the hours that provider was busy that day.
func withEveryHour(_ stats: [DailyStat], usage: [DailyUsage]) -> [DailyStat] {
    struct Day: Hashable { var day: String, provider: ProviderID }
    var busy: [Day: [String: Double]] = [:], known: [Day: Set<String>] = [:]
    for stat in stats where stat.value > 0 && stat.key.hasPrefix(StatKey.hourTokensPrefix) {
        let day = Day(day: stat.day, provider: stat.provider)
        busy[day, default: [:]][stat.key, default: 0] += Double(stat.value)
        known[day, default: []].insert(stat.model)
    }
    return stats + usage.flatMap { row -> [DailyStat] in
        let day = Day(day: row.day, provider: row.provider)
        guard !row.tokens.isZero, let hours = busy[day], known[day]?.contains(row.model) == false else { return [] }
        let total = hours.values.reduce(0, +)
        return hours.map { DailyStat(day: row.day, provider: row.provider, model: row.model, key: $0, value: Int64((Double(row.tokens.total) * $1 / total).rounded())) }
    }
}

/// Reference implementation of the original unoptimized `DashboardLoader.build` for exact parity testing.
private func referenceBuild(
    usage: [DailyUsage], stats: [DailyStat], prices: PriceTable, range: DashboardRange,
    now: Date, calendar: Calendar
) -> DashboardData {
    let today = calendar.startOfDay(for: now)
    var data = DashboardData(range: range, days: (0..<range.rawValue).compactMap { i in
        calendar.date(byAdding: .day, value: i - range.rawValue + 1, to: today).map {
            DashboardData.Day(date: $0, weekday: (calendar.component(.weekday, from: $0) + 5) % 7)
        }
    })
    let index = Dictionary(uniqueKeysWithValues: data.days.enumerated().map { (DayKey.string(for: $1.date, calendar: calendar), $0) })

    for row in usage {
        guard let i = index[row.day], !row.tokens.isZero else { continue }
        let cost = prices.cost(row)
        if cost == nil { data.hasUnpriced = true }
        data.days[i].models[ModelFamily(model: row.model), default: Activity()] += Activity(cost: cost ?? 0, tokens: Double(row.tokens.total))
    }
    for stat in withEveryHour(stats, usage: usage) {
        guard let i = index[stat.day] else { continue }
        var add = Activity()
        if stat.key.hasPrefix(StatKey.hourTokensPrefix) {
            guard let hour = Int(stat.key.dropFirst(StatKey.hourTokensPrefix.count)), (0..<24).contains(hour) else { continue }
            add.hours[hour] = Double(stat.value)
        } else if stat.key.hasPrefix(StatKey.toolPrefix) {
            add.toolCalls = Int(stat.value)
        } else if stat.key == StatKey.agentMillis {
            add.agentSeconds = Double(stat.value) / 1000
        } else if stat.key == StatKey.linesAdded {
            add.linesAdded = Int(stat.value)
        } else if stat.key == StatKey.linesRemoved {
            add.linesRemoved = Int(stat.value)
        } else {
            continue
        }
        data.days[i].models[ModelFamily(model: stat.model), default: Activity()] += add
    }
    return data
}

private let optTestPrices = PriceTable(prices: [
    .claude: [
        "claude-opus-5-5": ModelPrice(input: 5, output: 25),
        "claude-opus-4-6": ModelPrice(input: 15, output: 75),
        "claude-sonnet-5-5": ModelPrice(input: 3, output: 15),
        "claude-fable-5-2": ModelPrice(input: 1, output: 5),
    ],
    .antigravity: [
        "gemini-4-neon": ModelPrice(input: 2, output: 8),
        "gemini-4-carbon": ModelPrice(input: 1, output: 4),
        "claude-opus-5-5": ModelPrice(input: 5, output: 25),
    ],
], fetchedAt: nil)

@Test func geminiAppAPIRequestURLAndPercentEncodedQueryAreExact() {
    let signature = "2/5lDNmBrHIZkSoin7wYb4bP/STTnKMgWgTsrorauoKeg="
    let variables = #"{"g1Request":{"entrypoints":["GEMINI_USAGE_SETTINGS_UPGRADE_BANNER"]},"workspaceRequest":{"recommendationsForSurfaceRequests":[]},"includeUsageLimits":true}"#
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    let expectedQuery = "query_signature=\(signature.addingPercentEncoding(withAllowedCharacters: allowed)!)&variables=\(variables.addingPercentEncoding(withAllowedCharacters: allowed)!)"

    for account in [0, 1, 2, 7] {
        var expectedParts = URLComponents(
            string: "https://gemini.google.com" + (account == 0 ? "" : "/u/\(account)")
                + "/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery")!
        expectedParts.percentEncodedQuery = expectedQuery

        let req = GeminiAppAPI.request(cookieHeader: "__Secure-1PSID=tok-\(account); SID=s", account: account)
        #expect(req.url?.absoluteString == expectedParts.url?.absoluteString)
        #expect(req.url?.query(percentEncoded: true) == expectedQuery)
        #expect(req.value(forHTTPHeaderField: "Cookie") == "__Secure-1PSID=tok-\(account); SID=s")
        #expect(req.value(forHTTPHeaderField: "Referer") == "https://gemini.google.com/usage")
        #expect(req.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(req.timeoutInterval == 15)
    }
}

@Test func dashboardLoaderBuildMatchesReferenceInPlaceAndRejectsInvalidHourKeys() {
    let now = parseISODate("2026-12-11T18:30:00Z")!
    let cal = calendar("GMT")

    let usage = [
        // Two distinct models in the same `.opus` family on the same day accumulate in place.
        DailyUsage(day: "2026-12-11", provider: .claude, model: "claude-opus-5-5", tokens: TokenCounts(input: 1_200_000, output: 300_000)),
        DailyUsage(day: "2026-12-11", provider: .claude, model: "claude-opus-4-6", tokens: TokenCounts(input: 400_000, output: 100_000)),
        // Advisor model with tokens and zero hourly stats of its own -> spread via withEveryHour.
        DailyUsage(day: "2026-12-11", provider: .claude, model: "claude-fable-5-2", tokens: TokenCounts(input: 800_000, output: 200_000)),
        DailyUsage(day: "2026-12-10", provider: .antigravity, model: "gemini-4-neon", tokens: TokenCounts(input: 2_000_000)),
        DailyUsage(day: "2026-12-09", provider: .claude, model: "unknown-experimental", tokens: TokenCounts(input: 500_000)),
        DailyUsage(day: "2026-12-08", provider: .claude, model: "claude-sonnet-5-5", tokens: TokenCounts()),
    ]
    let stats = [
        DailyStat(day: "2026-12-11", provider: .claude, model: "claude-opus-5-5", key: StatKey.hourTokens(0), value: 250),
        DailyStat(day: "2026-12-11", provider: .claude, model: "claude-opus-5-5", key: StatKey.hourTokens(9), value: 750),
        DailyStat(day: "2026-12-11", provider: .claude, model: "claude-opus-4-6", key: StatKey.hourTokens(23), value: 500),
        DailyStat(day: "2026-12-11", provider: .claude, model: "claude-opus-5-5", key: "tokens.hour.5", value: 125),
        DailyStat(day: "2026-12-11", provider: .claude, model: "claude-opus-5-5", key: StatKey.tool("Bash"), value: 7),
        DailyStat(day: "2026-12-11", provider: .claude, model: "claude-opus-4-6", key: StatKey.tool("Edit"), value: 4),
        DailyStat(day: "2026-12-11", provider: .claude, model: "claude-opus-5-5", key: StatKey.agentMillis, value: 45_500),
        DailyStat(day: "2026-12-11", provider: .claude, model: "claude-opus-5-5", key: StatKey.linesAdded, value: 120),
        DailyStat(day: "2026-12-11", provider: .claude, model: "claude-opus-4-6", key: StatKey.linesRemoved, value: 35),
        // Ignored and out-of-bounds keys must NOT insert empty model families on days without usage.
        DailyStat(day: "2026-12-07", provider: .claude, model: "claude-sonnet-5-5", key: StatKey.prompts, value: 10),
        DailyStat(day: "2026-12-07", provider: .claude, model: "claude-sonnet-5-5", key: StatKey.responses, value: 10),
        DailyStat(day: "2026-12-07", provider: .claude, model: "claude-sonnet-5-5", key: "tokens.hour.24", value: 999),
        DailyStat(day: "2026-12-07", provider: .claude, model: "claude-sonnet-5-5", key: "tokens.hour.-1", value: 999),
        DailyStat(day: "2026-12-07", provider: .claude, model: "claude-sonnet-5-5", key: "tokens.hour.ab", value: 999),
        DailyStat(day: "2026-12-07", provider: .claude, model: "claude-sonnet-5-5", key: "tokens.hour.", value: 999),
    ]

    for range in DashboardRange.allCases {
        let actual = DashboardLoader.build(usage: usage, stats: stats, prices: optTestPrices, range: range, now: now, calendar: cal)
        let expected = referenceBuild(usage: usage, stats: stats, prices: optTestPrices, range: range, now: now, calendar: cal)
        #expect(actual == expected)
    }
    let week = DashboardLoader.build(usage: usage, stats: stats, prices: optTestPrices, range: .week, now: now, calendar: cal)
    // 2026-12-07 had only ignored/invalid stat keys, so its models dictionary stays empty.
    #expect(week.days[2].models.isEmpty)
}

@MainActor
@Test func usageModelSkipsRedundantGaugeInvalidation() {
    let now = parseISODate("2026-12-12T12:00:00Z")!
    let initial = Snapshot.sampleGauges(now)
    let model = UsageModel(showing: initial)

    final class Counter: @unchecked Sendable { var count = 0 }
    let tracker = Counter()
    withObservationTracking {
        _ = model.gauges
    } onChange: {
        tracker.count += 1
    }

    // Setting an identical [Gauge] array must NOT fire @Observable invalidation.
    model.setGauges(initial)
    #expect(tracker.count == 0)

    // Mutating a gauge DOES fire @Observable invalidation once.
    var updated = initial
    updated[0].fiveHour.used = 0.99
    model.setGauges(updated)
    #expect(tracker.count == 1)
}

@Test func historyImportSpawnsOffMainActorAndReportsProgress() async {
    @MainActor final class Box {
        var values: [Double] = []
    }
    let box = await MainActor.run { Box() }

    let ok = await HistoryImport.run(
        executable: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "printf '1/4\\n'; sleep 0.05; printf '4/4\\n'"]
    ) { fraction in
        box.values.append(fraction)
    }
    #expect(ok)
    // Allow any queued @MainActor progress Tasks to drain.
    await Task.yield()
    try? await Task.sleep(for: .milliseconds(30))
    let recorded = await MainActor.run { box.values }
    #expect(!recorded.isEmpty)
    #expect(recorded.allSatisfy { (0...1).contains($0) })
    #expect(recorded.last == 1.0)

    let failed = await HistoryImport.run(
        executable: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "exit 1"]
    ) { _ in }
    #expect(!failed)

    let missing = await HistoryImport.run(executable: nil) { _ in }
    #expect(!missing)
}

@Test func modelFamilyASCIIFastPathMatchesReferencePrecedenceAndUnicode() {
    let samples: [(String, ModelFamily)] = [
        ("claude-opus-4-6", .opus),
        ("CLAUDE-SONNET-5-5", .sonnet),
        ("claude-fable-5-2", .fable),
        ("gemini-4-neon", .neon),
        ("gemini-4-carbon", .carbon),
        ("gpt-5.3-codex", .gpt),
        ("GPT-5.4", .gpt),
        ("codex-mini-latest", .gpt),
        ("o3", .gpt),
        ("o3-mini", .gpt),
        ("o4-mini", .gpt),
        ("o1-pro", .gpt),
        ("foo3", .other),
        ("claude-haiku-5-5", .other),
        ("carbon-neon-fable-sonnet-opus", .opus),
        ("carbon-neon-fable-sonnet", .sonnet),
        ("carbon-neon-fable", .fable),
        ("carbon-neon", .neon),
        ("gpt-carbon", .carbon),
        ("op", .other),
        ("", .other),
        ("claudé-OPUS", .opus),
        ("claudé-carbon", .carbon),
        ("claudé-gpt", .gpt),
        ("claudé-unknown", .other),
    ]
    for (name, expected) in samples {
        #expect(ModelFamily(model: name) == expected, "Mismatch for \(name)")
    }
}
