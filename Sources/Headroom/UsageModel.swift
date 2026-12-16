import AppKit
import Foundation
import Observation
import UsageCore

/// What the views show. Filled from the last saved readings at once, then refreshed when opened.
/// Nothing here runs on a timer.
@MainActor @Observable
final class UsageModel {
    private(set) var gauges: [Gauge] = []
    var visibleGauges: [Gauge] {
        let prefs = Preferences.shared
        let order = prefs.gaugeOrder
        let filtered = gauges.filter { !prefs.hiddenGauges.contains($0.id) }
        let ordered = order.isEmpty ? filtered : filtered.inOrder { a, b in
            let ia = order.firstIndex(of: a.id) ?? Int.max
            let ib = order.firstIndex(of: b.id) ?? Int.max
            return ia < ib
        }
        return Array(ordered.prefix(LimitCache.maxVisibleGauges))
    }
    private(set) var dashboard: DashboardData?
    /// 0...1 while the first import reads all the history there is.
    private(set) var importProgress: Double?
    private(set) var isReadingHistory = false
    private(set) var gemini = GeminiState.off
    private(set) var problems: [ProviderID: ReadingProblem] = [:]
    private(set) var knownProviders: Set<ProviderID> = []
    private(set) var antigravityNeedsSignIn = false
    private(set) var isSigningInAntigravity = false
    /// Signed out, with a command here that signs in.
    private(set) var signInCommands: [ProviderID: [String]] = [:]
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

    @ObservationIgnored let isDemo: Bool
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
    @ObservationIgnored private let hasIncident: @Sendable (ProviderID) async -> Bool
    @ObservationIgnored private let findSignIn: (ProviderID) -> [String]?
    @ObservationIgnored private let runInTerminal: @MainActor ([String], @escaping @MainActor () -> Void) -> Void
    @ObservationIgnored private let loadParts: @Sendable (ProviderSnapshot, LimitCache.Source) async -> [String: [Gauge.Part]]
    @ObservationIgnored private let forgetGemini: () -> Void

    init(isDemo: Bool) {
        self.isDemo = isDemo
        self.saveLimits = { $0.save() }
        self.makeProviders = Self.defaultProviders
        self.runAntigravitySignIn = { onURL in await AntigravityProvider.signIn(onURL: onURL) }
        self.openURL = { NSWorkspace.shared.open($0) }
        self.hasIncident = { await ServiceStatus.hasIncident($0) }
        self.findSignIn = { $0.signInCommand }
        self.runInTerminal = { TerminalSignIn.run($0, onEnd: $1) }
        self.loadParts = { await DashboardLoader.parts(of: $0, source: $1) }
        self.forgetGemini = GeminiSession.forget
        if isDemo {
            limits = LimitCache()
            setGauges(Snapshot.sampleGauges(Date()))
            dashboard = Snapshot.sampleDashboard(Date(), range: range)
        } else {
            limits = LimitCache.load()
            syncSignIns()
            setGauges(currentGauges())
        }
    }

    /// For snapshots.
    init(showing gauges: [Gauge], gemini: GeminiState = .off, problems: [ProviderID: ReadingProblem] = [:]) {
        isDemo = true
        self.gemini = gemini
        self.problems = problems
        self.antigravityNeedsSignIn = problems[.antigravity]?.reason == .signedOut
        if problems[.claude]?.reason == .signedOut { signInCommands = [.claude: ["claude"]] }
        limits = LimitCache()
        saveLimits = { _ in }
        makeProviders = { _, _ in [] }
        runAntigravitySignIn = { _ in false }
        openURL = { _ in }
        hasIncident = { _ in false }
        findSignIn = { _ in nil }
        runInTerminal = { _, _ in }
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
        hasIncident: @escaping @Sendable (ProviderID) async -> Bool = { _ in false },
        findSignIn: @escaping (ProviderID) -> [String]? = { _ in nil },
        runInTerminal: @escaping @MainActor ([String], @escaping @MainActor () -> Void) -> Void = { _, _ in },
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
        self.hasIncident = hasIncident
        self.findSignIn = findSignIn
        self.runInTerminal = runInTerminal
        self.loadParts = loadParts
        self.forgetGemini = forgetGemini
        syncSignIns()
        setGauges(currentGauges())
    }

