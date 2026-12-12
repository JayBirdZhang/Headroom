import AppKit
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
    private(set) var antigravityNeedsSignIn = false
    private(set) var isSigningInAntigravity = false
    /// In-memory only: never logged, never saved, cleared as soon as sign-in ends.
    private(set) var antigravitySignInURL: URL?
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
    @ObservationIgnored private var limits: LimitCache
    @ObservationIgnored private var fetching: Set<ProviderID> = []
    @ObservationIgnored private var notBefore: [ProviderID: Date] = [:]
    @ObservationIgnored private var importing: Task<Void, Never>?
    @ObservationIgnored private var partsTask: Task<Void, Never>?
    @ObservationIgnored private var partsNeedsRerun = false
    @ObservationIgnored private var signInTask: Task<Void, Never>?
    @ObservationIgnored private let saveLimits: (LimitCache) -> Void
    @ObservationIgnored private let makeProviders: (LimitCache, @escaping @Sendable (GeminiAppProvider.Account) -> Void) -> [(any UsageProvider, TimeInterval)]
    @ObservationIgnored private let runAntigravitySignIn: @Sendable (@escaping @Sendable (URL) -> Void) async -> Bool
    @ObservationIgnored private let openURL: @MainActor (URL) -> Void
    @ObservationIgnored private let loadParts: @Sendable ([ProviderID: ProviderSnapshot]) async -> [String: [Gauge.Part]]

    init(isDemo: Bool) {
        self.isDemo = isDemo
        self.saveLimits = { $0.save() }
        self.makeProviders = Self.defaultProviders
        self.runAntigravitySignIn = { onURL in await AntigravityProvider.signIn(onURL: onURL) }
        self.openURL = { NSWorkspace.shared.open($0) }
        self.loadParts = { await DashboardLoader.parts(of: $0) }
        if isDemo {
            limits = LimitCache()
            setGauges(Snapshot.sampleGauges(Date()))
            dashboard = Snapshot.sampleDashboard(Date(), range: range)
        } else {
            limits = LimitCache.load()
            syncAntigravityState()
            setGauges(limits.gauges())
            // Ready before the first glance, if saved readings exist.
            if !limits.snapshots.isEmpty {
                Task { await estimateParts() }
            }
        }
    }

    /// For snapshots.
    init(showing gauges: [Gauge]) {
        isDemo = true
        limits = LimitCache()
        saveLimits = { _ in }
        makeProviders = { _, _ in [] }
        runAntigravitySignIn = { _ in false }
        openURL = { _ in }
        loadParts = { _ in [:] }
        setGauges(gauges)
    }

    /// For tests: injects stubs so nothing touches disk, Keychain, `agy` or the real browser.
    init(
        limits: LimitCache,
        notBefore: [ProviderID: Date] = [:],
        saveLimits: @escaping (LimitCache) -> Void = { _ in },
        makeProviders: @escaping (LimitCache, @escaping @Sendable (GeminiAppProvider.Account) -> Void) -> [(any UsageProvider, TimeInterval)],
        runAntigravitySignIn: @escaping @Sendable (@escaping @Sendable (URL) -> Void) async -> Bool = { _ in false },
        openURL: @escaping @MainActor (URL) -> Void = { _ in },
        loadParts: @escaping @Sendable ([ProviderID: ProviderSnapshot]) async -> [String: [Gauge.Part]] = { _ in [:] }
    ) {
        self.isDemo = false
        self.limits = limits
        self.notBefore = notBefore
        self.saveLimits = saveLimits
        self.makeProviders = makeProviders
        self.runAntigravitySignIn = runAntigravitySignIn
        self.openURL = openURL
        self.loadParts = loadParts
        syncAntigravityState()
        setGauges(limits.gauges())
    }

    private static func defaultProviders(
        _ limits: LimitCache,
        onGeminiAccount: @escaping @Sendable (GeminiAppProvider.Account) -> Void
    ) -> [(any UsageProvider, TimeInterval)] {
        var providers: [(any UsageProvider, TimeInterval)] = [(ClaudeProvider(), 60), (AntigravityProvider(), 300)]
        if limits.usesGemini {
            providers.append((GeminiAppProvider(known: limits.geminiAccount, found: onGeminiAccount), 120))
        }
        return providers
    }

    private func syncAntigravityState() {
        antigravityNeedsSignIn = limits.problems[.antigravity] == Gauge.signIn
    }

    func setGauges(_ next: [Gauge]) {
        if gauges != next { gauges = next }
    }

    // MARK: Limits

    /// Asks only for readings that are old enough. Antigravity's takes about four seconds and starts
    /// Google's CLI, so it waits longest.
    func refreshLimits(only: Set<ProviderID>? = nil, force: Bool = false) {
        guard !isDemo else { return }
        setGauges(limits.gauges())
        let providers = makeProviders(limits) { account in
            Task { @MainActor in self.limits.geminiAccount = account }
        }
        let now = Date()
        for (provider, maxAge) in providers where !fetching.contains(provider.id) && only?.contains(provider.id) != false {
            let id = provider.id
            if !force {
                if let last = limits.snapshots[id]?.fetchedAt, now.timeIntervalSince(last) < maxAge { continue }
                if let wait = notBefore[id], now < wait { continue }
            }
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
                syncAntigravityState()
                saveLimits(limits)
                setGauges(limits.gauges())
                onReading(gauges)
                await estimateParts()
            }
        }
    }

    /// Runs `agy login` on user request, opens the sign-in link in the default browser while also
    /// holding it in memory for "Copy link", and refreshes Antigravity immediately on success.
    func signInAntigravity() {
        guard !isDemo, !isSigningInAntigravity else { return }
        isSigningInAntigravity = true
        antigravitySignInURL = nil
        let run = runAntigravitySignIn
        signInTask = Task { [weak self] in
            defer {
                self?.antigravitySignInURL = nil
                self?.isSigningInAntigravity = false
                self?.signInTask = nil
            }
            let ok = await run { [weak self] url in
                Task { @MainActor [weak self] in
                    guard let self, self.isSigningInAntigravity else { return }
                    self.antigravitySignInURL = url
                    self.openURL(url)
                }
            }
            guard ok, let self else { return }
            self.limits.problems[.antigravity] = nil
            self.notBefore[.antigravity] = nil
            self.syncAntigravityState()
            self.saveLimits(self.limits)
            self.setGauges(self.limits.gauges())
            self.refreshLimits(only: [.antigravity], force: true)
        }
    }

    func estimateParts() async {
        if let active = partsTask {
            partsNeedsRerun = true
            await active.value
            return
        }
        let task = Task { @MainActor in
            defer { partsTask = nil }
            repeat {
                partsNeedsRerun = false
                let snapshots = limits.snapshots
                guard !snapshots.isEmpty else { break }
                let load = loadParts
                let parts = await Task.detached(priority: .utility) {
                    await load(snapshots)
                }.value
                if parts != limits.parts {
                    limits.parts = parts
                    saveLimits(limits)
                    setGauges(limits.gauges())
                }
            } while partsNeedsRerun
        }
        partsTask = task
        await task.value
    }

    /// Gemini has no login of its own to read, only the browser's, so the user turns it on (ADR 0005).
    var usesGemini: Bool {
        // Through the gauges, which the views can observe, so the switch goes back off if macOS's question is declined.
        get { gauges.contains { $0.id == "gemini" } }
        set {
            guard !isDemo else { return }
            limits.usesGemini = newValue
            limits.snapshots[.gemini] = nil
            limits.problems[.gemini] = nil
            limits.geminiAccount = nil
            notBefore[.gemini] = nil
            saveLimits(limits)
            setGauges(limits.gauges())
            if newValue { refreshLimits() }
        }
    }

    /// A few words for the glance, and how long to wait before trying again.
    private static func explain(_ error: any Error) -> (String, TimeInterval) {
        switch error as? ProviderError {
        case .loginExpired, .notConfigured: (Gauge.signIn, 60)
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
    /// One graphic the glance can show.
    struct Source: Identifiable {
        var id: String
        var provider: ProviderID
        var name: String
    }

    static let sources = [
        Source(id: "claude", provider: .claude, name: "Claude"),
        Source(id: "gemini", provider: .gemini, name: "Gemini"),
        Source(id: "antigravity", provider: .antigravity, name: "Antigravity"),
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
        func limit(_ window: String, _ kind: Limit.Window, name: String? = nil) -> Limit {
            Self.limit(snapshots[source.provider], window: window, kind, name: name ?? source.name, id: "\(source.id).\(window)", now: now)
        }
        let fiveHour = limit("session", .fiveHour)
        var gauge = Gauge(
            id: source.id, name: source.name, fiveHour: fiveHour, week: limit("weekly", .week),
            parts: fiveHour.resetsAt != nil ? (parts?["\(source.id).session"] ?? []) : [],
            weekParts: parts?["\(source.id).weekly"] ?? [], problem: problems[source.provider])
        if source.provider == .antigravity {
            // Antigravity gives Claude an allowance of its own.
            gauge.others = [limit("third-party-weekly", .week, name: "Claude in Antigravity"), limit("third-party-session", .fiveHour, name: "Claude in Antigravity")]
        }
        // A failed refresh shouldn't hide a recent number.
        if let read = snapshots[source.provider]?.fetchedAt, now.timeIntervalSince(read) < 1800 { gauge.problem = nil }
        return gauge
    }

    private static func limit(_ snapshot: ProviderSnapshot?, window id: String, _ kind: Limit.Window, name: String, id limitID: String, now: Date) -> Limit {
        var limit = Limit(id: limitID, name: name, window: kind)
        guard let snapshot, let window = snapshot.windows.first(where: { $0.id == id }) else { return limit }
        // A five-hour window only starts with the next message, so once the old one is over nothing is
        // used. A week's old number is simply wrong, so show none until the next reading.
        if let resets = window.resetsAt, resets <= now {
            if kind == .fiveHour { limit.used = 0 }
            return limit
        }
        limit.used = window.usedPercent / 100
        limit.resetsAt = window.resetsAt
        guard let resets = window.resetsAt, let length = window.durationSeconds.map(TimeInterval.init), length > 0 else { return limit }
        let pace = 1 - resets.timeIntervalSince(snapshot.fetchedAt) / length
        if (0...1).contains(pace) { limit.pace = pace }
        // The first busy minutes of a window always look like trouble.
        if window.usedPercent >= (kind == .fiveHour ? 25 : 0), let out = window.runOutTime(asOf: snapshot.fetchedAt),
           window.runsOutBeforeReset(out), window.usedPercent - pace * 100 > LimitWindow.onPaceMargin {
            limit.runsOutAt = out
        }
        return limit
    }
}
