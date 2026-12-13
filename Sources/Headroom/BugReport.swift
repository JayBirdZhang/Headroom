import Darwin
import Foundation
import UsageCore

/// A pre-filled bug report link for GitHub or the Google Form.
/// Nothing is sent by the app: the person reads and edits every field first, then opens it in their browser.
/// Built only from a fixed list of safe fields, with a final redactor as a second line of defense.
struct BugReport: Equatable, Sendable {
    enum Destination: Equatable, Sendable {
        case github
        case form
    }

    struct ProviderState: Equatable, Sendable {
        var name: String
        var isBeta: Bool = false
        var usesBrowser: Bool = false
        var problem: ReadingProblem?
        var fetchedAt: Date?
    }

    var whatHappened: String = ""
    var appVersion: String
    var macOSVersion: String
    var macModel: String
    var providers: String

    // MARK: - Destinations

    static let repository = "https://github.com/JayBirdZhang/Headroom"

    enum Form {
        static let url = "https://docs.google.com/forms/d/e/1FAIpQLScvJkGlOBwQI3JvHHAyL8ovMlIYzxm2XAJmrmlGDR2SG6ohGQ/viewform"
        static let whatHappened = "entry.1758332674"
        static let appVersion = "entry.828615140"
        static let macOSVersion = "entry.66267690"
        static let macModel = "entry.1164944663"
        static let providers = "entry.1330746366"
        // entry.1938052329 is Contact email — intentionally never filled.
    }

    /// Google rejects very long URLs with HTTP 400; this leaves room for headers and cookies.
    static let formLimit = 6000
    /// Signed-out visitors go through github.com/login, which percent-encodes the URL again.
    static let issueLimit = 4500

    // MARK: - Building from app state

    @MainActor
    static func make(
        model: UsageModel,
        preferences: Preferences = .shared,
        now: Date = Date(),
        redactor: Redactor = Redactor()
    ) -> BugReport {
        let fetched = Dictionary(model.gauges.map { ($0.id, $0.fetchedAt) }, uniquingKeysWith: { first, _ in first })
        let entries = model.orderedSources
            .filter { model.isProviderEnabled($0) }
            .map { source in
                ProviderState(
                    name: source.name,
                    isBeta: source.isBeta,
                    usesBrowser: source.provider == .gemini && model.gemini == .browser,
                    problem: model.problems[source.provider],
                    fetchedAt: fetched[source.id] ?? nil)
            }
        return make(
            providers: entries,
            layout: preferences.layout,
            chart: preferences.chart,
            now: now,
            redactor: redactor)
    }

    static func make(
        cache: LimitCache,
        hidden: Set<String> = [],
        shown: Set<String> = [],
        order: [String] = [],
        layout: GlanceLayout = .meters,
        chart: ChartStyle = .bars,
        now: Date = Date(),
        appVersion: String = Diagnostics.appVersion(),
        macOSVersion: String = Diagnostics.macOSVersion(),
        macModel: String = Diagnostics.macModel(),
        redactor: Redactor = Redactor()
    ) -> BugReport {
        let entries = LimitCache.orderedSources(order: order)
            .filter { cache.isEnabled($0, hidden: hidden, shown: shown) }
            .map { source in
                ProviderState(
                    name: source.name,
                    isBeta: source.isBeta,
                    usesBrowser: source.provider == .gemini && cache.geminiUsesBrowser == true,
                    problem: cache.problems[source.provider],
                    fetchedAt: cache.snapshots[source.provider]?.fetchedAt)
            }
        return make(
            providers: entries,
            layout: layout,
            chart: chart,
            now: now,
            appVersion: appVersion,
            macOSVersion: macOSVersion,
            macModel: macModel,
            redactor: redactor)
    }

    static func make(
        providers: [ProviderState],
        layout: GlanceLayout,
        chart: ChartStyle,
        now: Date = Date(),
        appVersion: String = Diagnostics.appVersion(),
        macOSVersion: String = Diagnostics.macOSVersion(),
        macModel: String = Diagnostics.macModel(),
        redactor: Redactor = Redactor()
    ) -> BugReport {
        var lines: [String] = []
        if providers.isEmpty {
            lines.append("None enabled")
        } else {
            for entry in providers {
                var label = entry.isBeta ? "\(entry.name) (Beta)" : entry.name
                if entry.usesBrowser { label += " (browser)" }
                if let problem = entry.problem {
                    let age = entry.fetchedAt.map { "last read \(When.shortAgo($0, now: now))" } ?? "never read"
                    lines.append("\(label): \(problem.bugReportSummary), \(age)")
                } else if entry.fetchedAt != nil {
                    lines.append("\(label): ok")
                } else {
                    lines.append("\(label): not read yet")
                }
            }
        }
        lines.append("Glance: \(layout.rawValue), Chart: \(chart.rawValue)")
        return BugReport(
            whatHappened: "",
            appVersion: redactor(appVersion),
            macOSVersion: redactor(macOSVersion),
            macModel: redactor(macModel),
            providers: redactor(lines.joined(separator: "\n")))
    }

    // MARK: - URLs

