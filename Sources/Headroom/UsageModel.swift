import Foundation
import Observation
import UsageCore

/// What the views show. Filled from the last saved readings at once, then refreshed when opened.
/// Nothing here runs on a timer.
@MainActor @Observable
final class UsageModel {
    private(set) var gauges: [Gauge] = []
    var visibleGauges: [Gauge] { gauges.filter { !Preferences.shared.hiddenGauges.contains($0.id) } }
    private(set) var dashboard: DashboardData?
    /// 0...1 while the first import reads all the history there is.
    private(set) var importProgress: Double?
    var range = DashboardRange(rawValue: UserDefaults.standard.integer(forKey: "range")) ?? .month {
        didSet {
            guard range != oldValue else { return }
            if isDemo { dashboard = Snapshot.sampleDashboard(Date(), range: range); return }
            UserDefaults.standard.set(range.rawValue, forKey: "range")
            Task { await loadDashboard() }
        }
    }
    /// Called with every fresh set of gauges, for alerts.
    @ObservationIgnored var onReading: ([Gauge]) -> Void = { _ in }

    @ObservationIgnored private let isDemo: Bool
    @ObservationIgnored private var limits = LimitCache.load()
    @ObservationIgnored private var fetching: Set<ProviderID> = []
    @ObservationIgnored private var notBefore: [ProviderID: Date] = [:]
    @ObservationIgnored private var importing: Task<Void, Never>?

    init(isDemo: Bool) {
        self.isDemo = isDemo
        if isDemo {
            gauges = Snapshot.sampleGauges(Date())
            dashboard = Snapshot.sampleDashboard(Date(), range: range)
        } else {
            gauges = limits.gauges()
            // Ready before the first glance.
            Task { await estimateParts() }
        }
    }

    /// For snapshots.
    init(showing gauges: [Gauge]) {
        isDemo = true
        self.gauges = gauges
    }

    // MARK: Limits

    /// Asks only for readings that are old enough. Antigravity's takes about four seconds and starts
    /// Google's CLI, so it waits longest.
    func refreshLimits(only: Set<ProviderID>? = nil) {
        guard !isDemo else { return }
        gauges = limits.gauges()
        var providers: [(any UsageProvider, TimeInterval)] = [(ClaudeProvider(), 60), (AntigravityProvider(), 300)]
        if limits.usesGemini {
            providers.append((GeminiAppProvider(known: limits.geminiAccount) { account in
                Task { @MainActor in self.limits.geminiAccount = account }
            }, 120))
        }
        let now = Date()
        for (provider, maxAge) in providers where !fetching.contains(provider.id) && only?.contains(provider.id) != false {
            let id = provider.id
            if let last = limits.snapshots[id]?.fetchedAt, now.timeIntervalSince(last) < maxAge { continue }
            if let wait = notBefore[id], now < wait { continue }
            fetching.insert(id)
            Task {
                let result = await Task.detached(priority: .userInitiated) { () -> Result<ProviderSnapshot, any Error> in
                    do { return .success(try await provider.fetch()) } catch { return .failure(error) }
                }.value
                fetching.remove(id)
                switch result {
                case let .success(snapshot):
                    limits.snapshots[id] = snapshot
                    limits.problems[id] = nil
                    notBefore[id] = nil
                case .failure(ProviderError.notConfigured) where id == .gemini:
                    // No browser login, or the user said no to macOS's question. Don't ask again by ourselves.
                    limits.usesGemini = false
                case let .failure(error):
                    let (words, wait) = Self.explain(error)
                    limits.problems[id] = words
                    notBefore[id] = Date().addingTimeInterval(wait)
                }
                limits.save()
                gauges = limits.gauges()
                onReading(gauges)
                await estimateParts()
            }
        }
    }

    private func estimateParts() async {
        let snapshots = limits.snapshots
        let parts = await Task.detached(priority: .utility) { await DashboardLoader.parts(of: snapshots) }.value
        guard parts != limits.parts else { return }
        limits.parts = parts
        limits.save()
        gauges = limits.gauges()
    }

    /// Gemini has no login of its own to read, only the browser's, so the user turns it on (ADR 0005).
    var usesGemini: Bool {
        // Through the gauges, which the views can observe, so the switch goes back off if macOS's question is declined.
        get { gauges.contains { $0.id == "gemini-weekly" } }
        set {
            limits.usesGemini = newValue
            limits.snapshots[.gemini] = nil
            limits.problems[.gemini] = nil
            limits.geminiAccount = nil
            notBefore[.gemini] = nil
            limits.save()
            gauges = limits.gauges()
            if newValue { refreshLimits() }
        }
    }

    /// A few words for the glance, and how long to wait before trying again.
    private static func explain(_ error: any Error) -> (String, TimeInterval) {
        switch error as? ProviderError {
        case .loginExpired, .notConfigured: ("Sign in", 60)
        case let .rateLimited(after): ("Try later", max(after ?? 0, 300))
        case .network: ("Offline", 15)
        case .unexpected, nil: ("No reading", 120)
        }
    }

