import Foundation
import Testing
@testable import Headroom
@testable import UsageCore

// More than one account (ADR 0020). Every login and reading here is made up.

/// What 1.0.2 saved, before accounts.
private let oldLimitsFile = #"{"detected":["claude","codex"],"everFound":["claude","codex"],"problems":["codex",{"detail":"login expired","reason":"signedOut"}],"snapshots":["claude",{"fetchedAt":821692800,"plan":"Max 5x","provider":"claude","source":"cli","windows":[{"durationSeconds":18000,"id":"session","isModelSpecific":false,"resetsAt":821696400,"title":"5-hour","usedPercent":42},{"durationSeconds":604800,"id":"weekly","isModelSpecific":false,"resetsAt":821779200,"title":"Weekly","usedPercent":10}]}],"usesGemini":false}"#

private let then = Date(timeIntervalSinceReferenceDate: 821692800)

private func window(_ used: Double, week: Bool = false) -> LimitWindow {
    LimitWindow(
        id: week ? "weekly" : "session", title: week ? "Weekly" : "5-hour", usedPercent: used,
        resetsAt: then + (week ? 86400 : 3600), durationSeconds: week ? 604800 : 18000)
}

private func snapshot(_ provider: ProviderID, _ fiveHour: Double, _ week: Double) -> ProviderSnapshot {
    ProviderSnapshot(provider: provider, plan: nil, windows: [window(fiveHour), window(week, week: true)], fetchedAt: then)
}

private func gauge(_ id: String, _ name: String, fiveHour: Double?, week: Double?, problem: ReadingProblem? = nil) -> Gauge {
    Gauge(
        id: id, name: name,
        fiveHour: Limit(id: "\(id).session", name: name, window: .fiveHour, used: fiveHour, resetsAt: then + 3600),
        week: Limit(id: "\(id).weekly", name: name, window: .week, used: week, resetsAt: then + 86400),
        problem: problem)
}

@Test func aLimitsFileFromBeforeAccountsReadsTheSame() throws {
    let cache = try JSONDecoder().decode(LimitCache.self, from: Data(oldLimitsFile.utf8))
    #expect(cache.accounts.isEmpty)
    #expect(cache.snapshot("claude")?.plan == "Max 5x")
    #expect(cache.problem("codex")?.detail == "login expired")
    let gauges = cache.gauges(now: then)
    #expect(gauges.map(\.id) == ["claude", "codex"])
    #expect(gauges[0].fiveHour.id == "claude.session")
    #expect(gauges[0].week.id == "claude.weekly")
    #expect(gauges[0].name == "Claude")
    #expect(gauges[0].members.isEmpty)
    // Saved again, it still holds the first logins where 1.0.2 looks for them.
    let again = try JSONDecoder().decode(LimitCache.self, from: JSONEncoder().encode(cache))
    #expect(again.snapshots[.claude]?.plan == "Max 5x")
}

@Test func addedLoginsAreReadAndNamedOnTheirOwn() throws {
    let work = Account(id: "claude-2", provider: .claude, folder: "/Users/me/.claude-work")
    let codex = Account(id: "codex-2", provider: .codex, folder: "/Users/me/.codex-b")
    var cache = LimitCache()
    cache.everFound = [.claude, .codex]
    cache.record("claude", snapshot: snapshot(.claude, 10, 20))
    cache.record("claude-2", snapshot: snapshot(.claude, 60, 30))
    cache.record("codex-2", snapshot: snapshot(.codex, 5, 5))
    cache.record("codex", problem: ReadingProblem(.offline))
    cache.parts = ["claude.session": [Gauge.Part(family: .opus, share: 1)]]
    #expect(cache.snapshots[.claude]?.windows.first?.usedPercent == 10)
    #expect(cache.accounts["claude-2"]?.snapshot?.windows.first?.usedPercent == 60)

    let gauges = cache.gauges(now: then, accounts: [work, codex], names: ["claude": "Claude (Home)"])
    #expect(gauges.map(\.id) == ["claude", "claude-2", "codex", "codex-2"])
    #expect(gauges.map(\.name) == ["Claude (Home)", "Claude Work", "Codex", "Codex B"])
    #expect(gauges[1].fiveHour.used == 0.6)
    #expect(gauges[1].fiveHour.name == "Claude Work")
    #expect(gauges[1].fiveHour.id == "claude-2.session")
    #expect(gauges[2].problem?.reason == .offline)
    #expect(gauges[3].problem == nil)
    // History can't tell two Claude logins apart, so no model split.
    #expect(gauges[0].parts.isEmpty)
    #expect(cache.gauges(now: then).first?.parts.isEmpty == false)

    // A place of its own, and hidden.
    #expect(cache.gauges(now: then, order: ["claude-2", "codex"], accounts: [work]).map(\.id) == ["claude-2", "codex", "claude"])
    #expect(cache.gauges(now: then, hidden: ["claude-2"], accounts: [work]).map(\.id) == ["claude", "codex"])

    // Saved and read back; a removed login's reading goes.
    var saved = try JSONDecoder().decode(LimitCache.self, from: JSONEncoder().encode(cache))
    #expect(saved.accounts.keys.sorted() == ["claude-2", "codex-2"])
    saved.keepAccounts(["claude-2"])
    #expect(saved.accounts.keys.sorted() == ["claude-2"])
    saved.record("claude-2", problem: ReadingProblem(.signedOut))
    #expect(saved.problem("claude-2")?.reason == .signedOut)
    #expect(saved.problems[.claude] == nil)
}

