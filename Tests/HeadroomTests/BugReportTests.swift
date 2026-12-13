import Foundation
import Testing
@testable import UsageCore
@testable import Headroom

private func queryItems(of url: URL) -> [(String, String)] {
    guard let query = url.query else { return [] }
    return query.split(separator: "&").map { pair in
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let key = String(parts[0])
        let value = parts.count > 1 ? String(parts[1]).removingPercentEncoding ?? "" : ""
        return (key, value)
    }
}

@MainActor @Test func reportNeverIncludesForbiddenFieldsFromToxicFixtures() throws {
    let now = parseISODate("2026-12-13T08:00:00Z")!
    let redactor = BugReport.Redactor(home: "/Users/alice", userNames: ["Alice Smith", "alice"])

    let secretEmail = "secret.person@private-corp.example"
    let leakedEmail = "leaked.user@secret.io"
    let secretToken = "sk-ant-oat01-AbCdEf1234567890GhIjKlMnOpQrStUv"
    let secretJWT = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJhY2N0XzEyMzQ1In0.signature1234567890"
    let secretCookie = "__Secure-1PSID=g.a000twiABC123DEF456GHI789JKL012"
    let secretUUID = "550e8400-e29b-41d4-a716-446655440000"
    let secretProject = "top-secret-project"
    let secretHomePath = "/Users/alice/Projects/\(secretProject)/auth.json"
    let secretTildePath = "~/Library/Application Support/Headroom/gemini-session.json"
    let secretFileURL = "file:///Users/alice/.codex/auth.json"

    var cache = LimitCache()
    cache.usesGemini = true
    cache.geminiEmail = secretEmail
    cache.geminiAccount = GeminiAppProvider.Account(profile: "WorkProfile-Alice", index: 2)
    cache.snapshots[.claude] = ProviderSnapshot(
        provider: .claude,
        plan: "Max 20x",
        windows: [
            LimitWindow(id: "session", title: "5-hour", usedPercent: 87.5, resetsAt: now + 3600, durationSeconds: 5 * 3600),
            LimitWindow(id: "weekly", title: "Weekly", usedPercent: 64.2, resetsAt: now + 86400, durationSeconds: 7 * 86400),
        ],
        extraUsage: ExtraUsageSpend(used: 142.50, limit: 500, currency: "USD"),
        fetchedAt: now - 300)
    cache.snapshots[.codex] = ProviderSnapshot(
        provider: .codex,
        plan: "Enterprise",
        windows: [LimitWindow(id: "weekly", title: "Weekly", usedPercent: 63.2, resetsAt: now + 86400, durationSeconds: 7 * 86400)],
        fetchedAt: now - 7200)
    cache.snapshots[.gemini] = ProviderSnapshot(
        provider: .gemini,
        plan: "AI Ultra",
        windows: [LimitWindow(id: "session", title: "5-hour", usedPercent: 44.4, resetsAt: now + 3600, durationSeconds: 5 * 3600)],
        source: .browser,
        fetchedAt: now - 600)
    // Antigravity is hidden, so it should not appear at all.
    cache.snapshots[.antigravity] = ProviderSnapshot(
        provider: .antigravity,
        plan: "Pro",
        windows: [LimitWindow(id: "session", title: "5-hour", usedPercent: 19.9, resetsAt: now + 3600, durationSeconds: 5 * 3600)],
        source: .cliProcess,
        fetchedAt: now - 120)

    // Inject hostile detail containing every kind of forbidden string as a second-line redactor test.
    cache.problems[.codex] = ReadingProblem(
        .badFormat,
        detail: "for \(leakedEmail) at \(secretHomePath) \(secretTildePath) \(secretFileURL) token \(secretToken) jwt \(secretJWT) \(secretCookie) id \(secretUUID) by Alice Smith")

    let report = BugReport.make(
        cache: cache,
        hidden: ["antigravity"],
        shown: [],
        order: ["claude", "codex", "gemini", "antigravity"],
        layout: .rings,
        chart: .line,
        now: now,
        appVersion: "1.0 (1)",
        macOSVersion: "15.4 (24E248)",
        macModel: "Mac16,1 (Apple M4)",
        redactor: redactor)

    // Also test building from UsageModel directly without mutating Preferences.shared.
    let suite = UserDefaults(suiteName: "BugReportTests-\(UUID().uuidString)")!
    let prefs = Preferences(store: suite)
    prefs.isTemporary = true
    prefs.layout = .rings
    prefs.chart = .line
    var modelCache = cache
    modelCache.snapshots[.antigravity] = nil
    let model = UsageModel(limits: modelCache, makeProviders: { _, _ in [] })
    let fromModel = BugReport.make(model: model, preferences: prefs, now: now, redactor: redactor)
    #expect(fromModel.providers == report.providers)

    let issue = report.issueURL(redactor: redactor)
    let form = report.formURL(redactor: redactor)

    let allText = [
        report.appVersion,
        report.macOSVersion,
        report.macModel,
        report.providers,
        issue.absoluteString,
        form.absoluteString,
        queryItems(of: issue).map(\.1).joined(separator: "\n"),
        queryItems(of: form).map(\.1).joined(separator: "\n"),
    ].joined(separator: "\n")

    let forbidden = [
        secretEmail, leakedEmail, "private-corp", "secret.io",
        "WorkProfile", "Alice", "alice",
        secretToken, "sk-ant", "GhIjKlMnOpQrStUv",
        secretJWT, "eyJhbGciOi", "signature1234567890",
        secretCookie, "__Secure-1PSID", "g.a000twi",
        secretUUID, "550e8400",
        secretProject, "/Users/", "gemini-session.json", "auth.json", "file://",
        "87.5", "64.2", "63.2", "44.4", "19.9",
        "142.50", "500", "USD",
        "Max 20x", "Enterprise", "AI Ultra",
        "entry.1938052329",
    ]
    for item in forbidden {
        #expect(!allText.contains(item), "Bug report leaked forbidden text: \(item)")
    }

    // Safe summary fields are present, and hidden provider is omitted.
    #expect(report.providers.contains("Claude: ok"))
    #expect(report.providers.contains("Codex (Beta): badFormat"))
    #expect(report.providers.contains("last read 2h ago"))
    #expect(report.providers.contains("Gemini: ok"))
    #expect(!report.providers.contains("Antigravity"))
    #expect(report.providers.contains("Glance: rings, Chart: line"))
}