    // MARK: History

    /// Reading only what's new takes a few hundredths of a second. It keeps the model colours in the
    /// glance current, and saves history before Claude Code deletes its old logs.
    func collectHistoryIfStale() {
        guard !isDemo, importing == nil else { return }
        let last = UserDefaults.standard.object(forKey: "historyReadAt") as? Date
        guard last.map({ Date().timeIntervalSince($0) > 300 }) ?? true else { return }
        readHistory()
    }

    func openDashboard() {
        guard !isDemo else { return }
        Task {
            await loadDashboard()
            if importing == nil { readHistory() }
        }
    }

    /// Reading runs in a child process, so its memory goes back to the system when it ends.
    private func readHistory() {
        importing = Task {
            let succeeded = await HistoryImport.run { done in self.importProgress = done }
            if succeeded { UserDefaults.standard.set(Date(), forKey: "historyReadAt") }
            importProgress = nil
            importing = nil
            guard succeeded else { return }
            await estimateParts()
            if isDashboardOpen { await loadDashboard() }
        }
    }

    @ObservationIgnored var isDashboardOpen = false {
        didSet { if !isDashboardOpen, !isDemo { dashboard = nil } }
    }

    private func loadDashboard() async {
        guard !isDemo else { return }
        let range = range
        let data = await Task.detached(priority: .userInitiated) { await DashboardLoader.load(range) }.value
        if range == self.range, isDashboardOpen { dashboard = data }
    }
}

/// The last readings, kept on disk so the glance has numbers the moment it opens.
/// Percentages and reset times only: no logins.
struct LimitCache: Codable {
    /// One weekly limit the glance can show.
    struct Source: Identifiable {
        var id: String
        var provider: ProviderID
        var weekly: String
        var session: String
        var name: String
        var place: String?
        var isClaude: Bool
    }

    static let sources = [
        Source(id: "claude-weekly", provider: .claude, weekly: "weekly", session: "session", name: "Claude", isClaude: true),
        Source(id: "gemini-weekly", provider: .gemini, weekly: "weekly", session: "session", name: "Gemini", isClaude: false),
        Source(id: "antigravity-weekly", provider: .antigravity, weekly: "weekly", session: "session",
               name: "Gemini", place: "Antigravity", isClaude: false),
        Source(id: "antigravity-third-party-weekly", provider: .antigravity, weekly: "third-party-weekly", session: "third-party-session",
               name: "Claude", place: "Antigravity", isClaude: true),
    ]

    var snapshots: [ProviderID: ProviderSnapshot] = [:]
    var problems: [ProviderID: String] = [:]
    var usesGemini = false
    var geminiAccount: GeminiAppProvider.Account?
    /// Optional so that a file from an older version still loads.
    var parts: [String: [Gauge.Part]]?

    private static let url = Paths.appSupport.appendingPathComponent("limits.json")

    static func load() -> LimitCache {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(LimitCache.self, from: $0) } ?? LimitCache()
    }

    func save() {
        try? FileManager.default.createDirectory(at: Paths.appSupport, withIntermediateDirectories: true)
        try? JSONEncoder().encode(self).write(to: Self.url, options: .atomic)
    }

    func gauges(now: Date = Date()) -> [Gauge] {
        // A limit nobody connected isn't something to look at.
        Self.sources.filter { $0.provider != .gemini || usesGemini }.map { gauge($0, now: now) }
    }

    private func gauge(_ source: Source, now: Date) -> Gauge {
        var gauge = Gauge(id: source.id, name: source.name, place: source.place, problem: problems[source.provider])
        guard let snapshot = snapshots[source.provider],
              let window = snapshot.windows.first(where: { $0.id == source.weekly }),
              // After a reset the old number is simply wrong, so show none until the next reading.
              window.resetsAt.map({ $0 > now }) ?? true
        else { return gauge }
        // A failed refresh shouldn't hide a recent number.
        if now.timeIntervalSince(snapshot.fetchedAt) < 1800 { gauge.problem = nil }
        gauge.used = window.usedPercent / 100
        gauge.resetsAt = window.resetsAt
        gauge.parts = parts?[source.id] ?? []
        if let resets = window.resetsAt, let length = window.durationSeconds.map(TimeInterval.init), length > 0 {
            let pace = 1 - resets.timeIntervalSince(snapshot.fetchedAt) / length
            if (0...1).contains(pace) { gauge.pace = pace }
            if let out = window.runOutTime(asOf: snapshot.fetchedAt), window.runsOutBeforeReset(out),
               window.usedPercent - pace * 100 > LimitWindow.onPaceMargin {
                gauge.runsOutAt = out
            }
        }
        // The week may be fine while the five-hour limit has stopped you for now.
        if let short = snapshot.windows.first(where: { $0.id == source.session }), short.remainingPercent <= 0,
           let back = short.resetsAt, back > now {
            gauge.blockedUntil = back
        }
        return gauge
    }
}