@Test func aGroupShowsTheTotalOfItsLogins() {
    var full = gauge("claude-2", "Personal", fiveHour: 1, week: 0.6)
    full.fiveHour.pace = 0.5
    full.fiveHour.resetsAt = then + 600
    let gauges = [
        gauge("claude", "Work", fiveHour: 0, week: 0.2),
        full,
        gauge("claude-3", "Broken", fiveHour: nil, week: nil, problem: ReadingProblem(.offline)),
        gauge("codex", "Codex", fiveHour: 0.05, week: 0.12),
    ]
    let grouped = LimitCache.group(gauges)
    #expect(grouped.map(\.id) == ["claude", "codex"])
    let claude = grouped[0]
    #expect(claude.name == "Claude")
    #expect(claude.count == 3)
    #expect(claude.members.map(\.id) == ["claude", "claude-2", "claude-3"])
    // Half of each limit is left between the two that could be read, and one that's out doesn't turn it coral.
    #expect(claude.fiveHour.used == 0.5)
    #expect(abs((claude.week.used ?? 0) - 0.4) < 1e-9)
    #expect(!claude.fiveHour.needsAttention)
    #expect(claude.fiveHour.pace == 0.5)
    // Some of it comes back with the first reset.
    #expect(claude.fiveHour.resetsAt == then + 600)
    #expect(claude.problem == nil)
    #expect(grouped[1].count == 0)
    #expect(grouped[1].members.isEmpty)

    // Runs out early only when every login does.
    var a = gauge("codex", "A", fiveHour: 0.5, week: 0.5), b = gauge("codex-2", "B", fiveHour: 0.5, week: 0.5)
    a.week.runsOutAt = then + 100
    #expect(LimitCache.group([a, b])[0].week.runsOutAt == nil)
    b.week.runsOutAt = then + 200
    #expect(LimitCache.group([a, b])[0].week.runsOutAt == then + 200)
    let allBroken = LimitCache.group([
        gauge("codex", "A", fiveHour: nil, week: nil, problem: ReadingProblem(.offline)),
        gauge("codex-2", "B", fiveHour: nil, week: nil, problem: ReadingProblem(.signedOut)),
    ])
    #expect(allBroken[0].problem?.reason == .offline)
}

@Test func theGlanceShowsEveryDialUpToEight() {
    func ids(_ list: [String], grouped: Bool = false) -> [String] {
        LimitCache.fitting(list.map { gauge($0, $0, fiveHour: 0.1, week: 0.1) }, grouped: grouped).map(\.id)
    }
    #expect(ids(["claude", "codex", "gemini", "antigravity"]) == ["claude", "codex", "gemini", "antigravity"])
    #expect(ids(["claude", "claude-2", "codex", "codex-2", "antigravity", "gemini"]).count == 6)
    #expect(ids(["claude", "claude-2", "codex", "codex-2", "antigravity"], grouped: true) == ["claude", "codex", "antigravity"])
    let many = ["claude", "claude-2", "claude-3", "claude-4", "codex", "codex-2", "codex-3", "antigravity", "codex-4"]
    #expect(ids(many).count == LimitCache.maxDials)
    #expect(ids(many).last == "antigravity")
}

@MainActor @Test func aGroupedDialMovesWithAllItsLogins() {
    let ids = ["claude", "claude-2", "codex", "codex-2", "antigravity"]
    #expect(UsageModel.moving(app: "claude", to: "codex", in: ids) == ["codex", "codex-2", "claude", "claude-2", "antigravity"])
    #expect(UsageModel.moving(app: "antigravity", to: "claude", in: ids) == ["antigravity", "claude", "claude-2", "codex", "codex-2"])
    #expect(UsageModel.moving(app: "codex", to: "antigravity", in: ids) == ["claude", "claude-2", "antigravity", "codex", "codex-2"])
    #expect(UsageModel.moving(app: "claude", to: "claude", in: ids) == ids)
}