    func issueURL(redactor: Redactor = Redactor()) -> URL {
        sanitized(with: redactor).fitted(limit: Self.issueLimit, cost: Self.githubCost) { report in
            Self.url(Self.repository + "/issues/new", [
                ("template", "bug.yml"),
                ("what", Self.nonEmpty(report.whatHappened)),
                ("version", Self.nonEmpty(report.appVersion)),
                ("macos", Self.nonEmpty(report.macOSVersion)),
                ("mac", Self.nonEmpty(report.macModel)),
                ("providers", Self.nonEmpty(report.providers)),
            ])
        }
    }

    func formURL(redactor: Redactor = Redactor()) -> URL {
        sanitized(with: redactor).fitted(limit: Self.formLimit, cost: { $0.count }) { report in
            Self.url(Form.url, [
                ("usp", "pp_url"),
                (Form.whatHappened, Self.nonEmpty(report.whatHappened)),
                (Form.appVersion, Self.nonEmpty(report.appVersion)),
                (Form.macOSVersion, Self.nonEmpty(report.macOSVersion)),
                (Form.macModel, Self.nonEmpty(report.macModel)),
                (Form.providers, Self.nonEmpty(report.providers)),
            ])
        }
    }

    func sanitized(with redactor: Redactor = Redactor()) -> BugReport {
        BugReport(
            whatHappened: redactor(Self.normalize(whatHappened)),
            appVersion: redactor(Self.normalize(appVersion)),
            macOSVersion: redactor(Self.normalize(macOSVersion)),
            macModel: redactor(Self.normalize(macModel)),
            providers: redactor(Self.normalize(providers)))
    }

    /// Trims long fields until the encoded URL fits within `limit`.
    private func fitted(limit: Int, cost: (String) -> Int, build: (BugReport) -> String) -> URL {
        var report = self
        var built = build(report)
        while cost(built) > limit {
            if report.whatHappened.count >= report.providers.count, report.whatHappened.count > 40 {
                report.whatHappened = Self.shorten(report.whatHappened)
            } else if report.providers.count > 40 {
                report.providers = Self.shorten(report.providers)
            } else if !report.whatHappened.isEmpty {
                report.whatHappened = ""
            } else if !report.providers.isEmpty {
                report.providers = ""
            } else if report.macModel.count > 40 {
                report.macModel = Self.shorten(report.macModel)
            } else if report.macOSVersion.count > 40 {
                report.macOSVersion = Self.shorten(report.macOSVersion)
            } else if report.appVersion.count > 40 {
                report.appVersion = Self.shorten(report.appVersion)
            } else {
                break
            }
            built = build(report)
        }
        return URL(string: built)!
    }

    private static func shorten(_ text: String) -> String {
        let keep = max(text.count * 3 / 4 - 1, 1)
        return String(text.prefix(keep)) + "…"
    }

