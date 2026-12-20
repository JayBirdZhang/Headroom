import Foundation

public enum ProviderID: String, Codable, Sendable, CaseIterable, Comparable {
    case claude
    case codex
    case gemini
    case antigravity
    case cursor
    case copilot
    case grok

    public var displayName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .gemini: "Gemini"
        case .antigravity: "Antigravity"
        case .cursor: "Grok Build" // Cursor's name since 30 November 2026.
        case .copilot: "Copilot"
        case .grok: "Grok Build"
        }
    }

    /// The CLI Headroom reads through, where there is one.
    public var cliCommand: String? {
        switch self {
        case .claude: "claude"
        case .codex: "codex"
        case .gemini, .cursor: nil
        case .antigravity: "agy"
        case .copilot: "copilot"
        case .grok: "grok"
        }
    }

    /// Its own command for signing in, for a Terminal window; nil without one, or when it isn't installed.
    public var signInCommand: [String]? {
        let arguments: [String]
        switch self {
        case .claude: arguments = ["auth", "login"]
        case .codex, .copilot, .grok: arguments = ["login"]
        case .gemini, .antigravity, .cursor: return nil
        }
        return cliCommand.flatMap { Paths.locateCLI($0) }.map { [$0] + arguments }
    }

    /// What the user does to renew an expired login. Headroom never does it for them (ADR 0001).
    public var loginHint: String {
        switch self {
        case .claude, .codex, .antigravity: "run `\(cliCommand!)` once to refresh"
        case .gemini: "sign in at gemini.google.com"
        case .cursor: "open Grok Build or sign in at cursor.com"
        case .copilot: "run `copilot login` or `gh auth login`"
        case .grok: "run `grok` once to refresh, or `grok login`"
        }
    }

    /// Whether its logs are read for Activity (ADR 0006).
    public var hasActivity: Bool { self == .claude || self == .codex }

    public static func < (lhs: ProviderID, rhs: ProviderID) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }
}

public enum WindowKind: Sendable {
    case session  // 5-hour
    case weekly
    case other
}

/// A period in which a Provider caps usage.
public struct LimitWindow: Codable, Sendable, Equatable, Identifiable {
    /// Stable within a Provider, e.g. "session", "weekly", "sonnet-weekly".
    public var id: String
    public var title: String
    public var usedPercent: Double
    public var resetsAt: Date?
    public var durationSeconds: Int?
    public var isModelSpecific: Bool

    public init(
        id: String, title: String, usedPercent: Double, resetsAt: Date?,
        durationSeconds: Int?, isModelSpecific: Bool = false)
    {
        self.id = id
        self.title = title
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
        self.durationSeconds = durationSeconds
        self.isModelSpecific = isModelSpecific
    }

    public var kind: WindowKind { WindowKind(durationSeconds: durationSeconds) }

    /// The calendar month ending at a Reset, since months differ in length.
    public static func monthSeconds(endingAt reset: Date?) -> Int? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let reset, let start = calendar.date(byAdding: .month, value: -1, to: reset) else { return nil }
        return Int(reset.timeIntervalSince(start))
    }

    /// What the UI shows: the share of the window still available, 100 → 0.
    public var remainingPercent: Double { min(max(100 - usedPercent, 0), 100) }
}

extension WindowKind {
    public init(durationSeconds: Int?) {
        switch durationSeconds {
        case 5 * 3600: self = .session
        case 7 * 86400: self = .weekly
        default: self = .other
        }
    }

    public static func title(durationSeconds: Int?) -> String {
        guard let s = durationSeconds, s > 0 else { return "Limit" }
        switch WindowKind(durationSeconds: s) {
        case .session: return "5-hour"
        case .weekly: return "Weekly"
        case .other:
            if s % 86400 == 0 { return "\(s / 86400)-day" }
            if s % 3600 == 0 { return "\(s / 3600)-hour" }
            return "\(s / 60)-minute"
        }
    }

    public var idComponent: String? {
        switch self {
        case .session: "session"
        case .weekly: "weekly"
        case .other: nil
        }
    }
}

/// Claude's pay-as-you-go spend beyond the subscription ("extra usage"), in currency units.
public struct ExtraUsageSpend: Codable, Sendable, Equatable {
    public var used: Double
    public var limit: Double?
    public var currency: String

    public init(used: Double, limit: Double?, currency: String) {
        self.used = used
        self.limit = limit
        self.currency = currency
    }
}

/// Where a snapshot came from.
public enum DataSource: String, Codable, Sendable, Equatable {
    case cli        // the CLI's stored OAuth login
    case cliProcess // a short-lived official CLI process
    case browser    // browser session cookies
}

public struct ProviderSnapshot: Codable, Sendable, Equatable {
    public var provider: ProviderID
    public var plan: String?
    public var windows: [LimitWindow]
    public var extraUsage: ExtraUsageSpend?
    public var source: DataSource
    public var fetchedAt: Date