@MainActor @Test func manyDialsGetSmallerInEvenRows() {
    #expect((0...8).map { DialGrid(count: $0).rows } == [[], [1], [2], [3], [4], [3, 2], [3, 3], [4, 3], [4, 4]])
    #expect(!DialGrid(count: 3).isCompact)
    #expect(DialGrid(count: 4).isCompact)
    #expect(DialGrid(count: 6).ranges == [0..<3, 3..<6])

    // Two rows inside the same 400 points.
    let grid = DialGrid(count: 5), width = GlanceView.width
    let bottomRow = DialGrid.bottom + DialGrid.rowHeight / 2
    let topRow = bottomRow + DialGrid.rowHeight + DialGrid.rowGap
    let left3 = (width - 3 * DialGrid.pitch) / 2, left2 = (width - 2 * DialGrid.pitch) / 2
    #expect(grid.index(at: CGPoint(x: left3 + 10, y: topRow), width: width) == 0)
    #expect(grid.index(at: CGPoint(x: left3 + 2.5 * DialGrid.pitch, y: topRow), width: width) == 2)
    #expect(grid.index(at: CGPoint(x: left2 + 10, y: bottomRow), width: width) == 3)
    #expect(grid.index(at: CGPoint(x: left2 + 1.5 * DialGrid.pitch, y: bottomRow), width: width) == 4)
    #expect(grid.index(at: CGPoint(x: 5, y: bottomRow), width: width) == nil)
    #expect(grid.index(at: CGPoint(x: width / 2, y: 2), width: width) == nil)
    #expect(DialGrid(count: 3).index(at: CGPoint(x: 200, y: 50), width: width) == nil)

    let gauges = (1...5).map { gauge($0 == 1 ? "claude" : "claude-\($0)", "C\($0)", fiveHour: 0.1, week: 0.1) }
    #expect(GlanceView.width(for: gauges) == GlanceView.width)
    #expect(GlanceView.plainHeight(for: gauges) == 12 + grid.height + DialGrid.bottom)
    #expect(GlanceView.sentenceHeight(for: gauges) - GlanceView.plainHeight(for: gauges) == GlanceView.sentenceHeight - GlanceView.plainHeight)
    #expect(GlanceView.dial(at: CGPoint(x: left2 + 10, y: bottomRow), gauges: gauges, width: width)?.gauge.id == "claude-4")
    // Three keep their size.
    #expect(GlanceView.plainHeight(for: Array(gauges.prefix(3))) == GlanceView.plainHeight)
}

@MainActor @Test func theSentenceLooksAtEveryAccountOfAGroup() {
    let now = then
    var personal = gauge("claude-2", "Claude (Personal)", fiveHour: 0.1, week: 1)
    personal.week.resetsAt = now + 86400
    let group = LimitCache.group([gauge("claude", "Claude (Work)", fiveHour: 0.5, week: 0.2), personal])
    #expect(group.count == 1)
    let headline = GlanceView.headline(group, now: now)
    #expect(headline.subject == "Claude (Personal)'s week")
    #expect(GlanceView.headline([gauge("claude", "Claude", fiveHour: 0.1, week: 1)], now: now).isEmpty)
}

@MainActor @Test func aSignInForAnAddedLoginPointsTheCLIAtItsFolder() {
    let script = TerminalSignIn.script(["CLAUDE_CONFIG_DIR=/Users/me/it's here", "/opt/bin/claude", "auth", "login"])
    #expect(script.contains("\nexport 'CLAUDE_CONFIG_DIR=/Users/me/it'\\''s here'\nset -- '/opt/bin/claude' 'auth' 'login'\n"))
    #expect(script.contains(#"PATH="$PATH:$(dirname "$1")" "$@""#))
    // Without one, as before.
    #expect(!TerminalSignIn.script(["/opt/bin/codex", "login"]).contains("export"))
}

@Test func theHistoryChildIsToldAboutAddedLogins() {
    let accounts = [Account(id: "codex-2", provider: .codex, folder: "/Users/me/.codex-b")]
    #expect(HistoryImport.arguments(for: []) == ["--import-history"])
    let arguments = HistoryImport.arguments(for: accounts)
    #expect(HistoryImport.accounts(in: arguments) == accounts)
    #expect(HistoryImport.accounts(in: ["--import-history"]).isEmpty)
}