    private static func defaultProviders(
        _ limits: LimitCache,
        onGeminiAccount: @escaping @Sendable (GeminiAppProvider.Account) -> Void
    ) -> [(any UsageProvider, TimeInterval)] {
        let shown = Preferences.shared.shownGauges
        let cursorOptedIn = shown.contains("cursor")
        let copilotOptedIn = shown.contains("copilot")
        var providers: [(any UsageProvider, TimeInterval)] = [
            (ClaudeProvider(), 60),
            (CodexProvider(), 60),
            (AntigravityProvider(), 300),
            (CursorProvider(isOptedIn: { cursorOptedIn }), 60),
            (CopilotProvider(isOptedIn: { copilotOptedIn }), 60),
            (GrokProvider(), 60),
        ]
        if limits.usesGemini {
            let gemini: any UsageProvider = limits.geminiUsesBrowser == true ? GeminiAppProvider(known: limits.geminiAccount, found: onGeminiAccount) : GeminiSessionProvider()
            providers.append((gemini, 120))
        }
        return providers
    }

    private func syncSignIns() {
        if problems != limits.problems { problems = limits.problems }
        let known = limits.knownProviders
        if knownProviders != known { knownProviders = known }
        antigravityNeedsSignIn = limits.problems[.antigravity]?.reason == .signedOut
        let signedOut = limits.problems.filter { $0.value.reason == .signedOut }.keys
        let commands = Dictionary(uniqueKeysWithValues: signedOut.compactMap { id in findSignIn(id).map { (id, $0) } })
        if signInCommands != commands { signInCommands = commands }
        gemini = !limits.usesGemini ? .off
            : limits.geminiUsesBrowser == true ? .browser
            : limits.problems[.gemini]?.reason == .signedOut ? .signedOut
            : .signedIn(limits.geminiEmail)
    }

    private func currentGauges(now: Date = Date()) -> [Gauge] {
        let prefs = Preferences.shared
        return limits.gauges(now: now, hidden: prefs.hiddenGauges, shown: prefs.shownGauges, order: prefs.gaugeOrder)
    }

    func setGauges(_ next: [Gauge]) {
        if gauges != next { gauges = next }
    }

    // MARK: Providers & Settings

    var orderedSources: [LimitCache.Source] {
        LimitCache.orderedSources(order: Preferences.shared.gaugeOrder)
    }

    /// Providers found on this Mac (now or previously) or explicitly enabled.
    var foundSources: [LimitCache.Source] {
        orderedSources.filter(isSourceInPrimaryList)
    }

    /// Providers never found on this Mac and not enabled, shown compactly in Settings.
    var otherSources: [LimitCache.Source] {
        orderedSources.filter { !isSourceInPrimaryList($0) }
    }

    var enabledSourceCount: Int {
        orderedSources.count(where: isProviderEnabled)
    }

    func isSourceInPrimaryList(_ source: LimitCache.Source) -> Bool {
        if isDemo {
            return gauges.contains { $0.id == source.id } || (source.provider == .gemini && gemini != .off)
        }
        if source.provider == .gemini { return gemini != .off }
        return knownProviders.contains(source.provider) || Preferences.shared.shownGauges.contains(source.id)
    }

    func isProviderEnabled(_ source: LimitCache.Source) -> Bool {
        let prefs = Preferences.shared
        if isDemo {
            return isSourceInPrimaryList(source) && !prefs.hiddenGauges.contains(source.id)
        }
        if source.provider == .gemini { return gemini != .off && !prefs.hiddenGauges.contains(source.id) }
        if prefs.hiddenGauges.contains(source.id) { return false }
        if prefs.shownGauges.contains(source.id) { return true }
        return knownProviders.contains(source.provider)
    }

