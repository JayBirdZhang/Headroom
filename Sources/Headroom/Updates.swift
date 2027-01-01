import AppKit
import Observation
import Sparkle
import UsageCore

/// New versions, installed by Sparkle. The feed's address and the key they're signed with are in Info.plist.
///
/// Sparkle isn't linked (see Package.swift), because it would weigh on every launch for something that happens a few
/// times a year. Once a day the app reads the feed itself, one small file, and loads Sparkle only when it lists a newer
/// version. Everything that needs trust is still Sparkle's: it reads the feed again and checks the signatures.
@MainActor @Observable
final class Updates {
    enum State: Equatable {
        case idle, checking, current, failed(String)
        /// There's a new version, and it's the user's turn.
        case available(String)
        case downloading(String)
        /// Waits until the glance and the windows are closed.
        case ready(String)
    }

    let version: String
    private(set) var state = State.idle
    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .ready: true
        default: false
        }
    }
    /// Whether new versions are looked for and installed without asking.
    var isAutomatic: Bool {
        didSet {
            UserDefaults.standard.set(isAutomatic, forKey: "updatesAutomatically")
            if !isAutomatic, !wasAsked, case let .ready(next) = state {
                state = .available(next)
                driver?.answer(.skip)
            }
            schedule()
        }
    }

    /// Whether this version is new to someone who used an older one, until they've seen Settings.
    private(set) var hasNews = false

    /// Whether the glance is open. Windows are found without help.
    @ObservationIgnored var isGlanceOpen: () -> Bool = { false }
    @ObservationIgnored private let feed: URL
    @ObservationIgnored private let build: String
    @ObservationIgnored private var daily: Task<Void, Never>?
    @ObservationIgnored private var driver: UpdateDriver?
    @ObservationIgnored private var updater: SPUUpdater?
    /// The last check was for someone waiting for an answer.
    @ObservationIgnored private var wasAsked = false

    /// Nothing without a feed and a key: builds made on this Mac for this Mac have none, and stay as they are.
    init?(bundle: Bundle = .main) {
        guard let feed = (bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String).flatMap(URL.init),
              bundle.object(forInfoDictionaryKey: "SUPublicEDKey") != nil,
              let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        else { return nil }
        self.feed = feed
        self.version = version
        self.build = build
        isAutomatic = UserDefaults.standard.object(forKey: "updatesAutomatically") as? Bool ?? true
        // Any window, as Gemini's sign-in has no other way to say that it closed.
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.installIfClosed() }
        }
        schedule()
    }

    /// For snapshots.
    init(showing version: String, hasNews: Bool = false) {
        self.version = version
        self.hasNews = hasNews
        build = ""
        feed = URL(filePath: "/")
        isAutomatic = true
    }

    // MARK: What's new

    /// To someone who just got the app, all of it is new. Older versions never saved which one was seen.
    nonisolated static func isNews(_ version: String, seen: String?, isNewcomer: Bool) -> Bool { !isNewcomer && seen != version }

    /// Once at launch.
    func lookForNews(isNewcomer: Bool) {
        hasNews = Self.isNews(version, seen: UserDefaults.standard.string(forKey: Self.seenKey), isNewcomer: isNewcomer)
        if isNewcomer { sawNews() }
    }

    func sawNews() {
        hasNews = false
        UserDefaults.standard.set(version, forKey: Self.seenKey)
    }

    private static let seenKey = "versionSeen"

    // MARK: Checking

    /// How long until the next check: a day after the last one, but never while the app is still starting.
    nonisolated static func wait(since last: Date?, now: Date = Date()) -> TimeInterval {
        min(max((last ?? .distantPast).addingTimeInterval(86400).timeIntervalSince(now), 300), 86400)
    }

    /// Sleeps in between. Offline, it tries again an hour later.
    private func schedule() {
        daily?.cancel()
        guard isAutomatic else { return }
        daily = Task { [weak self] in
            var wait = Self.wait(since: UserDefaults.standard.object(forKey: "updatesCheckedAt") as? Date)
            while (try? await Task.sleep(for: .seconds(wait), tolerance: .seconds(wait / 10))) != nil {
                wait = await self?.check(asked: false) == false ? 3600 : 86400
            }
        }
    }

    func checkNow() { Task { await check(asked: true) } }

    /// Returns whether the feed's server answered.
    @discardableResult
    private func check(asked: Bool) async -> Bool {
        guard !isBusy else { return true }
        let before = state
        if asked { state = .checking }
        let answer = try? await URLSession.headroom.data(from: feed)
        // Someone else asked in the meantime.
        guard asked || !isBusy else { return true }
        guard let (data, response) = answer else {
            state = asked ? .failed("Couldn't check for updates") : before
            return false
        }
        UserDefaults.standard.set(Date(), forKey: "updatesCheckedAt")
        guard (response as? HTTPURLResponse)?.statusCode == 200, let release = Release(feed: String(decoding: data, as: UTF8.self)) else {
            state = asked ? .failed("Couldn't check for updates") : before
            return true
        }
        if !release.isNewer(than: build, on: ProcessInfo.processInfo.operatingSystemVersion) {
            state = asked ? .current : .idle
        } else if isAutomatic, asked || canReplaceItself {
            install(release.version, asked: asked)
        } else {
            state = .available(release.version)
        }
        return true
    }

    /// Without this, macOS would ask for a password out of the blue.
    private var canReplaceItself: Bool {
        let app = Bundle.main.bundleURL
        return [app, app.deletingLastPathComponent()].allSatisfy { FileManager.default.isWritableFile(atPath: $0.path) }
    }

    // MARK: Installing

    /// Downloads the new version, then installs it once nothing is open.
    func install(_ next: String, asked: Bool = true) {
        // Sparkle ignores a request while it's still putting the last one away, and never says so.
        guard updater?.sessionInProgress != true else { return state = .available(next) }
        wasAsked = asked
        state = .downloading(next)
        guard let updater = updater ?? loadSparkle() else { return state = .failed("\(next) couldn't be installed") }
        updater.checkForUpdates()
    }

    private func loadSparkle() -> SPUUpdater? {
        guard let folder = Bundle.main.privateFrameworksURL, let sparkle = Bundle(url: folder.appending(path: "Sparkle.framework")), sparkle.load(),
              let found = NSClassFromString("SPUUpdater")
        else { return nil }
        let driver = UpdateDriver { [weak self] in self?.heard($0) }
        // Naming the class outright would link the framework.
        let updater = unsafeBitCast(found, to: SPUUpdater.Type.self)
            .init(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: nil)
        guard (try? updater.start()) != nil else { return nil }
        self.driver = driver
        self.updater = updater
        return updater
    }

    private func heard(_ news: UpdateDriver.News) {
        let next: String
        switch state {
        case let .downloading(version), let .ready(version): next = version
        default: return
        }
        switch news {
        case .ready where !isAutomatic && !wasAsked:
            // Turned off while it was downloading.
            state = .available(next)
            driver?.answer(.skip)
        case .ready:
            state = .ready(next)
            installIfClosed()
        case .none: state = .current
        case .misplaced: state = .failed("Move Headroom to Applications to update it")
        case .failed: state = .failed("\(next) couldn't be installed")
        case .over: state = .available(next)
        }
    }

    /// Called whenever the glance closes, and after every window.
    func installIfClosed() {
        guard case .ready = state else { return }
        // Once the window that's closing is gone.
        DispatchQueue.main.async { [self] in
            let hasWindow = NSApp.windows.contains { !($0 is NSPanel) && ($0.isVisible || $0.isMiniaturized) }
            guard case .ready = state, !hasWindow, NSApp.modalWindow == nil, !isGlanceOpen() else { return }
            UserDefaults.standard.set(true, forKey: Self.quietKey)
            driver?.answer(.install)
        }
    }

    private static let quietKey = "startsQuietly"

    /// Whether this launch follows an update, which nobody asked to see. True only once.
    static func isFirstLaunchAfterUpdate() -> Bool {
        defer { UserDefaults.standard.removeObject(forKey: quietKey) }
        return UserDefaults.standard.bool(forKey: quietKey)
    }
}