@Test func redactorStripsSecretsWhilePreservingSafeDiagnostics() {
    let redactor = BugReport.Redactor(home: "/Users/jordan", userNames: ["Jordan Lee", "jordan", "Claude", "Mac"])

    let safe = """
        0.1.0 (1)
        15.4.1 (24E248)
        Mac16,1 (Apple M4)
        Claude: ok
        Codex (Beta): badFormat (missing rate_limit), last read 2h ago
        Antigravity: offline (notConnectedToInternet), never read
        Gemini (browser): unavailable (HTTP 503), last read 15m ago
        About ~50% through the week
        Glance: meters, Chart: bars
        """
    #expect(redactor(safe) == safe)

    let noisy = """
        Email: dev+tag@example.co.uk
        Home: /Users/jordan/Library/Application Support/Headroom/gemini-session.json and /Users/other/secret.txt
        Tilde: ~/Documents/My Secret Project/notes.md
        File: file:///Users/jordan/.claude/.credentials.json
        Auth: Authorization: Bearer abcdef1234567890xyz
        BareBearer: Bearer 9876543210abcdef_secret
        Cookie: Cookie: session=xyz123; other=abc
        GoogleCookie: __Secure-1PSIDTS=sidts-CjEB5H03P1234567890abcdef
        Hex: 0123456789abcdef0123456789abcdef
        Opaque: g.a000twiABC123DEF456GHI789JKL012
        UUID: 123e4567-e89b-12d3-a456-426614174000
        Person: Jordan Lee (jordan)
        """
    let cleaned = redactor(noisy)
    for secret in [
        "dev+tag@example.co.uk", "jordan", "Jordan Lee", "gemini-session.json",
        "secret.txt", "My Secret Project", ".credentials.json", "abcdef1234567890xyz",
        "9876543210abcdef_secret", "session=xyz123", "sidts-CjEB5H03P1234567890abcdef",
        "0123456789abcdef0123456789abcdef", "g.a000twiABC123DEF456GHI789JKL012",
        "123e4567-e89b-12d3-a456-426614174000",
    ] {
        #expect(!cleaned.contains(secret), "Redactor missed: \(secret)\nCleaned:\n\(cleaned)")
    }
    #expect(cleaned.contains("<email>"))
    #expect(cleaned.contains("~/…"))
    #expect(cleaned.contains("<path>"))
    #expect(cleaned.contains("<redacted>"))
    #expect(cleaned.contains("<user>"))
}