    func setProviderEnabled(_ source: LimitCache.Source, _ on: Bool) {
        let prefs = Preferences.shared
        if source.provider == .gemini {
            if on {
                prefs.hiddenGauges.remove(source.id)
                signInGemini()
            } else {
                turnOffGemini()
            }
            return
        }
        if on {
            prefs.hiddenGauges.remove(source.id)
            prefs.shownGauges.insert(source.id)
        } else {
            prefs.shownGauges.remove(source.id)
            prefs.hiddenGauges.insert(source.id)
        }
        guard !isDemo else { return }
        setGauges(currentGauges())
        if on { refreshLimits(only: [source.provider], force: true) }
    }

    /// Gives a provider the place of another in the primary Settings list. Those in between close up.
    func moveProvider(_ id: String, to other: String) {
        var found = foundSources.map(\.id)
        guard let from = found.firstIndex(of: id), let to = found.firstIndex(of: other), from != to else { return }
        found.insert(found.remove(at: from), at: to)
        Preferences.shared.gaugeOrder = found + otherSources.map(\.id)
        guard !isDemo else { return }
        setGauges(currentGauges())
        refreshLimits()
    }

    /// Cheap, stat-only provider detection. Never prompts or launches a CLI.
    func detectProviders() {
        guard !isDemo else { return }
        let providers = makeProviders(limits) { _ in }
        detectProviders(using: providers)
    }

    private func detectProviders(
        using providers: [(any UsageProvider, TimeInterval)],
        only: Set<ProviderID>? = nil,
        skipFoundCursor: Bool = false
    ) {
        let oldDetected = limits.detected
        let oldEverFound = limits.everFound
        for (provider, _) in providers where provider.id != .gemini && only?.contains(provider.id) != false {
            if skipFoundCursor && provider.id == .cursor && limits.detected.contains(.cursor) { continue }
            if provider.isConfigured() {
                limits.detected.insert(provider.id)
                limits.everFound.insert(provider.id)
            } else {
                limits.detected.remove(provider.id)
            }
        }
        if limits.detected != oldDetected || limits.everFound != oldEverFound {
            syncSignIns()
            saveLimits(limits)
            setGauges(currentGauges())
        }
    }

    // MARK: Limits