    private static func normalize(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func nonEmpty(_ text: String) -> String? {
        text.isEmpty ? nil : text
    }

    /// Length of the login redirect URL for signed-out GitHub visitors: non-unreserved scalars triple.
    static func githubCost(_ url: String) -> Int {
        url.count + 2 * url.unicodeScalars.count { !unreserved.contains($0) }
    }

    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// Encodes everything except RFC 3986 unreserved characters so `+`, `&`, `#`, emoji and newlines survive.
    private static func url(_ base: String, _ items: [(String, String?)]) -> String {
        let query = items.compactMap { name, value -> String? in
            guard let value, let encoded = value.addingPercentEncoding(withAllowedCharacters: unreserved) else { return nil }
            return "\(name)=\(encoded)"
        }.joined(separator: "&")
        return query.isEmpty ? base : "\(base)?\(query)"
    }

    // MARK: - Diagnostics

    /// Read lazily only when a bug report is opened; never runs at launch.
    enum Diagnostics {
        /// e.g. "1.0 (1)"
        static func appVersion(info: [String: Any]? = Bundle.main.infoDictionary) -> String {
            let short = (info?["CFBundleShortVersionString"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "?"
            if let build = (info?["CFBundleVersion"] as? String).flatMap({ $0.isEmpty ? nil : $0 }) {
                return "\(short) (\(build))"
            }
            return short
        }

        /// e.g. "15.4.1 (24E248)"
        static func macOSVersion(
            version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
            build: String? = sysctl("kern.osversion")
        ) -> String {
            let number = "\(version.majorVersion).\(version.minorVersion)"
                + (version.patchVersion > 0 ? ".\(version.patchVersion)" : "")
            return build.flatMap { $0.isEmpty ? nil : "\(number) (\($0))" } ?? number
        }

        /// e.g. "Mac16,1 (Apple M4)"
        static func macModel(
            model: String? = sysctl("hw.model"),
            chip: String? = sysctl("machdep.cpu.brand_string")
        ) -> String {
            let hw = model.flatMap { $0.isEmpty ? nil : $0 } ?? "?"
            let cpu = chip?.trimmingCharacters(in: .whitespacesAndNewlines)
            return cpu.flatMap { $0.isEmpty ? nil : "\(hw) (\($0))" } ?? hw
        }

        private static func sysctl(_ name: String) -> String? {
            var size = 0
            guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
            var bytes = [UInt8](repeating: 0, count: size)
            guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return nil }
            return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    // MARK: - Redactor

    /// Second line of defense: removes emails, home/local paths, usernames and token-like strings.
    struct Redactor: Sendable {
        var home: String
        var userNames: [String]

        init(home: String = NSHomeDirectory(), userNames: [String] = [NSFullUserName(), NSUserName()]) {
            self.home = home
            self.userNames = userNames
        }

        /// Fixed words Headroom writes itself, so a user named e.g. "Claude" or "Mac" won't break the report.
        private static let keepWords: Set<String> = [
            "headroom", "claude", "codex", "gemini", "antigravity", "beta", "browser",
            "mac", "macos", "apple", "intel", "meters", "rings", "bars", "line",
            "glance", "chart", "ok", "none", "read", "last", "ago", "http", "json", "html", "cli",
        ]

        func callAsFunction(_ text: String) -> String {
            guard !text.isEmpty else { return text }
            var s = text
            // 1. Auth/cookie headers and known cookie pairs.
            s = replace(#"(?i)\b(?:authorization|cookie)\s*[:=]\s*[^\n;]+"#, in: s) { _ in "<redacted>" }
            s = replace(#"(?i)\bbearer\s+[A-Za-z0-9._~+/=-]{8,}"#, in: s) { _ in "<redacted>" }
            s = replace(#"(?i)\b__Secure-[A-Za-z0-9_-]+=[^\s;,"']+"#, in: s) { _ in "<redacted>" }
            // 2. File URLs and home/local paths (including folder names with spaces such as Application Support).
            let pathSegment = #"(?:/(?:[^\s/"'“”<>)\]},;]+(?: [^\s/"'“”<>)\]},;]+){0,3})(?=/))*"#
            let pathEnd = #"/[^\s"'“”<>)\]},;]+"#
            s = replace(#"file://[^\s"'“”<>)\]}]+"#, in: s) { _ in "<path>" }
            if !home.isEmpty, home != "/" {
                let escapedHome = NSRegularExpression.escapedPattern(for: home)
                s = replace(escapedHome + pathSegment + "(?:" + pathEnd + ")?", in: s) { _ in "~/…" }
            }
            s = replace(#"(?<=^|[\s"'“‘(\[{<:=,])/(?:Users|Volumes|private|var|tmp|Applications|Library)"# + pathSegment + pathEnd, in: s) { _ in "<path>" }
            s = replace(#"(?<=^|[\s"'“‘(\[{<:=,])~"# + pathSegment + pathEnd, in: s) { _ in "~/…" }
            // 3. Emails.
            s = replace(#"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+"#, in: s) { _ in "<email>" }
            // 4. UUIDs / account IDs and known secret prefixes.
            s = replace(#"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"#, in: s) { _ in "<redacted>" }
            s = replace(#"(?<![A-Za-z0-9])(?:sk|pk|gh[pousr]|AIza|eyJ|ya29|xox[baprs])[A-Za-z0-9._/-]{10,}"#, in: s) { _ in "<redacted>" }
            // 5. Long token-like strings: 24+ token chars with both letters & digits, or 24+ hex chars.
            s = replace(#"[A-Za-z0-9._/+=-]{24,}"#, in: s) { match in
                Self.looksLikeToken(match) ? "<redacted>" : match
            }
            // 6. OS username / full name as whole words.
            let names = Set(userNames.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
                .filter { $0.count >= 3 && !Self.keepWords.contains($0.lowercased()) }
                .sorted { $0.count > $1.count }
            for name in names {
                let pattern = #"(?i)(?<![\p{L}\p{N}])"# + NSRegularExpression.escapedPattern(for: name) + #"(?![\p{L}\p{N}])"#
                s = replace(pattern, in: s) { _ in "<user>" }
            }
            return s
        }

        private static func looksLikeToken(_ token: String) -> Bool {
            var hasLetter = false
            var hasDigit = false
            var allHex = true
            for byte in token.utf8 {
                let isDigit = byte >= 0x30 && byte <= 0x39
                let isUpper = byte >= 0x41 && byte <= 0x5A
                let isLower = byte >= 0x61 && byte <= 0x7A
                let isHex = isDigit || (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66)
                if isDigit { hasDigit = true }
                if isUpper || isLower { hasLetter = true }
                if !isHex { allHex = false }
            }
            return (hasLetter && hasDigit) || allHex
        }

        private func replace(_ pattern: String, in text: String, with transform: (String) -> String) -> String {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { return text }
            var out = ""
            var last = 0
            for match in matches {
                out += ns.substring(with: NSRange(location: last, length: match.range.location - last))
                out += transform(ns.substring(with: match.range))
                last = match.range.location + match.range.length
            }
            return out + ns.substring(from: last)
        }
    }
}

extension ReadingProblem {
    /// Format changes and unexpected service/CLI failures are worth reporting from the provider's row.
    var canReport: Bool {
        reason == .badFormat || reason == .unavailable
    }
}