@Test func bothLinksEncodeSpecialCharactersAndMatchFieldIDs() throws {
    let redactor = BugReport.Redactor(home: "/Users/nobody", userNames: [])
    let report = BugReport(
        whatHappened: "A & B + C #1 = 100%? 🐛\r\nSecond line 🔥",
        appVersion: "1.0 (42)",
        macOSVersion: "15.4 (24E248)",
        macModel: "Mac16,1 (Apple M4)",
        providers: "Claude: ok\nCodex (Beta): unavailable (HTTP 503), last read 30m ago\nGlance: meters, Chart: bars")

    // GitHub issue link
    let issue = report.issueURL(redactor: redactor)
    #expect(issue.absoluteString.hasPrefix("https://github.com/JayBirdZhang/Headroom/issues/new?"))
    let rawIssueQuery = try #require(issue.query)
    #expect(!rawIssueQuery.contains("+"))
    #expect(!rawIssueQuery.contains("#"))
    #expect(rawIssueQuery.contains("%26")) // &
    #expect(rawIssueQuery.contains("%2B")) // +
    #expect(rawIssueQuery.contains("%23")) // #
    #expect(rawIssueQuery.contains("%0A")) // \n
    #expect(!rawIssueQuery.contains("%0D")) // \r normalized away
    let issueMap = Dictionary(uniqueKeysWithValues: queryItems(of: issue))
    #expect(issueMap["template"] == "bug.yml")
    #expect(issueMap["what"] == "A & B + C #1 = 100%? 🐛\nSecond line 🔥")
    #expect(issueMap["version"] == "1.0 (42)")
    #expect(issueMap["macos"] == "15.4 (24E248)")
    #expect(issueMap["mac"] == "Mac16,1 (Apple M4)")
    #expect(issueMap["providers"] == report.providers)

    // Google Form link
    let form = report.formURL(redactor: redactor)
    #expect(form.absoluteString.hasPrefix(BugReport.Form.url + "?usp=pp_url&"))
    let rawFormQuery = try #require(form.query)
    #expect(!rawFormQuery.contains("+"))
    #expect(!rawFormQuery.contains("#"))
    #expect(rawFormQuery.contains("%26"))
    #expect(rawFormQuery.contains("%2B"))
    #expect(rawFormQuery.contains("%23"))
    #expect(rawFormQuery.contains("%0A"))
    let formMap = Dictionary(uniqueKeysWithValues: queryItems(of: form))
    #expect(formMap["usp"] == "pp_url")
    #expect(formMap["entry.1758332674"] == "A & B + C #1 = 100%? 🐛\nSecond line 🔥")
    #expect(formMap["entry.828615140"] == "1.0 (42)")
    #expect(formMap["entry.66267690"] == "15.4 (24E248)")
    #expect(formMap["entry.1164944663"] == "Mac16,1 (Apple M4)")
    #expect(formMap["entry.1330746366"] == report.providers)
    #expect(formMap["entry.1938052329"] == nil)

    // Empty optional/cleared fields are omitted cleanly.
    let minimal = BugReport(whatHappened: "   \n ", appVersion: "1.0 (1)", macOSVersion: "", macModel: "", providers: "")
    let minIssue = Dictionary(uniqueKeysWithValues: queryItems(of: minimal.issueURL(redactor: redactor)))
    #expect(minIssue == ["template": "bug.yml", "version": "1.0 (1)"])
    let minForm = Dictionary(uniqueKeysWithValues: queryItems(of: minimal.formURL(redactor: redactor)))
    #expect(minForm == ["usp": "pp_url", "entry.828615140": "1.0 (1)"])
}

@Test func longReportsAreTrimmedToFitBothLimits() throws {
    let redactor = BugReport.Redactor(home: "/Users/nobody", userNames: [])
    let longWhat = String(repeating: "Glance froze after waking from sleep & hovering 🐛\n", count: 250)
    let longProviders = String(repeating: "Codex (Beta): badFormat (unexpected JSON), last read 2h ago\n", count: 250)
    let report = BugReport(
        whatHappened: longWhat,
        appVersion: "1.0 (1)",
        macOSVersion: "15.4 (24E248)",
        macModel: "Mac16,1 (Apple M4)",
        providers: longProviders)

    let issue = report.issueURL(redactor: redactor)
    #expect(BugReport.githubCost(issue.absoluteString) <= BugReport.issueLimit)
    #expect(issue.absoluteString.count <= BugReport.issueLimit)
    let issueMap = Dictionary(uniqueKeysWithValues: queryItems(of: issue))
    #expect(issueMap["template"] == "bug.yml")
    #expect(issueMap["version"] == "1.0 (1)")
    #expect(issueMap["macos"] == "15.4 (24E248)")
    #expect(issueMap["mac"] == "Mac16,1 (Apple M4)")
    #expect(issueMap["what"]?.hasSuffix("…") == true || issueMap["providers"]?.hasSuffix("…") == true)

    let form = report.formURL(redactor: redactor)
    #expect(form.absoluteString.count <= BugReport.formLimit)
    let formMap = Dictionary(uniqueKeysWithValues: queryItems(of: form))
    #expect(formMap["usp"] == "pp_url")
    #expect(formMap["entry.828615140"] == "1.0 (1)")
    #expect(formMap["entry.66267690"] == "15.4 (24E248)")
    #expect(formMap["entry.1164944663"] == "Mac16,1 (Apple M4)")
    #expect(formMap["entry.1758332674"]?.hasSuffix("…") == true || formMap["entry.1330746366"]?.hasSuffix("…") == true)
}

