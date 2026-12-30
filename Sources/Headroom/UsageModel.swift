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
        return LimitCache.fitting(ordered, grouped: prefs.groupsAccounts)
    }
    private(set) var dashboard: DashboardData?
    /// 0...1 while the first import reads all the history there is.
    private(set) var importProgress: Double?
    private(set) var isReadingHistory = false
    private(set) var gemini = GeminiState.off
    private(set) var problems: [ProviderID: ReadingProblem] = [:]
    /// The same for added logins, by gauge id (ADR 0020).
    private(set) var accountProblems: [String: ReadingProblem] = [:]
    private(set) var knownProviders: Set<ProviderID> = []
    private(set) var antigravityNeedsSignIn = false
    private(set) var isSigningInAntigravity = false
    /// Signed out, with a command here that signs in.
    private(set) var signInCommands: [ProviderID: [String]] = [:]
    @ObservationIgnored private var isSigningInGemini = false
    /// Goes up with every change of login, so a reading that started before it can be told apart. By gauge id.
    @ObservationIgnored private var rounds: [String: Int] = [:]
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
    /// By gauge id: a provider's first login by its own, an added one by the account's.
    @ObservationIgnored private var fetching: Set<String> = []
    @ObservationIgnored private var notBefore: [String: Date] = [:]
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
    /// The first Gemini login's session, as something that puts it back.
    @ObservationIgnored private let holdGemini: () -> (() -> Void)?
    /// What ⌘Z in Settings brings back, the latest last.
    private var removals: [Removal] = []
    @ObservationIgnored private let forgetHistory: (String) -> Void
    @ObservationIgnored private let makeAccountProvider: (Account) -> (any UsageProvider)?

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
        self.holdGemini = { GeminiSession.saved().map { session in { try? session.save() } } }
        self.forgetHistory = isDemo ? { _ in } : { UsageStore.removeFiles(at: UsageStore.accountPath($0, beside: HistoryImport.mainStoreURL)) }
        self.makeAccountProvider = { $0.makeProvider() }
        if isDemo {
            limits = LimitCache()
            setGauges(Snapshot.sampleGauges(Date()))
            dashboard = Snapshot.sampleDashboard(Date(), range: range)
        } else {
            limits = LimitCache.load()
            syncSignIns()
            setGauges(currentGauges())
            // Left over if the app ended before Settings closed.
            forgetRemoved()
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
        holdGemini = { nil }
        forgetHistory = { _ in }
        makeAccountProvider = { _ in nil }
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
        forgetGemini: @escaping () -> Void = {},
        holdGemini: @escaping () -> (() -> Void)? = { nil },
        makeAccountProvider: @escaping (Account) -> (any UsageProvider)? = { _ in nil },
        forgetHistory: @escaping (String) -> Void = { _ in }
    ) {
        self.isDemo = false
        self.readsHistory = false
        self.limits = limits
        self.notBefore = Dictionary(uniqueKeysWithValues: notBefore.map { ($0.key.rawValue, $0.value) })
        self.makeAccountProvider = makeAccountProvider
        self.saveLimits = saveLimits
        self.makeProviders = makeProviders
        self.runAntigravitySignIn = runAntigravitySignIn
        self.openURL = openURL
        self.hasIncident = hasIncident
        self.findSignIn = findSignIn
        self.runInTerminal = runInTerminal
        self.loadParts = loadParts
        self.forgetGemini = forgetGemini
        self.holdGemini = holdGemini
        self.forgetHistory = forgetHistory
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
        let accountProblems = limits.accounts.compactMapValues(\.problem)
        if self.accountProblems != accountProblems { self.accountProblems = accountProblems }
        gemini = !limits.usesGemini ? .off
            : limits.geminiUsesBrowser == true ? .browser
            : limits.problems[.gemini]?.reason == .signedOut ? .signedOut
            : .signedIn(limits.geminiEmail)
    }

    private func currentGauges(now: Date = Date()) -> [Gauge] {
        let prefs = Preferences.shared
        return limits.gauges(
            now: now, hidden: prefs.hiddenGauges, shown: prefs.shownGauges, order: prefs.gaugeOrder,
            accounts: prefs.accounts, names: prefs.gaugeNames)
    }

    func setGauges(_ next: [Gauge]) {
        if gauges != next { gauges = next }
    }

    // MARK: Providers & Settings

    var orderedSources: [LimitCache.Source] {
        let prefs = Preferences.shared
        return LimitCache.orderedSources(order: prefs.gaugeOrder, accounts: prefs.accounts).map { limits.named($0, names: prefs.gaugeNames) }
    }

    /// Providers found on this Mac (now or previously) or explicitly enabled.
    var foundSources: [LimitCache.Source] {
        orderedSources.filter(isSourceInPrimaryList)
    }

    /// Providers never found on this Mac and not enabled, shown compactly in Settings.
    var otherSources: [LimitCache.Source] {
        orderedSources.filter { !isSourceInPrimaryList($0) }
    }

    /// What "Add an account" offers besides another login. Grok Build once, and not when an older Cursor plan is
    /// here already: it's the same app, and its own login is found without asking (ADR 0021).
    var sourcesToAdd: [LimitCache.Source] {
        let others = otherSources, knowsCursor = knownProviders.contains(.cursor), knowsGrok = knownProviders.contains(.grok)
        let offersGrok = others.contains { $0.provider == .grok } && (knowsGrok || !knowsCursor)
        return others.filter {
            switch $0.provider {
            case .grok: offersGrok
            // Only one that was removed, and after Grok Build when both were.
            case .cursor: knowsCursor && !offersGrok
            default: true
            }
        }
    }

    /// Apps, not accounts: the glance shows the first 3.
    /// Dials the glance would hold with room for all of them.
    var enabledSourceCount: Int {
        let enabled = orderedSources.filter(isProviderEnabled)
        return Preferences.shared.groupsAccounts ? Set(enabled.map(\.provider)).count : enabled.count
    }

    func isSourceInPrimaryList(_ source: LimitCache.Source) -> Bool {
        // An added login was chosen by hand.
        if source.account != nil { return true }
        if Preferences.shared.removedGauges.contains(source.id) { return false }
        if isDemo {
            return gauges.contains { $0.id == source.id } || (source.provider == .gemini && gemini != .off)
        }
        if source.provider == .gemini { return gemini != .off }
        // Switched off keeps its row, even one that was added by hand and never found.
        return knownProviders.contains(source.provider) || Preferences.shared.shownGauges.contains(source.id)
            || Preferences.shared.hiddenGauges.contains(source.id)
    }

    func isProviderEnabled(_ source: LimitCache.Source) -> Bool {
        let prefs = Preferences.shared
        if isDemo {
            return isSourceInPrimaryList(source) && !prefs.hiddenGauges.contains(source.id)
        }
        if source.account != nil { return !prefs.hiddenGauges.contains(source.id) }
        if source.provider == .gemini { return gemini != .off && !prefs.hiddenGauges.contains(source.id) }
        if prefs.hiddenGauges.contains(source.id) { return false }
        if prefs.shownGauges.contains(source.id) { return true }
        return knownProviders.contains(source.provider)
    }

    func setProviderEnabled(_ source: LimitCache.Source, _ on: Bool) {
        let prefs = Preferences.shared
        if on { prefs.removedGauges.remove(source.id) }
        // Off only hides it, and keeps the sign-in until it's removed.
        if on, source.provider == .gemini, source.account == nil, gemini == .off {
            prefs.hiddenGauges.remove(source.id)
            return signInGemini()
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
        if on { refreshLimits(only: [source.provider], gauges: [source.id], force: true) }
    }

    /// Takes a login out of the list. An added one is forgotten, and so is Gemini's sign-in, which is Headroom's own.
    /// Another app's login stays where it is, and the provider goes back under "Add", even while it's still found.
    func remove(_ source: LimitCache.Source) {
        let prefs = Preferences.shared
        var removal = Removal(
            id: source.id, account: source.account, name: prefs.gaugeNames[source.id], place: prefs.gaugeOrder.firstIndex(of: source.id),
            isHidden: prefs.hiddenGauges.contains(source.id), isShown: prefs.shownGauges.contains(source.id), limits: limits)
        if !isDemo, source.provider == .gemini {
            if let account = source.account {
                removal.restoreGemini = GeminiSession.saved(for: account).map { session in { try? session.save(for: account) } }
            } else if gemini != .off {
                removal.restoreGemini = holdGemini()
            }
        }
        removals.append(removal)
        guard source.account == nil else { return removeAccount(source.id) }
        prefs.removedGauges.insert(source.id)
        prefs.gaugeNames[source.id] = nil
        setProviderEnabled(source, false)
        if source.provider == .gemini { turnOffGemini() }
    }

    /// A login that was taken out, with what it takes to put it back as it was.
    private struct Removal {
        var id: String
        var account: Account?
        var name: String?
        var place: Int?
        var isHidden: Bool
        var isShown: Bool
        /// The readings from before.
        var limits: LimitCache
        /// Kept in memory only, as the file is deleted at once.
        var restoreGemini: (() -> Void)?
    }

    var canUndoRemove: Bool { !removals.isEmpty }

    /// Puts back the login that was removed last. False when there was nothing to put back.
    @discardableResult
    func undoRemove() -> Bool {
        guard let removal = removals.popLast() else { return false }
        let prefs = Preferences.shared, id = removal.id, old = removal.limits
        if let account = removal.account {
            // Added again by hand meanwhile, which made it another login.
            let email = old.accounts[id]?.email
            let emails = [limits.usesGemini ? limits.geminiEmail : nil] + limits.accounts.values.map(\.email)
            if prefs.accounts.contains(where: { $0.provider == account.provider && Account.sameFolder($0.folderURL, account.folderURL) })
                || (account.provider == .gemini && email != nil && emails.contains(email)) { return false }
            prefs.accounts.append(account)
            prefs.accounts = prefs.accounts.inOrder { $0.number < $1.number }
            prefs.removedHistory.remove(id)
            limits.accounts[id] = old.accounts[id]
            limits.windowHistory[id] = old.windowHistory[id]
        } else {
            prefs.removedGauges.remove(id)
        }
        if let name = removal.name { prefs.gaugeNames[id] = name }
        if let place = removal.place, !prefs.gaugeOrder.contains(id) { prefs.gaugeOrder.insert(id, at: min(place, prefs.gaugeOrder.count)) }
        if removal.isHidden { prefs.hiddenGauges.insert(id) } else { prefs.hiddenGauges.remove(id) }
        if removal.isShown { prefs.shownGauges.insert(id) }
        guard !isDemo else { return true }
        // Unless it was signed in to again meanwhile.
        if id == ProviderID.gemini.rawValue, !limits.usesGemini {
            removal.restoreGemini?()
            limits.usesGemini = old.usesGemini
            limits.geminiUsesBrowser = old.geminiUsesBrowser
            limits.geminiEmail = old.geminiEmail
            limits.geminiAccount = old.geminiAccount
            limits.snapshots[.gemini] = old.snapshots[.gemini]
            limits.problems[.gemini] = old.problems[.gemini]
            limits.windowHistory["gemini"] = old.windowHistory["gemini"]
        } else if removal.account != nil {
            removal.restoreGemini?()
        }
        rounds[id, default: 0] += 1
        notBefore[id] = nil
        syncSignIns()
        saveLimits(limits)
        setGauges(currentGauges())
        if !removal.isHidden { refreshLimits(gauges: [id], force: true) }
        if isDashboardOpen { Task { await loadDashboard() } }
        return true
    }

    /// Settings closed, so nothing can be undone any more: the removed logins' history goes now.
    func forgetRemoved() {
        removals = []
        let ids = Preferences.shared.removedHistory
        guard !isDemo, !ids.isEmpty else { return }
        ids.forEach(forgetHistory)
        Preferences.shared.removedHistory = []
    }

    /// Ids in use, and those a removed login may come back to.
    private var takenAccounts: [Account] { Preferences.shared.accounts + removals.compactMap(\.account) }

    /// Gives a provider the place of another in the primary Settings list. Those in between close up.
    /// `grouped` moves every login of the app together, for a grouped dial dragged in the glance.
    func moveProvider(_ id: String, to other: String, grouped: Bool = false) {
        var found = foundSources.map(\.id)
        if grouped, Account.app(of: id) != Account.app(of: other) {
            found = Self.moving(app: Account.app(of: id), to: Account.app(of: other), in: found)
        } else {
            guard let from = found.firstIndex(of: id), let to = found.firstIndex(of: other), from != to else { return }
            found.insert(found.remove(at: from), at: to)
        }
        Preferences.shared.gaugeOrder = found + otherSources.map(\.id)
        guard !isDemo else { return }
        setGauges(currentGauges())
        refreshLimits()
    }

    /// Grouped, a dial is all of an app's logins, so they move together into the other app's place (ADR 0020).
    static func moving(app: String, to other: String, in ids: [String]) -> [String] {
        let block = ids.filter { Account.app(of: $0) == app }
        guard app != other, let from = ids.firstIndex(where: { Account.app(of: $0) == app }),
              let to = ids.firstIndex(where: { Account.app(of: $0) == other }) else { return ids }
        var rest = ids.filter { Account.app(of: $0) != app }
        let place = from < to ? rest.lastIndex { Account.app(of: $0) == other }! + 1 : rest.firstIndex { Account.app(of: $0) == other }!
        rest.insert(contentsOf: block, at: place)
        return rest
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
    /// `gauges` narrows it to some logins by gauge id, so one login's retry doesn't hurry its siblings.
    func refreshLimits(only: Set<ProviderID>? = nil, gauges keys: Set<String>? = nil, force: Bool = false) {
        guard !isDemo else { return }
        let rounds = rounds
        let providers = makeProviders(limits) { account in
            Task { @MainActor in if self.rounds["gemini"] == rounds["gemini"] { self.limits.geminiAccount = account } }
        }
        detectProviders(using: providers, only: only, skipFoundCursor: only == nil)
        setGauges(currentGauges())
        if visibleGauges.count == 1, limits.parts == nil, partsTask == nil {
            Task { await estimateParts() }
        }
        // Every account of a group is read, as the sentence and alerts look at each one.
        let visibleIDs = Set(visibleGauges.flatMap(\.accounts).map(\.id))
        let now = Date()
        for (key, provider, maxAge) in jobs(providers)
        where !fetching.contains(key) && only?.contains(provider.id) != false && keys?.contains(key) != false {
            let id = provider.id
            if !force {
                guard visibleIDs.contains(key) else { continue }
                if let last = limits.snapshot(key)?.fetchedAt, now.timeIntervalSince(last) < maxAge { continue }
                if let wait = notBefore[key], now < wait { continue }
            }
            fetching.insert(key)
            let hasIncident = hasIncident
            Task {
                let (result, isOutage) = await Task.detached(priority: .userInitiated) { () -> (Result<ProviderSnapshot, any Error>, Bool) in
                    do { return (.success(try await provider.fetch()), false) } catch {
                        guard case let ProviderError.httpStatus(code) = error, code >= 500 else { return (.failure(error), false) }
                        return (.failure(error), await hasIncident(id))
                    }
                }.value
                fetching.remove(key)
                // Read with a sign-in that has been replaced since.
                if self.rounds[key] != rounds[key] { return refreshLimits(only: [id], gauges: [key], force: true) }
                // Removed while it was being read.
                if ProviderID(rawValue: key) == nil, !Preferences.shared.accounts.contains(where: { $0.id == key }) { return }
                switch result {
                case let .success(snapshot):
                    limits.record(key, snapshot: snapshot)
                    notBefore[key] = nil
                case .failure(ProviderError.notConfigured) where key == ProviderID.gemini.rawValue:
                    // No browser login, or the user said no to macOS's question. Don't ask again by ourselves.
                    limits.usesGemini = false
                case let .failure(error):
                    var (problem, wait) = Self.explain(error)
                    if isOutage { problem.reason = .outage }
                    limits.record(key, problem: problem)
                    notBefore[key] = Date().addingTimeInterval(wait)
                }
                syncSignIns()
                saveLimits(limits)
                setGauges(currentGauges())
                onReading(gauges)
                await estimateParts()
            }
        }
    }

    /// What to read, by gauge id: each provider's first login, then the added ones (ADR 0020).
    private func jobs(_ providers: [(any UsageProvider, TimeInterval)]) -> [(String, any UsageProvider, TimeInterval)] {
        let first = providers.map { ($0.0.id.rawValue, $0.0, $0.1) }
        let ages = Dictionary(providers.map { ($0.0.id, $0.1) }, uniquingKeysWith: { a, _ in a })
        let added = Preferences.shared.accounts.compactMap { account in
            makeAccountProvider(account).map { (account.id, $0, ages[account.provider] ?? 60) }
        }
        return first + added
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
                      !Preferences.shared.accounts.contains(where: { $0.provider == source.provider }),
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
            if id == .copilot {
                // `copilot login` writes the token to macOS Keychain (`copilot-cli`), which requires explicit opt-in.
                Preferences.shared.hiddenGauges.remove("copilot")
                Preferences.shared.shownGauges.insert("copilot")
            }
            self.rounds[id.rawValue, default: 0] += 1
            self.notBefore[id.rawValue] = nil
            self.refreshLimits(only: [id], gauges: [id.rawValue], force: true)
        }
    }

    /// Grants consent to read Cursor's Keychain key and refreshes its limits right away.
    func allowCursorKeychain() {
        guard !isDemo else { return }
        Preferences.shared.hiddenGauges.remove("cursor")
        Preferences.shared.shownGauges.insert("cursor")
        notBefore["cursor"] = nil
        limits.problems[.cursor] = nil
        syncSignIns()
        setGauges(currentGauges())
        refreshLimits(only: [.cursor], force: true)
    }

    // MARK: Accounts (ADR 0020)

    /// Reads one login again now, for Settings' Retry.
    func retry(_ source: LimitCache.Source) { refreshLimits(only: [source.provider], gauges: [source.id], force: true) }

    /// An added login's problem, or a first login's.
    func problem(_ source: LimitCache.Source) -> ReadingProblem? {
        source.account == nil ? problems[source.provider] : accountProblems[source.id]
    }

    /// The CLI's own sign-in for this login, pointed at its folder. Only once it needs one.
    func signInCommand(_ source: LimitCache.Source) -> [String]? {
        guard let account = source.account else { return signInCommands[source.provider] }
        guard accountProblems[source.id]?.reason == .signedOut, let command = findSignIn(source.provider) else { return nil }
        return account.signInCommand(command)
    }

    func signInWithTerminal(_ source: LimitCache.Source) {
        guard source.account != nil else { return signInWithTerminal(source.provider) }
        guard !isDemo, let command = signInCommand(source) else { return }
        runInTerminal(command) { [weak self] in
            guard let self else { return }
            self.rounds[source.id, default: 0] += 1
            self.notBefore[source.id] = nil
            self.refreshLimits(gauges: [source.id], force: true)
        }
    }

    /// Whether a provider has more than one login, which is when account controls show.
    func hasAccounts(_ provider: ProviderID) -> Bool {
        Preferences.shared.accounts.contains { $0.provider == provider }
    }

    var hasAnyAccounts: Bool { !Preferences.shared.accounts.isEmpty }

    /// Adds another login's folder. Returns why not, for a folder that's already read.
    @discardableResult
    func addAccount(_ provider: ProviderID, folder: URL) -> String? {
        guard Account.folderVariables[provider] != nil else { return "\(provider.displayName) can't have a second login." }
        let prefs = Preferences.shared
        let taken = Account.defaultFolders(for: provider) + prefs.accounts.filter { $0.provider == provider }.map(\.folderURL)
        if taken.contains(where: { Account.sameFolder($0, folder) }) { return "Headroom already reads that folder." }
        let account = Account(id: Account.nextID(for: provider, after: takenAccounts), provider: provider, folder: folder.standardizedFileURL.path)
        if !isDemo { forgetHistory(account.id) }
        prefs.accounts.append(account)
        prefs.hiddenGauges.remove(account.id)
        guard !isDemo else { return nil }
        setGauges(currentGauges())
        refreshLimits(gauges: [account.id], force: true)
        return nil
    }

    /// Signs in to another Gemini account, or to this one again. `refused` says why a login wasn't added.
    func signInGemini(_ account: Account?, refused: @escaping @MainActor (String) -> Void = { _ in }) {
        guard !isDemo, !isSigningInGemini else { return }
        isSigningInGemini = true
        Task {
            defer { isSigningInGemini = false }
            guard case let .signedIn(session, snapshot) = await GeminiSignIn.run(offersBrowser: false) else { return }
            if let why = saveGemini(session, snapshot, for: account) { refused(why) }
        }
    }

    /// Returns why not, for a login that's already read.
    func saveGemini(_ session: GeminiSession, _ snapshot: ProviderSnapshot, for existing: Account?, in support: URL = Paths.appSupport) -> String? {
        let prefs = Preferences.shared
        let account = existing ?? .gemini(after: takenAccounts, in: support)
        // Removed while Google's window was open.
        if existing != nil, !prefs.accounts.contains(account) { return nil }
        let others = [limits.usesGemini ? limits.geminiEmail : nil] + limits.accounts.filter { $0.key != account.id }.map(\.value.email)
        if let email = session.email, others.contains(email) { return "Headroom already reads \(email)." }
        do { try session.save(for: account) } catch { return "That login couldn't be saved." }
        rounds[account.id, default: 0] += 1
        limits.record(account.id, snapshot: snapshot)
        limits.accounts[account.id]?.email = session.email
        notBefore[account.id] = nil
        if existing == nil { prefs.accounts.append(account) }
        prefs.hiddenGauges.remove(account.id)
        syncSignIns()
        saveLimits(limits)
        setGauges(currentGauges())
        return nil
    }

    /// Whose added Gemini login this is.
    func email(_ source: LimitCache.Source) -> String? { limits.accounts[source.id]?.email }

    func removeAccount(_ id: String) {
        let prefs = Preferences.shared
        if !isDemo, let account = prefs.accounts.first(where: { $0.id == id }) { GeminiSession.forget(account) }
        prefs.accounts.removeAll { $0.id == id }
        prefs.gaugeNames[id] = nil
        prefs.gaugeOrder.removeAll { $0 == id }
        prefs.hiddenGauges.remove(id)
        prefs.shownGauges.remove(id)
        guard !isDemo else { return }
        prefs.removedHistory.insert(id)
        limits.keepAccounts(Set(prefs.accounts.map(\.id)))
        notBefore[id] = nil
        Alerts.forget(gauge: id)
        syncSignIns()
        saveLimits(limits)
        setGauges(currentGauges())
        if isDashboardOpen { Task { await loadDashboard() } }
    }

    /// What a login is called until it's renamed.
    func defaultName(_ source: LimitCache.Source) -> String { limits.named(LimitCache.orderedSources(order: [], accounts: Preferences.shared.accounts).first { $0.id == source.id } ?? source, names: [:]).name }

    /// An empty name goes back to the default one.
    func rename(_ id: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        Preferences.shared.gaugeNames[id] = trimmed.isEmpty ? nil : String(trimmed.prefix(40))
        setGauges(isDemo ? gauges.map { var g = $0; if g.id == id, !trimmed.isEmpty { g.name = trimmed }; return g } : currentGauges())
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
            self.rounds["antigravity", default: 0] += 1
            self.limits.problems[.antigravity] = nil
            self.notBefore["antigravity"] = nil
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
        rounds["gemini", default: 0] += 1
        if snapshot == nil { forgetGemini() }
        limits.usesGemini = on
        // The next sign-in may be someone else's.
        if !on { limits.windowHistory["gemini"] = nil }
        limits.geminiUsesBrowser = usesBrowser
        limits.geminiEmail = email
        limits.snapshots[.gemini] = snapshot
        limits.problems[.gemini] = nil
        limits.geminiAccount = nil
        notBefore["gemini"] = nil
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

    var historyArguments: [String] { HistoryImport.arguments(for: Preferences.shared.accounts, keeping: Preferences.shared.removedHistory) }

    /// Reading runs in a child process, so its memory goes back to the system when it ends.
    private func readHistory() {
        isReadingHistory = true
        refreshPrices()
        importing = Task {
            let succeeded = await HistoryImport.run(arguments: historyArguments) { done in self.importProgress = done }
            if succeeded { UserDefaults.standard.set(Date(), forKey: "historyReadAt") }
            importProgress = nil
            isReadingHistory = false
            importing = nil
            guard succeeded else { return }
            await estimateParts()
            if isDashboardOpen { await loadDashboard() }
        }
    }

    /// At most once a day, and usually when the glance opens, so the dashboard rarely sees old ones.
    private func refreshPrices() {
        Task {
            guard await Task.detached(priority: .utility, operation: { await DashboardLoader.refreshPrices() }).value, isDashboardOpen else { return }
            await loadDashboard()
        }
    }

    @ObservationIgnored var isDashboardOpen = false {
        didSet { if !isDashboardOpen, !isDemo { dashboard = nil } }
    }

    private func loadDashboard() async {
        guard !isDemo else { return }
        let range = range
        let accounts = Preferences.shared.accounts
        let data = await Task.detached(priority: .userInitiated) { await DashboardLoader.load(range, accounts: accounts) }.value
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
        /// An added login (ADR 0020). Nil for a provider's first.
        var account: Account?
    }

    /// What was last read for an added login.
    struct AccountReading: Codable, Equatable {
        var snapshot: ProviderSnapshot?
        var problem: ReadingProblem?
        /// Gemini's only, to tell its logins apart.
        var email: String?
    }

    static let sources = [
        Source(id: "claude", provider: .claude, name: "Claude"),
        Source(id: "codex", provider: .codex, name: "Codex"),
        Source(id: "gemini", provider: .gemini, name: "Gemini"),
        Source(id: "antigravity", provider: .antigravity, name: "Antigravity"),
        Source(id: "cursor", provider: .cursor, name: "Cursor plan", isBeta: true),
        Source(id: "copilot", provider: .copilot, name: "Copilot", isBeta: true),
        Source(id: "grok", provider: .grok, name: "Grok Build", isBeta: true),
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
    /// Added logins, by gauge id (ADR 0020). The first login of each provider stays in `snapshots` and `problems`.
    var accounts: [String: AccountReading] = [:]
    /// What each login's five-hour windows took off its week, by gauge id.
    var windowHistory: [String: WindowHistory] = [:]

    init() {}

    private enum CodingKeys: String, CodingKey {
        case snapshots, problems, detected, everFound, usesGemini, geminiAccount, geminiUsesBrowser, geminiEmail, accounts, windowHistory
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
        accounts = try c.decodeIfPresent([String: AccountReading].self, forKey: .accounts) ?? [:]
        // Only an estimate's data, so a damaged one never costs the readings.
        windowHistory = (try? c.decodeIfPresent([String: WindowHistory].self, forKey: .windowHistory)) ?? [:]
    }

    /// The last reading of a gauge: a provider's first login by its own id, an added one by its account id.
    func snapshot(_ id: String) -> ProviderSnapshot? {
        ProviderID(rawValue: id).map { snapshots[$0] } ?? accounts[id]?.snapshot
    }

    func problem(_ id: String) -> ReadingProblem? {
        ProviderID(rawValue: id).map { problems[$0] } ?? accounts[id]?.problem
    }

    mutating func record(_ id: String, snapshot: ProviderSnapshot) {
        var history = windowHistory[id] ?? WindowHistory()
        history.add(snapshot)
        if !history.samples.isEmpty { windowHistory[id] = history }
        if let provider = ProviderID(rawValue: id) {
            snapshots[provider] = snapshot
            everFound.insert(provider)
            problems[provider] = nil
        } else {
            accounts[id] = AccountReading(snapshot: snapshot, email: accounts[id]?.email)
        }
    }

    mutating func record(_ id: String, problem: ReadingProblem?) {
        if let provider = ProviderID(rawValue: id) { problems[provider] = problem } else { accounts[id, default: AccountReading()].problem = problem }
    }

    /// Forgets what was read for logins no longer added.
    mutating func keepAccounts(_ ids: Set<String>) {
        accounts = accounts.filter { ids.contains($0.key) }
        windowHistory = windowHistory.filter { ids.contains($0.key) || ProviderID(rawValue: $0.key) != nil }
    }

    /// What a login can still use of its week. Each login has its own, even when they share a dial.
    func resetPlan(_ id: String, now: Date = Date()) -> ResetPlan? {
        guard let snapshot = snapshot(id), let history = windowHistory[id] else { return nil }
        return ResetPlan(snapshot, history: history, now: now)
    }

    /// The name it shows: the one the user gave it, else an added login's own (ADR 0020).
    func named(_ source: Source, names: [String: String]) -> Source {
        var source = source
        if let given = names[source.id]?.trimmingCharacters(in: .whitespaces), !given.isEmpty {
            source.name = given
        } else if let account = source.account {
            source.name = account.defaultName
        } else if source.provider == .cursor, !knownProviders.contains(.grok) {
            // Cursor is Grok Build now. Only someone with both logins needs to tell them apart (ADR 0021).
            source.name = source.provider.displayName
        }
        return source
    }

    var knownProviders: Set<ProviderID> {
        var known = detected.union(everFound).union(snapshots.keys)
        if usesGemini { known.insert(.gemini) } else { known.remove(.gemini) }
        return known
    }

    static func orderedSources(order: [String], accounts: [Account] = []) -> [Source] {
        // Added logins follow their provider's, unless they've been given a place.
        var all = sources
        for account in accounts where all.contains(where: { $0.provider == account.provider }) {
            let after = all.lastIndex { $0.provider == account.provider }!
            let name = account.defaultName
            all.insert(Source(id: account.id, provider: account.provider, name: name, isBeta: all[after].isBeta, account: account), at: after + 1)
        }
        var result: [Source] = []
        var seen: Set<String> = []
        for id in order {
            if let source = all.first(where: { $0.id == id }), seen.insert(id).inserted {
                result.append(source)
            }
        }
        for source in all where seen.insert(source.id).inserted {
            if source.account != nil, let after = result.lastIndex(where: { $0.provider == source.provider }) {
                result.insert(source, at: after + 1)
            } else {
                result.append(source)
            }
        }
        return result
    }

    func isEnabled(_ source: Source, hidden: Set<String> = [], shown: Set<String> = []) -> Bool {
        if source.account != nil { return !hidden.contains(source.id) }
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

    func gauges(
        now: Date = Date(), hidden: Set<String> = [], shown: Set<String> = [], order: [String] = [],
        accounts: [Account] = [], names: [String: String] = [:]
    ) -> [Gauge] {
        // History doesn't say which login used it, so a provider with two shows no model split.
        let shared = Set(accounts.map(\.provider))
        // Only providers found on this Mac (now or before) or explicitly chosen in Settings.
        return Self.orderedSources(order: order, accounts: accounts)
            .filter { isEnabled($0, hidden: hidden, shown: shown) }
            .map { gauge(named($0, names: names), now: now, hasParts: !shared.contains($0.provider)) }
    }

    private func gauge(_ source: Source, now: Date, hasParts: Bool = true) -> Gauge {
        let snapshot = snapshot(source.id)
        let modelParts = hasParts ? parts : nil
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
            parts: primary.resetsAt != nil ? (modelParts?[primary.id] ?? []) : [],
            weekParts: secondary.resetsAt != nil ? (modelParts?[secondary.id] ?? []) : [],
            problem: problem(source.id), fetchedAt: snapshot?.fetchedAt, windows: present)
        if let plan = resetPlan(source.id, now: now), plan.usable >= 1 { gauge.usable = plan.usable / 100 }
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