/// The newest version in the feed. `Scripts/make-release.sh` writes it, and lists only one.
struct Release: Equatable {
    var version: String
    var build: String
    var minimumSystem: String

    init?(feed: String) {
        func text(_ tag: String) -> String? {
            guard let start = feed.range(of: "<sparkle:\(tag)>"), let end = feed.range(of: "</", range: start.upperBound..<feed.endIndex) else { return nil }
            return feed[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let build = text("version"), !build.isEmpty else { return nil }
        self.build = build
        version = text("shortVersionString") ?? build
        minimumSystem = text("minimumSystemVersion") ?? "0"
    }

    func isNewer(than current: String, on system: OperatingSystemVersion) -> Bool {
        let system = "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)"
        return build.compare(current, options: .numeric) == .orderedDescending && minimumSystem.compare(system, options: .numeric) != .orderedDescending
    }
}

/// Answers Sparkle in place of its windows, so the app has none to show and its framework can do without them.
@MainActor
private final class UpdateDriver: NSObject, SPUUserDriver {
    enum News { case ready, none, misplaced, failed, over }

    private let tell: (News) -> Void
    /// Sparkle's question whether to install now, kept until it's a good time.
    private var question: ((SPUUserUpdateChoice) -> Void)?

    init(tell: @escaping (News) -> Void) { self.tell = tell }

    func answer(_ choice: SPUUserUpdateChoice) {
        question?(choice)
        question = nil
    }

    private func hold(_ reply: @escaping (SPUUserUpdateChoice) -> Void) {
        question = reply
        tell(.ready)
    }

    func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        // One that was downloaded before the app quit only needs to be put in place.
        if state.stage == .installing { hold(reply) } else { reply(item.isInformationOnlyUpdate ? .dismiss : .install) }
    }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) { hold(reply) }

    func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        tell(.none)
        acknowledgement()
    }

    func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        let isMisplaced = [SUError.runningFromDiskImageError, .runningTranslocated].contains { Int($0.rawValue) == (error as NSError).code }
        tell(isMisplaced ? .misplaced : .failed)
        acknowledgement()
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) { acknowledgement() }

    func dismissUpdateInstallation() {
        question = nil
        tell(.over)
    }

    /// Never asked, since Info.plist already says no to Sparkle's own timer.
    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {}

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {}
    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}
    func showDownloadInitiated(cancellation: @escaping () -> Void) {}
    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}
    func showDownloadDidReceiveData(ofLength length: UInt64) {}
    func showDownloadDidStartExtractingUpdate() {}
    func showExtractionReceivedProgress(_ progress: Double) {}
    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {}
}