    /// Asks only for readings that are old enough. Antigravity's takes about four seconds and starts
    /// Google's CLI, so it waits longest.
    func refreshLimits(only: Set<ProviderID>? = nil, force: Bool = false) {
        guard !isDemo else { return }
        let rounds = rounds
        let providers = makeProviders(limits) { account in
            Task { @MainActor in if self.rounds[.gemini] == rounds[.gemini] { self.limits.geminiAccount = account } }
        }
        detectProviders(using: providers, only: only, skipFoundCursor: only == nil)
        setGauges(currentGauges())
        if visibleGauges.count == 1, limits.parts == nil, partsTask == nil {
            Task { await estimateParts() }
        }
        let visibleIDs = Set(visibleGauges.map(\.id))
        let now = Date()
        for (provider, maxAge) in providers where !fetching.contains(provider.id) && only?.contains(provider.id) != false {
            let id = provider.id
            if !force {
                guard visibleIDs.contains(id.rawValue) else { continue }
                if let last = limits.snapshots[id]?.fetchedAt, now.timeIntervalSince(last) < maxAge { continue }
                if let wait = notBefore[id], now < wait { continue }
            }
            fetching.insert(id)
            let hasIncident = hasIncident
            Task {
                let (result, isOutage) = await Task.detached(priority: .userInitiated) { () -> (Result<ProviderSnapshot, any Error>, Bool) in
                    do { return (.success(try await provider.fetch()), false) } catch {
                        guard case let ProviderError.httpStatus(code) = error, code >= 500 else { return (.failure(error), false) }
                        return (.failure(error), await hasIncident(id))
                    }
                }.value
                fetching.remove(id)
                // Read with a sign-in that has been replaced since.
                if self.rounds[id] != rounds[id] { return refreshLimits(only: [id], force: id == .antigravity) }
                switch result {
                case let .success(snapshot):
                    limits.snapshots[id] = snapshot
                    limits.everFound.insert(id)
                    limits.problems[id] = nil
                    notBefore[id] = nil
                case .failure(ProviderError.notConfigured) where id == .gemini:
                    // No browser login, or the user said no to macOS's question. Don't ask again by ourselves.
                    limits.usesGemini = false
                case let .failure(error):
                    var (problem, wait) = Self.explain(error)
                    if isOutage { problem.reason = .outage }
                    limits.problems[id] = problem
                    notBefore[id] = Date().addingTimeInterval(wait)
                }
                syncSignIns()
                saveLimits(limits)
                setGauges(currentGauges())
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
                    setGauges(currentGauges())
                }
            } while partsNeedsRerun
        }
        partsTask = task
        await task.value
    }

    /// Opens the provider's own sign-in in Terminal, then reads its limits again.
    func signInWithTerminal(_ id: ProviderID) {
        guard !isDemo, let command = signInCommands[id] else { return }
        runInTerminal(command) { [weak self] in
            guard let self else { return }
            self.rounds[id, default: 0] += 1
            self.notBefore[id] = nil
            self.refreshLimits(only: [id], force: true)
        }
    }

    /// Grants consent to read Cursor's Keychain key and refreshes its limits right away.
    func allowCursorKeychain() {
        guard !isDemo else { return }
        Preferences.shared.hiddenGauges.remove("cursor")
        Preferences.shared.shownGauges.insert("cursor")
        notBefore[.cursor] = nil
        limits.problems[.cursor] = nil
        syncSignIns()
        setGauges(currentGauges())
        refreshLimits(only: [.cursor], force: true)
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
            self.setGauges(self.currentGauges())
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
        setGauges(currentGauges())
        if on { refreshLimits(only: [.gemini]) }
    }

    /// Maps a provider error to a typed, safe-to-report problem and a retry wait.
    static func explain(_ error: any Error, now: Date = Date()) -> (ReadingProblem, TimeInterval) {
        switch error as? ProviderError {
        case .notInstalled:
            return (ReadingProblem(.notInstalled, detail: "CLI not found"), 300)
        case .notConfigured:
            return (ReadingProblem(.signedOut, detail: "no login"), 60)
        case .apiKeyOnly:
            return (ReadingProblem(.apiKeyOnly, detail: "API key only"), 300)
        case .keychainConsentRequired:
            return (ReadingProblem(.needsConsent, detail: "encrypted login"), 300)
        case .keychainDenied:
            return (ReadingProblem(.keychainDenied, detail: "Cursor Safe Storage"), 300)
        case let .noPlan(tag):
            return (ReadingProblem(.noPlan, detail: tag), 300)
        case .loginExpired:
            return (ReadingProblem(.signedOut, detail: "login expired"), 60)
        case let .unauthorized(status):
            return (ReadingProblem(.signedOut, detail: "HTTP \(status)"), 60)
        case let .rateLimited(after):
            let wait = max(after ?? 0, 300)
            let retryAt = after.flatMap { $0 > 0 ? now.addingTimeInterval(max($0, 300)) : nil }
            return (ReadingProblem(.rateLimited, retryAt: retryAt, detail: "HTTP 429"), wait)
        case let .network(tag):
            return (ReadingProblem(.offline, detail: tag), 15)
        case let .unexpectedFormat(tag):
            return (ReadingProblem(.badFormat, detail: tag), 120)
        case let .httpStatus(code):
            return (ReadingProblem(.unavailable, detail: "HTTP \(code)"), 120)
        case let .cliFailed(tag):
            return (ReadingProblem(.unavailable, detail: tag), 120)
        case .unexpected, nil:
            return (ReadingProblem(.unavailable, detail: "unexpected error"), 120)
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
        var isBeta = false
    }

    /// The 400pt glance fits 3 full 110pt gauges cleanly without shrinking rings or clipping reset times.
    static let maxVisibleGauges = 3

    static let sources = [
        Source(id: "claude", provider: .claude, name: "Claude"),
        Source(id: "codex", provider: .codex, name: "Codex", isBeta: true),
        Source(id: "gemini", provider: .gemini, name: "Gemini"),
        Source(id: "antigravity", provider: .antigravity, name: "Antigravity"),
        Source(id: "cursor", provider: .cursor, name: "Cursor", isBeta: true),
        Source(id: "copilot", provider: .copilot, name: "Copilot", isBeta: true),
        Source(id: "grok", provider: .grok, name: "Grok", isBeta: true),
    ]

    var snapshots: [ProviderID: ProviderSnapshot] = [:]
    var problems: [ProviderID: ReadingProblem] = [:]
    /// Providers found by the latest cheap filesystem check.
    var detected: Set<ProviderID> = []
    /// Providers ever found on this Mac, so signing out keeps their gauge visible with "Sign in".
    var everFound: Set<ProviderID> = []
    var usesGemini = false
    var geminiAccount: GeminiAppProvider.Account?
    /// The browser's login instead of the app's own.
    var geminiUsesBrowser: Bool?
    var geminiEmail: String?
    /// Optional so that a file from an older version still loads.
    var parts: [String: [Gauge.Part]]?

    init() {}

    private enum CodingKeys: String, CodingKey {
        case snapshots, problems, detected, everFound, usesGemini, geminiAccount, geminiUsesBrowser, geminiEmail
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        snapshots = try c.decodeIfPresent([ProviderID: ProviderSnapshot].self, forKey: .snapshots) ?? [:]
        problems = try c.decodeIfPresent([ProviderID: ReadingProblem].self, forKey: .problems) ?? [:]
        detected = try c.decodeIfPresent(Set<ProviderID>.self, forKey: .detected) ?? []
        everFound = try c.decodeIfPresent(Set<ProviderID>.self, forKey: .everFound) ?? []
        usesGemini = try c.decodeIfPresent(Bool.self, forKey: .usesGemini) ?? false
        geminiAccount = try c.decodeIfPresent(GeminiAppProvider.Account.self, forKey: .geminiAccount)
        geminiUsesBrowser = try c.decodeIfPresent(Bool.self, forKey: .geminiUsesBrowser)
        geminiEmail = try c.decodeIfPresent(String.self, forKey: .geminiEmail)
    }

    var knownProviders: Set<ProviderID> {
        var known = detected.union(everFound).union(snapshots.keys)
        if usesGemini { known.insert(.gemini) } else { known.remove(.gemini) }
        return known
    }

    static func orderedSources(order: [String]) -> [Source] {
        var result: [Source] = []
        var seen: Set<String> = []
        for id in order {
            if let source = sources.first(where: { $0.id == id }), seen.insert(id).inserted {
                result.append(source)
            }
        }
        for source in sources where seen.insert(source.id).inserted {
            result.append(source)
        }
        return result
    }

    func isEnabled(_ source: Source, hidden: Set<String> = [], shown: Set<String> = []) -> Bool {
        if source.provider == .gemini { return usesGemini && !hidden.contains(source.id) }
        if hidden.contains(source.id) { return false }
        if shown.contains(source.id) { return true }
        return knownProviders.contains(source.provider)
    }

    private static let url = Paths.appSupport.appendingPathComponent("limits.json")

    static var isSaved: Bool { FileManager.default.fileExists(atPath: url.path) }

    static func load() -> LimitCache {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(LimitCache.self, from: $0) } ?? LimitCache()
    }

    func save() {
        try? FileManager.default.createDirectory(at: Paths.appSupport, withIntermediateDirectories: true)
        try? JSONEncoder().encode(self).write(to: Self.url, options: .atomic)
    }

    func gauges(now: Date = Date(), hidden: Set<String> = [], shown: Set<String> = [], order: [String] = []) -> [Gauge] {
        // Only providers found on this Mac (now or before) or explicitly chosen in Settings.
        Self.orderedSources(order: order)
            .filter { isEnabled($0, hidden: hidden, shown: shown) }
            .map { gauge($0, now: now) }
    }

    private func gauge(_ source: Source, now: Date) -> Gauge {
        let snapshot = snapshots[source.provider]
        let mainWindows = (snapshot?.windows ?? [])
            .filter { !$0.isModelSpecific }
            .inOrder { ($0.durationSeconds ?? .max) < ($1.durationSeconds ?? .max) }

        let primary: Limit
        let secondary: Limit
        let present: Set<Limit.Window>
        if mainWindows.count >= 2, let snapshot {
            primary = Self.limit(snapshot, window: mainWindows[0], name: source.name, id: "\(source.id).\(mainWindows[0].id)", now: now, mainWindowCount: mainWindows.count)
            secondary = Self.limit(snapshot, window: mainWindows[1], name: source.name, id: "\(source.id).\(mainWindows[1].id)", now: now, mainWindowCount: mainWindows.count)
            present = [.fiveHour, .week]
        } else if mainWindows.count == 1, let snapshot {
            let only = Self.limit(snapshot, window: mainWindows[0], name: source.name, id: "\(source.id).\(mainWindows[0].id)", now: now, mainWindowCount: 1)
            if only.window == .week {
                primary = Limit(id: "\(source.id).session", name: source.name, window: .fiveHour)
                secondary = only
                present = [.week]
            } else {
                primary = only
                secondary = Limit(id: "\(source.id).weekly", name: source.name, window: .week)
                present = [.fiveHour]
            }
        } else {
            primary = Limit(id: "\(source.id).session", name: source.name, window: .fiveHour)
            secondary = Limit(id: "\(source.id).weekly", name: source.name, window: .week)
            present = [.fiveHour, .week]
        }
        var gauge = Gauge(
            id: source.id, name: source.name, fiveHour: primary, week: secondary,
            parts: primary.resetsAt != nil ? (parts?[primary.id] ?? []) : [],
            weekParts: secondary.resetsAt != nil ? (parts?[secondary.id] ?? []) : [],
            problem: problems[source.provider], fetchedAt: snapshot?.fetchedAt, windows: present)
        if source.provider == .antigravity {
            // Antigravity gives Claude an allowance of its own.
            func named(_ windowID: String, _ kind: Limit.Window) -> Limit {
                if let snapshot, let w = snapshot.windows.first(where: { $0.id == windowID }) {
                    return Self.limit(snapshot, window: w, name: "Claude in Antigravity", id: "\(source.id).\(windowID)", now: now)
                }
                return Limit(id: "\(source.id).\(windowID)", name: "Claude in Antigravity", window: kind)
            }
            gauge.others = [named("third-party-weekly", .week), named("third-party-session", .fiveHour)]
        }
        // A failed refresh shouldn't hide a recent number.
        if let read = snapshot?.fetchedAt, now.timeIntervalSince(read) < 1800 { gauge.problem = nil }
        return gauge
    }

    private static func limit(
        _ snapshot: ProviderSnapshot, window: LimitWindow, name: String, id limitID: String, now: Date, mainWindowCount: Int = 1
    ) -> Limit {
        let isMonthly = window.id == "monthly" || snapshot.provider == .copilot
        let isLong = (window.durationSeconds ?? 0) >= 86400 || window.kind == .weekly || isMonthly || snapshot.provider == .grok
        let kind: Limit.Window = isLong ? .week : .fiveHour
        let fitsCalendarMonth = window.durationSeconds.map { (28 * 86400 - 3600)...(31 * 86400 + 3600) ~= $0 } ?? true
        let label: String = if snapshot.provider == .copilot && mainWindowCount >= 2 {
            window.title
        } else if isMonthly && fitsCalendarMonth {
            "Month"
        } else {
            When.windowLabel(durationSeconds: window.durationSeconds)
        }
        var limit = Limit(id: limitID, name: name, window: kind, label: label)
        // A short window only starts with the next message, so once the old one is over nothing is
        // used. A multi-day window's old number is simply wrong, so show none until the next reading.
        if let resets = window.resetsAt, resets <= now {
            if kind == .fiveHour { limit.used = 0 }
            return limit
        }
        limit.used = window.usedPercent / 100
        limit.resetsAt = window.resetsAt
        guard let resets = window.resetsAt, let length = window.durationSeconds.map(TimeInterval.init), length > 0 else { return limit }
        let pace = 1 - resets.timeIntervalSince(snapshot.fetchedAt) / length
        if (0...1).contains(pace) { limit.pace = pace }
        // The first busy minutes of a short window always look like trouble.
        if window.usedPercent >= (kind == .fiveHour ? 25 : 0), let out = window.runOutTime(asOf: snapshot.fetchedAt),
           out > now, window.runsOutBeforeReset(out), window.usedPercent - pace * 100 > LimitWindow.onPaceMargin {
            limit.runsOutAt = out
        }
        return limit
    }
}
