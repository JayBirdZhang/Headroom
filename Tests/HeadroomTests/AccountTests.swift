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

@MainActor @Test func dialsKeepTheirSizeInEvenRows() {
    #expect((0...8).map { DialGrid(count: $0).rows } == [[], [1], [2], [3], [4], [3, 2], [3, 3], [4, 3], [4, 4]])
    #expect(DialGrid(count: 6).ranges == [0..<3, 3..<6])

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

    // Every dial has the same column. A fourth in a row widens the panel, and a second row makes it taller.
    let gauges = (1...8).map { gauge($0 == 1 ? "claude" : "claude-\($0)", "C\($0)", fiveHour: 0.1, week: 0.1) }
    for count in 3...8 {
        let some = Array(gauges.prefix(count)), widest = DialGrid(count: count).rows.max() ?? 0
        #expect(GlanceView.width(for: some) == CGFloat(widest) * DialGrid.pitch + 2 * GlanceView.padding)
        #expect(GlanceView.plainHeight(for: some) == GlanceView.plainHeight + (count > 4 ? DialGrid.rowHeight + DialGrid.rowGap : 0))
        #expect(GlanceView.sentenceHeight(for: some) - GlanceView.plainHeight(for: some) == GlanceView.sentenceHeight - GlanceView.plainHeight)
    }
    #expect(GlanceView.dial(at: CGPoint(x: left2 + 10, y: bottomRow), gauges: Array(gauges.prefix(5)), width: width)?.gauge.id == "claude-4")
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
    #expect(script.contains(#"PATH="$shim:$PATH:$(dirname "$1")" BROWSER="$shim/open" "$@""#))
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

@MainActor @Test func monthlyWindowsInGroupedDialsHeadlineAndAlerts() {
    let now = then
    let monthReset = now + 12 * 86400
    let paid1 = Gauge(
        id: "copilot", name: "Copilot",
        fiveHour: Limit(id: "copilot.session", name: "Copilot", window: .fiveHour),
        week: Limit(id: "copilot.monthly", name: "Copilot", window: .week, label: "Month", used: 0.4, pace: 0.5, resetsAt: monthReset),
        windows: [.week])
    let paid2 = Gauge(
        id: "copilot-2", name: "Copilot Work",
        fiveHour: Limit(id: "copilot-2.session", name: "Copilot Work", window: .fiveHour),
        week: Limit(id: "copilot-2.monthly", name: "Copilot Work", window: .week, label: "Month", used: 1.0, pace: 0.5, resetsAt: monthReset + 86400),
        windows: [.week])
    let grouped = LimitCache.group([paid1, paid2])
    #expect(grouped.count == 1)
    #expect(grouped[0].id == "copilot")
    #expect(grouped[0].name == "Copilot")
    #expect(grouped[0].count == 2)
    #expect(grouped[0].windows == [.week])
    #expect(grouped[0].week.windowLabel == "Month")
    #expect(abs((grouped[0].week.used ?? 0) - 0.7) < 1e-9)
    #expect(grouped[0].week.resetsAt == monthReset)
    // Grouped single-app Copilot still warns for the account that's used up.
    let headline = GlanceView.headline(grouped, now: now)
    #expect(headline.subject == "Copilot Work's month")
    #expect(headline.warning.contains("is used up"))
    // Alerts check each account independently and use "monthly".
    let back = Alerts.back([paid1, paid2], now: now)
    #expect(back.count == 1 && back[0].0.id == "copilot-2.monthly")

    // Mixing a single-window paid account with a two-window free account preserves real labels.
    let free = Gauge(
        id: "copilot-3", name: "Copilot Free",
        fiveHour: Limit(id: "copilot-3.chat", name: "Copilot Free", window: .week, label: "Chat", used: 0.2, pace: 0.4, resetsAt: monthReset),
        week: Limit(id: "copilot-3.completions", name: "Copilot Free", window: .week, label: "Completions", used: 0.6, pace: 0.4, resetsAt: monthReset),
        windows: [.fiveHour, .week])
    let mixed = LimitCache.group([paid1, free])
    #expect(mixed[0].windows == [.fiveHour, .week])
    #expect(mixed[0].fiveHour.windowLabel == "Chat")
    #expect(mixed[0].week.windowLabel == "Month")
    #expect(abs((mixed[0].week.used ?? 0) - 0.5) < 1e-9)
}

@MainActor @Test func glanceWidthHandlesAllProvidersAndAccounts() {
    let all = [
        gauge("claude", "Claude", fiveHour: 0.4, week: 0.2),
        gauge("claude-2", "Claude Work", fiveHour: 0.1, week: 0.5),
        gauge("codex", "Codex", fiveHour: 0.3, week: 0.1),
        gauge("gemini", "Gemini", fiveHour: 0.2, week: 0.1),
        gauge("antigravity", "Antigravity", fiveHour: 0.5, week: 0.3),
        gauge("cursor", "Cursor", fiveHour: 0.1, week: 0.4),
        gauge("copilot", "Copilot", fiveHour: 0.2, week: 0.6),
        gauge("grok", "Grok", fiveHour: 0.3, week: 0.2),
        gauge("grok-2", "Grok Work", fiveHour: 0.4, week: 0.3),
    ]
    let fit = LimitCache.fitting(all, grouped: false)
    #expect(fit.count == LimitCache.maxDials)
    #expect(GlanceView.width(for: fit, notch: CGSize(width: 185, height: 32)) == GlanceView.width + DialGrid.pitch)
    #expect(GlanceView.width(for: fit, notch: CGSize(width: 185, height: 6)) == GlanceView.width + DialGrid.pitch)
    #expect(DialGrid(count: fit.count).rows == [4, 4])
    // Grouped: 7 providers fit in 2 rows (4 + 3).
    let grouped = LimitCache.fitting(all, grouped: true)
    #expect(grouped.count == 7)
    #expect(DialGrid(count: grouped.count).rows == [4, 3])
    #expect(GlanceView.width(for: grouped) == GlanceView.width + DialGrid.pitch)
    // Provider accent colors work for added accounts too.
    #expect(all[1].accent == all[0].accent)
    #expect(all[8].accent == all[7].accent)
}

@MainActor @Test func newAccountsFollowTheirProviderAndSettingsMovesSingleRows() async throws {
    try await withSettings {
        let prefs = Preferences.shared
        prefs.isTemporary = true
        let saved = (prefs.accounts, prefs.gaugeNames, prefs.hiddenGauges, prefs.shownGauges, prefs.gaugeOrder, prefs.groupsAccounts)
        defer { (prefs.accounts, prefs.gaugeNames, prefs.hiddenGauges, prefs.shownGauges, prefs.gaugeOrder, prefs.groupsAccounts) = saved }
        (prefs.accounts, prefs.gaugeNames, prefs.hiddenGauges, prefs.shownGauges, prefs.gaugeOrder, prefs.groupsAccounts) = ([], [:], [], [], [], false)

        // Even after a custom gaugeOrder is saved, a newly added account lands right after its provider.
        let claude2 = Account(id: "claude-2", provider: .claude, folder: "/tmp/c2")
        let ordered = LimitCache.orderedSources(order: ["codex", "claude", "gemini", "antigravity"], accounts: [claude2])
        #expect(ordered.prefix(4).map(\.id) == ["codex", "claude", "claude-2", "gemini"])

        // When groupsAccounts is on, Settings moves one row (`grouped: false`), while Notch moves the app block (`grouped: true`).
        prefs.accounts = [claude2]
        prefs.groupsAccounts = true
        var cache = LimitCache()
        cache.everFound = [.claude, .codex]
        let model = UsageModel(limits: cache, makeProviders: { _, _ in [] })
        prefs.gaugeOrder = ["claude", "codex", "claude-2"]
        model.moveProvider("claude-2", to: "codex")
        #expect(prefs.gaugeOrder.prefix(3) == ["claude", "claude-2", "codex"])
        model.moveProvider("claude", to: "codex", grouped: true)
        #expect(prefs.gaugeOrder.prefix(3) == ["codex", "claude", "claude-2"])

        // Signing in to Copilot via Terminal opts in to Copilot Keychain access.
        cache.everFound = [.copilot]
        cache.problems[.copilot] = ReadingProblem(.signedOut)
        var finish: (@MainActor () -> Void)?
        let copilotModel = UsageModel(
            limits: cache,
            makeProviders: { _, _ in [] },
            findSignIn: { $0 == .copilot ? ["/usr/local/bin/copilot", "login"] : nil },
            runInTerminal: { _, done in finish = done })
        #expect(!prefs.shownGauges.contains("copilot"))
        copilotModel.signInWithTerminal(.copilot)
        finish?()
        #expect(prefs.shownGauges.contains("copilot"))
    }
}

@Test func grokBuildIsOneNameUnlessBothLoginsAreHere() throws {
    let sources = LimitCache.sources
    let cursor = try #require(sources.first { $0.provider == .cursor }), grok = try #require(sources.first { $0.provider == .grok })
    var limits = LimitCache()
    limits.detected = [.cursor]
    #expect(limits.named(cursor, names: [:]).name == "Grok Build")
    limits.detected = [.cursor, .grok]
    #expect(limits.named(cursor, names: [:]).name == "Cursor plan")
    #expect(limits.named(grok, names: [:]).name == "Grok Build")
    #expect(limits.named(cursor, names: ["cursor": "Mine"]).name == "Mine")
}

/// A second Gemini login keeps its cookies in a folder of its own, which goes when it's removed. The same account isn't added twice.
@MainActor @Test func aSecondGeminiLoginIsKeptApartAndForgotten() async throws {
    try await withSettings {
        let prefs = Preferences.shared
        prefs.isTemporary = true
        let saved = (prefs.accounts, prefs.gaugeNames, prefs.hiddenGauges, prefs.shownGauges, prefs.gaugeOrder)
        defer { (prefs.accounts, prefs.gaugeNames, prefs.hiddenGauges, prefs.shownGauges, prefs.gaugeOrder) = saved }
        (prefs.accounts, prefs.gaugeNames, prefs.hiddenGauges, prefs.shownGauges, prefs.gaugeOrder) = ([], [:], [], [], [])
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("headroom-gemini-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: support) }

        var cache = LimitCache()
        cache.usesGemini = true
        cache.geminiEmail = "one@example.com"
        cache.snapshots[.gemini] = snapshot(.gemini, 10, 10)
        var forgotten = 0
        let model = UsageModel(limits: cache, makeProviders: { _, _ in [] }, forgetGemini: { forgotten += 1 })
        func session(_ email: String) -> GeminiSession { GeminiSession(email: email, cookies: ["__Secure-1PSID": email]) }

        #expect(model.saveGemini(session("one@example.com"), snapshot(.gemini, 1, 1), for: nil, in: support) == "Headroom already reads one@example.com.")
        #expect(prefs.accounts.isEmpty && !FileManager.default.fileExists(atPath: support.path))

        #expect(model.saveGemini(session("two@example.com"), snapshot(.gemini, 55, 20), for: nil, in: support) == nil)
        let account = try #require(prefs.accounts.first)
        let file = support.appendingPathComponent("gemini-2/gemini-session.json")
        #expect(account.id == "gemini-2" && account.defaultName == "Gemini 2")
        #expect(GeminiSession.load(from: file) == session("two@example.com"))
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        #expect(model.gauges.map(\.id) == ["gemini", "gemini-2"])
        #expect(model.gauges.last?.fiveHour.used == 0.55)
        let source = try #require(model.orderedSources.first { $0.id == "gemini-2" })
        #expect(model.email(source) == "two@example.com" && model.hasAccounts(.gemini))
        #expect(account.makeProvider()?.isConfigured() == true)

        // Its switch only hides it. Signing in again keeps it one login.
        model.setProviderEnabled(source, false)
        #expect(FileManager.default.fileExists(atPath: file.path) && model.gemini == .signedIn("one@example.com"))
        #expect(model.saveGemini(session("two@example.com"), snapshot(.gemini, 60, 20), for: account, in: support) == nil)
        #expect(prefs.accounts.count == 1)

        model.removeAccount("gemini-2")
        #expect(!FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path))
        #expect(prefs.accounts.isEmpty && model.gemini == .signedIn("one@example.com"))

        // The first one's switch keeps its sign-in too. Only Remove ends it.
        let first = try #require(model.orderedSources.first { $0.id == "gemini" })
        defer { prefs.removedGauges = [] }
        model.setProviderEnabled(first, false)
        #expect(model.gemini == .signedIn("one@example.com") && forgotten == 0)
        #expect(model.gauges.isEmpty && model.foundSources.contains { $0.id == "gemini" })
        model.setProviderEnabled(first, true)
        #expect(model.gauges.map(\.id) == ["gemini"])
        model.remove(first)
        #expect(model.gemini == .off && forgotten == 1)
        #expect(model.sourcesToAdd.contains { $0.id == "gemini" })
    }
}

/// Grok Build is offered once, and not at all when an older Cursor plan is here already.
@MainActor @Test func grokBuildIsOfferedOnce() async throws {
    try await withSettings {
        let prefs = Preferences.shared
        prefs.isTemporary = true
        let saved = (prefs.accounts, prefs.hiddenGauges, prefs.shownGauges, prefs.gaugeOrder)
        defer { (prefs.accounts, prefs.hiddenGauges, prefs.shownGauges, prefs.gaugeOrder) = saved }
        (prefs.accounts, prefs.hiddenGauges, prefs.shownGauges, prefs.gaugeOrder) = ([], [], [], [])
        @MainActor func offered(_ found: Set<ProviderID>) -> [ProviderID] {
            var cache = LimitCache()
            cache.detected = found
            return UsageModel(limits: cache, makeProviders: { _, _ in [] }).sourcesToAdd.map(\.provider)
        }
        #expect(offered([]) == [.claude, .codex, .gemini, .antigravity, .copilot, .grok])
        #expect(!offered([.cursor]).contains(.grok) && !offered([.cursor]).contains(.cursor))
        #expect(!offered([.grok]).contains(.cursor))

        // Removed, an older plan can come back, after Grok Build when both were.
        defer { prefs.removedGauges = [] }
        prefs.removedGauges = ["cursor"]
        #expect(offered([.cursor]).contains(.cursor) && !offered([.cursor]).contains(.grok))
        #expect(offered([.cursor, .grok]).contains(.cursor))
        prefs.removedGauges = ["cursor", "grok"]
        #expect(offered([.cursor, .grok]).contains(.grok) && !offered([.cursor, .grok]).contains(.cursor))
    }
}

/// The switch only hides: a provider added by hand but never found keeps its row until it's removed. And a name that's emptied goes back.
@MainActor @Test func switchingOffKeepsTheRowUntilItsRemoved() async throws {
    try await withSettings {
        let prefs = Preferences.shared
        prefs.isTemporary = true
        let saved = (prefs.accounts, prefs.hiddenGauges, prefs.shownGauges, prefs.gaugeOrder, prefs.removedGauges, prefs.gaugeNames)
        defer { (prefs.accounts, prefs.hiddenGauges, prefs.shownGauges, prefs.gaugeOrder, prefs.removedGauges, prefs.gaugeNames) = saved }
        (prefs.accounts, prefs.hiddenGauges, prefs.shownGauges, prefs.gaugeOrder, prefs.removedGauges, prefs.gaugeNames) = ([], [], [], [], [], [:])
        let model = UsageModel(limits: LimitCache(), makeProviders: { _, _ in [] })
        let copilot = try #require(model.sourcesToAdd.first { $0.id == "copilot" })
        for _ in 0..<2 {
            model.setProviderEnabled(copilot, true)
            #expect(model.foundSources.map(\.id) == ["copilot"] && model.isProviderEnabled(copilot))
            model.setProviderEnabled(copilot, false)
            #expect(model.foundSources.map(\.id) == ["copilot"] && !model.isProviderEnabled(copilot) && model.gauges.isEmpty)
            #expect(!model.sourcesToAdd.contains { $0.id == "copilot" })
            // Off also takes back the leave to look in the Keychain.
            #expect(!prefs.shownGauges.contains("copilot"))
        }
        model.rename("copilot", to: " Work ")
        #expect(model.foundSources.map(\.name) == ["Work"] && model.defaultName(copilot) == "Copilot")
        model.rename("copilot", to: "")
        #expect(model.foundSources.map(\.name) == ["Copilot"])
        model.remove(copilot)
        #expect(model.foundSources.isEmpty && model.sourcesToAdd.contains { $0.id == "copilot" })
    }
}

/// ⌘Z puts a removed login back as it was: its place, its name, its readings and a Gemini sign-in. Its history goes only once Settings closes.
@MainActor @Test func aRemovedLoginComesBack() async throws {
    try await withSettings {
        let prefs = Preferences.shared
        prefs.isTemporary = true
        let saved = (prefs.accounts, prefs.gaugeNames, prefs.hiddenGauges, prefs.shownGauges, prefs.gaugeOrder, prefs.removedGauges, prefs.removedHistory)
        defer { (prefs.accounts, prefs.gaugeNames, prefs.hiddenGauges, prefs.shownGauges, prefs.gaugeOrder, prefs.removedGauges, prefs.removedHistory) = saved }
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("headroom-undo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: support) }
        let work = Account(id: "claude-2", provider: .claude, folder: "/nowhere/.claude-work")
        (prefs.accounts, prefs.gaugeNames, prefs.hiddenGauges, prefs.shownGauges, prefs.removedGauges, prefs.removedHistory) = ([work], ["claude-2": "Job", "claude": "Mine"], [], [], [], [])
        prefs.gaugeOrder = ["claude-2", "gemini", "claude"]

        var cache = LimitCache()
        cache.detected = [.claude]
        cache.usesGemini = true
        cache.geminiEmail = "one@example.com"
        cache.snapshots = [.claude: snapshot(.claude, 10, 10), .gemini: snapshot(.gemini, 30, 10)]
        cache.record("claude-2", snapshot: snapshot(.claude, 55, 20))
        var erased: [String] = [], isSignedIn = true
        let model = UsageModel(
            limits: cache, makeProviders: { _, _ in [] }, forgetGemini: { isSignedIn = false },
            holdGemini: { { isSignedIn = true } }, forgetHistory: { erased.append($0) })
        let gemini = GeminiSession(email: "two@example.com", cookies: ["__Secure-1PSID": "x"])
        #expect(model.saveGemini(gemini, snapshot(.gemini, 70, 20), for: nil, in: support) == nil)
        let file = support.appendingPathComponent("gemini-2/gemini-session.json")
        let before = model.gauges
        #expect(before.map(\.name).contains("Job") && before.count == 4 && !model.canUndoRemove)

        for id in ["claude-2", "claude", "gemini", "gemini-2"] {
            model.remove(try #require(model.foundSources.first { $0.id == id }))
            #expect(!model.foundSources.contains { $0.id == id })
        }
        // Signed out on disk at once, while the history waits.
        #expect(model.gauges.isEmpty && !isSignedIn && !FileManager.default.fileExists(atPath: file.path) && erased.isEmpty)
        // A login added meanwhile doesn't take an id that may come back.
        #expect(model.addAccount(.claude, folder: URL(fileURLWithPath: "/nowhere/.claude-new")) == nil)
        #expect(prefs.accounts.map(\.id) == ["claude-3"] && erased == ["claude-3"])
        model.removeAccount("claude-3")

        for _ in 0..<4 { model.undoRemove() }
        #expect(!model.canUndoRemove && isSignedIn && GeminiSession.load(from: file) == gemini)
        #expect(model.gauges.map(\.id) == before.map(\.id) && model.gauges.map(\.name) == before.map(\.name))
        #expect(model.gauges.map(\.fiveHour.used) == before.map(\.fiveHour.used))
        #expect(model.gemini == .signedIn("one@example.com"))
        model.undoRemove()

        erased = []
        model.remove(try #require(model.foundSources.first { $0.id == "claude-2" }))
        model.forgetRemoved()
        #expect(Set(erased) == ["claude-2", "claude-3"] && !model.canUndoRemove && prefs.removedHistory.isEmpty)
        model.undoRemove()
        #expect(!model.foundSources.contains { $0.id == "claude-2" })
    }
}

/// A history refresh while Settings is open leaves alone what ⌘Z can bring back, and never reads it.
@MainActor @Test func aHistoryRefreshKeepsWhatUndoCanBringBack() async throws {
    try await withSettings {
        let prefs = Preferences.shared
        prefs.isTemporary = true
        let saved = (prefs.accounts, prefs.gaugeNames, prefs.hiddenGauges, prefs.shownGauges, prefs.gaugeOrder, prefs.removedGauges, prefs.removedHistory)
        defer { (prefs.accounts, prefs.gaugeNames, prefs.hiddenGauges, prefs.shownGauges, prefs.gaugeOrder, prefs.removedGauges, prefs.removedHistory) = saved }
        let work = Account(id: "claude-2", provider: .claude, folder: "/nowhere/.claude-work")
        let other = Account(id: "codex-2", provider: .codex, folder: "/nowhere/.codex-b")

        // The only added login, and one of two.
        for accounts in [[work], [work, other]] {
            (prefs.accounts, prefs.gaugeNames, prefs.hiddenGauges, prefs.shownGauges, prefs.gaugeOrder, prefs.removedGauges, prefs.removedHistory) = (accounts, [:], [], [], [], [], [])
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("headroom-keep-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let main = folder.appendingPathComponent("usage.sqlite")
            let history = UsageStore.accountPath("claude-2", beside: main)
            func write() throws { try Data("x".utf8).write(to: history) }
            var isKept: Bool { FileManager.default.fileExists(atPath: history.path) }
            try write()

            let model = UsageModel(
                limits: LimitCache(), makeProviders: { _, _ in [] },
                forgetHistory: { UsageStore.removeFiles(at: UsageStore.accountPath($0, beside: main)) })
            @MainActor func refresh() { HistoryImport.removeStale(beside: main, arguments: model.historyArguments) }

            model.remove(try #require(model.foundSources.first { $0.id == "claude-2" }))
            #expect(HistoryImport.accounts(in: model.historyArguments) == accounts.filter { $0 != work })
            refresh()
            #expect(isKept)
            model.undoRemove()
            refresh()
            #expect(isKept && Set(HistoryImport.accounts(in: model.historyArguments).map(\.id)) == Set(accounts.map(\.id)))

            model.remove(try #require(model.foundSources.first { $0.id == "claude-2" }))
            model.forgetRemoved()
            #expect(!isKept)
            // Written again by a refresh that began before the login was removed.
            try write()
            refresh()
            #expect(!isKept)
        }
    }
}