    public init(
        provider: ProviderID, plan: String?, windows: [LimitWindow],
        extraUsage: ExtraUsageSpend? = nil, source: DataSource = .cli, fetchedAt: Date = Date())
    {
        self.provider = provider
        self.plan = plan
        self.windows = windows
        self.extraUsage = extraUsage
        self.source = source
        self.fetchedAt = fetchedAt
    }
}

public enum ProviderError: Error, Sendable, Equatable, LocalizedError {
    case notInstalled
    case notConfigured
    /// An API-key-only login has no subscription usage limits to show.
    case apiKeyOnly
    /// Encrypted Cursor login needs explicit user consent before accessing Keychain.
    case keychainConsentRequired
    /// Keychain access was denied or unavailable.
    case keychainDenied
    /// Account has no active subscription or finite limit to show (tag is safe-to-publish).
    case noPlan(String)
    /// The login expired or was revoked. Headroom never refreshes it (ADR 0001).
    case loginExpired
    /// The server rejected the login with HTTP 401 or 403.
    case unauthorized(status: Int)
    case rateLimited(retryAfter: TimeInterval?)
    /// A network error with a short, safe-to-publish diagnostic tag (never a URL, path or host).
    case network(String)
    /// Non-2xx HTTP status (other than 401, 403 and 429).
    case httpStatus(Int)
    /// The provider returned a shape Headroom doesn't understand. The tag is a short,
    /// safe-to-publish diagnostic string (never a token, email, path, account ID or body).
    case unexpectedFormat(String)
    /// A short-lived CLI process failed, with a short, safe diagnostic tag.
    case cliFailed(String)
    case unexpected(String)

    public var isAuthFailure: Bool {
        switch self {
        case .loginExpired, .unauthorized: true
        default: false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .notInstalled: "Not installed"
        case .notConfigured: "Not signed in"
        case .apiKeyOnly: "API key has no limits to show"
        case .keychainConsentRequired: "Grok Build's login is encrypted. Turn it on in Settings to allow Keychain access."
        case .keychainDenied: "Allow Keychain access for 'Cursor Safe Storage' and relaunch Headroom."
        case let .noPlan(tag):
            switch tag {
            case "no copilot plan": "This GitHub account has no Copilot plan"
            case "subscription ended": "This GitHub account's Copilot subscription has ended"
            case "unsupported host": "Unsupported enterprise host"
            case "no usage limit": "No usage limit reported"
            case "team account": "Team account usage isn't reported"
            case "period ended": "Usage period has ended"
            case "unlimited": "Unlimited plan"
            default: tag
            }
        case .loginExpired: "Login expired"
        case let .unauthorized(status): "Login rejected (HTTP \(status))"
        case .rateLimited: "Rate limited by provider"
        case let .network(tag): "Network error (\(tag))"
        case let .httpStatus(code): "HTTP \(code)"
        case let .unexpectedFormat(tag): "Unexpected response format (\(tag))"
        case let .cliFailed(tag): "CLI failed (\(tag))"
        case let .unexpected(message): message
        }
    }
}

public protocol UsageProvider: Sendable {
    var id: ProviderID { get }
    /// Whether credentials exist on this Mac. Cheap; used for auto-detection.
    func isConfigured() -> Bool
    func fetch() async throws -> ProviderSnapshot
}

/// Token counts in the shape Headroom prices them.
public struct TokenCounts: Sendable, Equatable {
    /// Uncached input tokens.
    public var input: Int64 = 0
    public var output: Int64 = 0
    /// 5-minute prompt cache writes.
    public var cacheWrite: Int64 = 0
    /// 1-hour prompt cache writes.
    public var cacheWrite1h: Int64 = 0
    public var cacheRead: Int64 = 0

    public init(
        input: Int64 = 0, output: Int64 = 0,
        cacheWrite: Int64 = 0, cacheWrite1h: Int64 = 0, cacheRead: Int64 = 0)
    {
        self.input = input
        self.output = output
        self.cacheWrite = cacheWrite
        self.cacheWrite1h = cacheWrite1h
        self.cacheRead = cacheRead
    }

    public var total: Int64 { input + output + cacheWrite + cacheWrite1h + cacheRead }
    public var isZero: Bool { total == 0 }

    public static func += (lhs: inout TokenCounts, rhs: TokenCounts) {
        lhs.input += rhs.input
        lhs.output += rhs.output
        lhs.cacheWrite += rhs.cacheWrite
        lhs.cacheWrite1h += rhs.cacheWrite1h
        lhs.cacheRead += rhs.cacheRead
    }

    public static prefix func - (t: TokenCounts) -> TokenCounts {
        TokenCounts(
            input: -t.input, output: -t.output,
            cacheWrite: -t.cacheWrite, cacheWrite1h: -t.cacheWrite1h, cacheRead: -t.cacheRead)
    }
}

/// One model response from a local log or database.
public struct UsageRecord: Sendable, Equatable {
    public var timestamp: Date
    public var model: String
    public var tokens: TokenCounts

    public init(timestamp: Date, model: String, tokens: TokenCounts) {
        self.timestamp = timestamp
        self.model = model
        self.tokens = tokens
    }
}