@Test func everyReadingProblemReasonReadsWellInBugReport() {
    let now = parseISODate("2026-12-13T08:00:00Z")!
    let redactor = BugReport.Redactor(home: "/Users/nobody", userNames: [])
    let allReasons: [(ReadingProblem.Reason, String, Bool)] = [
        (.signedOut, "login expired", false),
        (.notInstalled, "CLI not found", false),
        (.offline, "notConnectedToInternet", false),
        (.rateLimited, "HTTP 429", false),
        (.badFormat, "missing rate_limit", true),
        (.apiKeyOnly, "API key only", false),
        (.unavailable, "HTTP 503", true),
    ]

    for (reason, detail, expectReportable) in allReasons {
        let withDetail = ReadingProblem(reason, detail: detail)
        #expect(withDetail.bugReportSummary == "\(reason.rawValue) (\(detail))")
        #expect(withDetail.canReport == expectReportable)

        let plain = ReadingProblem(reason)
        #expect(plain.bugReportSummary == reason.rawValue)
        #expect(plain.canReport == expectReportable)

        let staleReport = BugReport.make(
            providers: [.init(name: "Codex", isBeta: true, problem: withDetail, fetchedAt: now - 3 * 3600)],
            layout: .meters, chart: .bars, now: now,
            appVersion: "1.0 (1)", macOSVersion: "15.4", macModel: "Mac16,1", redactor: redactor)
        #expect(staleReport.providers == "Codex (Beta): \(reason.rawValue) (\(detail)), last read 3h ago\nGlance: meters, Chart: bars")

        let neverRead = BugReport.make(
            providers: [.init(name: "Claude", problem: plain, fetchedAt: nil)],
            layout: .rings, chart: .line, now: now,
            appVersion: "1.0 (1)", macOSVersion: "15.4", macModel: "Mac16,1", redactor: redactor)
        #expect(neverRead.providers == "Claude: \(reason.rawValue), never read\nGlance: rings, Chart: line")
    }

    // Empty providers and diagnostics formatting.
    let none = BugReport.make(
        providers: [], layout: .meters, chart: .bars, now: now,
        appVersion: BugReport.Diagnostics.appVersion(info: ["CFBundleShortVersionString": "1.2", "CFBundleVersion": "7"]),
        macOSVersion: BugReport.Diagnostics.macOSVersion(version: .init(majorVersion: 15, minorVersion: 4, patchVersion: 0), build: "24E248"),
        macModel: BugReport.Diagnostics.macModel(model: "Mac16,1", chip: "Apple M4"),
        redactor: redactor)
    #expect(none.appVersion == "1.2 (7)")
    #expect(none.macOSVersion == "15.4 (24E248)")
    #expect(none.macModel == "Mac16,1 (Apple M4)")
    #expect(none.providers == "None enabled\nGlance: meters, Chart: bars")
    #expect(BugReport.Diagnostics.macOSVersion(version: .init(majorVersion: 15, minorVersion: 4, patchVersion: 1), build: nil) == "15.4.1")
    #expect(BugReport.Diagnostics.macModel(model: "Mac16,1", chip: nil) == "Mac16,1")
}

@Test func issueTemplateFieldIDsMatchBugReportURLParameters() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let template = try String(contentsOf: root.appendingPathComponent(".github/ISSUE_TEMPLATE/bug.yml"), encoding: .utf8)
    let templateIDs = Set(
        template.split(separator: "\n").compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("id:") else { return nil }
            return trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces)
        })
    let redactor = BugReport.Redactor(home: "/Users/nobody", userNames: [])
    let report = BugReport(
        whatHappened: "Something broke",
        appVersion: "1.0 (1)",
        macOSVersion: "15.4 (24E248)",
        macModel: "Mac16,1 (Apple M4)",
        providers: "Claude: ok")
    let urlKeys = Set(queryItems(of: report.issueURL(redactor: redactor)).map(\.0)).subtracting(["template"])
    #expect(urlKeys == templateIDs)
}

