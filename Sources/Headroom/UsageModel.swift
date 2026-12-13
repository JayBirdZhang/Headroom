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
    private(set) var isReadingHistory = false
    private(set) var gemini = GeminiState.off
    private(set) var antigravityNeedsSignIn = false
    private(set) var isSigningInAntigravity = false
    @ObservationIgnored private var isSigningInGemini = false
    /// Goes up with every change of login, so a reading that started before it can be told apart.
    @ObservationIgnored private var rounds: [ProviderID: Int] = [:]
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
    /// Off in tests: an import reads this Mac's real logs.
    @ObservationIgnored private var readsHistory = true
    @ObservationIgnored private var importing: Task<Void, Never>?
    @ObservationIgnored private var partsTask: Task<Void, Never>?
    @ObservationIgnored private var partsNeedsRerun = false
    @ObservationIgnored private var signInTask: Task<Void, Never>?
    @ObservationIgnored private let saveLimits: (LimitCache) -> Void
    @ObservationIgnored private let makeProviders: (LimitCache, @escaping @Sendable (GeminiAppProvider.Account) -> Void) -> [(any UsageProvider, TimeInterval)]
    @ObservationIgnored private let runAntigravitySignIn: @Sendable (@escaping @Sendable (URL) -> Void) async -> Bool
    @ObservationIgnored private let openURL: @MainActor (URL) -> Void
    @ObservationIgnored private let loadParts: @Sendable (ProviderSnapshot, LimitCache.Source) async -> [String: [Gauge.Part]]
    @ObservationIgnored private let forgetGemini: () -> Void

    init(isDemo: Bool) {
        self.isDemo = isDemo
        self.saveLimits = { $0.save() }
        self.makeProviders = Self.defaultProviders
        self.runAntigravitySignIn = { onURL in await AntigravityProvider.signIn(onURL: onURL) }
        self.openURL = { NSWorkspace.shared.open($0) }
        self.loadParts = { await DashboardLoader.parts(of: $0, source: $1) }
        self.forgetGemini = GeminiSession.forget
        if isDemo {
            limits = LimitCache()
            setGauges(Snapshot.sampleGauges(Date()))
            dashboard = Snapshot.sampleDashboard(Date(), range: range)
        } else {
            limits = LimitCache.load()
            syncSignIns()
            setGauges(limits.gauges())
        }
    }

    /// For snapshots.
    init(showing gauges: [Gauge], gemini: GeminiState = .off) {
        isDemo = true
        self.gemini = gemini
        limits = LimitCache()
        saveLimits = { _ in }
        makeProviders = { _, _ in [] }
        runAntigravitySignIn = { _ in false }
        openURL = { _ in }
        loadParts = { _, _ in [:] }
        forgetGemini = {}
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
        loadParts: @escaping @Sendable (ProviderSnapshot, LimitCache.Source) async -> [String: [Gauge.Part]] = { _, _ in [:] },
        forgetGemini: @escaping () -> Void = {}
    ) {
        self.isDemo = false
        self.readsHistory = false
        self.limits = limits
        self.notBefore = notBefore
        self.saveLimits = saveLimits
        self.makeProviders = makeProviders
        self.runAntigravitySignIn = runAntigravitySignIn
        self.openURL = openURL
        self.loadParts = loadParts
        self.forgetGemini = forgetGemini
        syncSignIns()
        setGauges(limits.gauges())
    }

    private static func defaultProviders(
        _ limits: LimitCache,
        onGeminiAccount: @escaping @Sendable (GeminiAppProvider.Account) -> Void
    ) -> [(any UsageProvider, TimeInterval)] {
        var providers: [(any UsageProvider, TimeInterval)] = [(ClaudeProvider(), 60), (AntigravityProvider(), 300)]
        if limits.usesGemini {
            let gemini: any UsageProvider = limits.geminiUsesBrowser == true ? GeminiAppProvider(known: limits.geminiAccount, found: onGeminiAccount) : GeminiSessionProvider()
            providers.append((gemini, 120))
        }
        return providers
    }

    private func syncSignIns() {
        antigravityNeedsSignIn = limits.problems[.antigravity] == Gauge.signIn
        gemini = !limits.usesGemini ? .off
            : limits.geminiUsesBrowser == true ? .browser
            : limits.problems[.gemini] == Gauge.signIn ? .signedOut
            : .signedIn(limits.geminiEmail)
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
        if visibleGauges.count == 1, limits.parts == nil, partsTask == nil {
            Task { await estimateParts() }
        }
        let rounds = rounds
        let providers = makeProviders(limits) { account in
            Task { @MainActor in if self.rounds[.gemini] == rounds[.gemini] { self.limits.geminiAccount = account } }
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
                // Read with a sign-in that has been replaced since.
                if self.rounds[id] != rounds[id] { return refreshLimits(only: [id], force: id == .antigravity) }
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
                syncSignIns()
                saveLimits(limits)
                setGauges(limits.gauges())
                onReading(gauges)
                await estimateParts()
            }
        }
    }

    /// Estimates per-model shares only when a single provider is visible, off the main thread.
    func estimateParts() async {
        guard !isDemo, visibleGauges.count == 1 else { return }
        if let active = partsTask {
            partsNeedsRerun = true
            await active.value
            return
        }
        let task = Task { @MainActor in
            defer { partsTask = nil }
            repeat {
                partsNeedsRerun = false
                let visible = visibleGauges
                guard visible.count == 1,
                      let source = LimitCache.sources.first(where: { $0.id == visible[0].id }),
                      let snapshot = limits.snapshots[source.provider]
                else { break }
                let load = loadParts
                let parts = await Task.detached(priority: .utility) { await load(snapshot, source) }.value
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
            self.rounds[.antigravity, default: 0] += 1
            self.limits.problems[.antigravity] = nil
            self.notBefore[.antigravity] = nil
            self.syncSignIns()
            self.saveLimits(self.limits)
            self.setGauges(self.limits.gauges())
            self.refreshLimits(only: [.antigravity], force: true)
        }
    }

    /// Gemini has no login on this Mac to read, so the user makes one, or lends the browser's (ADR 0005).
    enum GeminiState: Equatable { case off, signedOut, signedIn(String?), browser }

    /// Opens Google's sign-in page in a window of the app.
    func signInGemini() {
        guard !isDemo, !isSigningInGemini else { return }
        isSigningInGemini = true
        Task {
            switch await GeminiSignIn.run() {
            case let .signedIn(session, snapshot):
                if (try? session.save()) != nil { setGemini(on: true, email: session.email, snapshot: snapshot) }
            case .useBrowser: useBrowserForGemini()
            case .cancelled: break
            }
            isSigningInGemini = false
        }
    }

    /// Google's CLI would go on waiting for a sign-in nobody can finish.
    func cancelSignIn() { signInTask?.cancel() }

    func useBrowserForGemini() { setGemini(on: true, usesBrowser: true) }
    func turnOffGemini() { setGemini(on: false) }

    private func setGemini(on: Bool, usesBrowser: Bool = false, email: String? = nil, snapshot: ProviderSnapshot? = nil) {
        guard !isDemo else { return }
        rounds[.gemini, default: 0] += 1
        if snapshot == nil { forgetGemini() }
        limits.usesGemini = on
        limits.geminiUsesBrowser = usesBrowser
        limits.geminiEmail = email
        limits.snapshots[.gemini] = snapshot
        limits.problems[.gemini] = nil
        limits.geminiAccount = nil
        notBefore[.gemini] = nil
        syncSignIns()
        saveLimits(limits)
        setGauges(limits.gauges())
        if on { refreshLimits() }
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
        guard !isDemo, readsHistory, importing == nil else { return }
        let last = UserDefaults.standard.object(forKey: "historyReadAt") as? Date
        guard last.map({ Date().timeIntervalSince($0) > 300 }) ?? true else { return }
        readHistory()
    }

    func openDashboard() {
        guard !isDemo else { return }
        if dashboard == nil { isReadingHistory = true }
        Task {
            await loadDashboard()
            if importing == nil { readHistory() }
        }
    }

    /// Reading runs in a child process, so its memory goes back to the system when it ends.
    private func readHistory() {
        isReadingHistory = true
        importing = Task {
            let succeeded = await HistoryImport.run { done in self.importProgress = done }
            if succeeded { UserDefaults.standard.set(Date(), forKey: "historyReadAt") }
            importProgress = nil
            isReadingHistory = false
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
        if range == self.range, isDashboardOpen {
            dashboard = data
            if importing == nil { isReadingHistory = false }
        }
    }
}

/// The last readings, kept on disk so the glance has numbers the moment it opens.
/// Percentages, reset times and the name of the Gemini account: no logins.
struct LimitCache: Codable {
    /// One graphic the glance can show.
    struct Source: Identifiable, Sendable {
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
    /// The browser's login instead of the app's own.
    var geminiUsesBrowser: Bool?
    var geminiEmail: String?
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
        let fiveHour = limit("session", .fiveHour), week = limit("weekly", .week)
        var gauge = Gauge(
            id: source.id, name: source.name, fiveHour: fiveHour, week: week,
            parts: fiveHour.resetsAt != nil ? (parts?["\(source.id).session"] ?? []) : [],
            weekParts: week.resetsAt != nil ? (parts?["\(source.id).weekly"] ?? []) : [],
            problem: problems[source.provider])
        if let snapshot = snapshots[source.provider] {
            var present: Set<Limit.Window> = []
            if snapshot.windows.contains(where: { $0.id == "session" }) { present.insert(.fiveHour) }
            if snapshot.windows.contains(where: { $0.id == "weekly" }) { present.insert(.week) }
            if !present.isEmpty { gauge.windows = present }
        }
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
           out > now, window.runsOutBeforeReset(out), window.usedPercent - pace * 100 > LimitWindow.onPaceMargin {
            limit.runsOutAt = out
        }
        return limit
    }
}