@MainActor @Test func addedLoginsAreReadSignedInRenamedAndRemoved() async throws {
    try await withSettings {
        let prefs = Preferences.shared
        prefs.isTemporary = true
        let saved = (prefs.accounts, prefs.gaugeNames, prefs.hiddenGauges, prefs.shownGauges, prefs.gaugeOrder, prefs.groupsAccounts)
        defer { (prefs.accounts, prefs.gaugeNames, prefs.hiddenGauges, prefs.shownGauges, prefs.gaugeOrder, prefs.groupsAccounts) = saved }
        (prefs.accounts, prefs.gaugeNames, prefs.hiddenGauges, prefs.shownGauges, prefs.gaugeOrder, prefs.groupsAccounts) = ([], [:], [], [], [], false)

        final class Reads: @unchecked Sendable {
            let lock = NSLock()
            var folders: [String] = []
            var works = false
        }
        let reads = Reads()
        var cache = LimitCache()
        cache.everFound = [.claude]
        cache.snapshots[.claude] = snapshot(.claude, 10, 10)
        var ran: [[String]] = []
        var finish: (@MainActor () -> Void)?
        let model = UsageModel(
            limits: cache,
            makeProviders: { _, _ in [] },
            findSignIn: { $0 == .claude ? ["/opt/bin/claude", "auth", "login"] : nil },
            runInTerminal: { ran.append($0); finish = $1 },
            makeAccountProvider: { account in
                StubUsageProvider(id: account.provider) {
                    reads.lock.withLock { reads.folders.append(account.folder) }
                    guard reads.lock.withLock({ reads.works }) else { throw ProviderError.notConfigured }
                    return snapshot(.claude, 55, 20)
                }
            })
        #expect(!model.hasAnyAccounts)

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("headroom-claude-\(UUID().uuidString)")
        #expect(model.addAccount(.gemini, folder: folder) != nil)
        #expect(model.addAccount(.claude, folder: folder) == nil)
        #expect(model.addAccount(.claude, folder: folder.appendingPathComponent(".")) == "Headroom already reads that folder.")
        #expect(prefs.accounts.map(\.id) == ["claude-2"])
        #expect(model.hasAccounts(.claude) && !model.hasAccounts(.codex))

        for _ in 0..<200 where model.accountProblems["claude-2"] == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(reads.folders == [folder.standardizedFileURL.path])
        #expect(model.accountProblems["claude-2"]?.reason == .signedOut)
        #expect(model.gauges.map(\.id) == ["claude", "claude-2"])
        let source = try #require(model.orderedSources.first { $0.id == "claude-2" })
        #expect(model.problem(source)?.reason == .signedOut)

        // Signs in to its own folder, then reads it again.
        #expect(model.signInCommand(source) == ["CLAUDE_CONFIG_DIR=\(folder.standardizedFileURL.path)", "/opt/bin/claude", "auth", "login"])
        model.signInWithTerminal(source)
        #expect(ran.count == 1)
        reads.lock.withLock { reads.works = true }
        finish?()
        for _ in 0..<200 where model.gauges.last?.fiveHour.used != 0.55 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.gauges.last?.fiveHour.used == 0.55)
        #expect(model.accountProblems.isEmpty)

        // Grouped, both are still read and the dial shows their total.
        prefs.groupsAccounts = true
        #expect(model.visibleGauges.map(\.id) == ["claude"])
        #expect(abs((model.visibleGauges[0].fiveHour.used ?? 0) - 0.325) < 1e-9)
        #expect(model.visibleGauges[0].count == 2)
        prefs.groupsAccounts = false

        model.rename("claude-2", to: "  Claude (Work)  ")
        #expect(model.gauges.last?.name == "Claude (Work)")
        #expect(prefs.gaugeNames["claude-2"] == "Claude (Work)")
        model.rename("claude-2", to: "")
        #expect(prefs.gaugeNames["claude-2"] == nil)

        // The bug report never names a login.
        model.rename("claude", to: "me@example.com")
        let report = BugReport.make(model: model, preferences: prefs, appVersion: "1", macOSVersion: "1", macModel: "1")
        #expect(report.providers.contains("Claude 2"))
        #expect(!report.providers.contains("example.com"))
        #expect(!report.providers.contains("headroom-claude"))

        model.removeAccount("claude-2")
        #expect(prefs.accounts.isEmpty)
        #expect(model.gauges.map(\.id) == ["claude"])
        #expect(!model.hasAnyAccounts)
    }
}
