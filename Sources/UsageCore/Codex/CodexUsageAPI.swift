import Foundation

/// Read-only calls to the ChatGPT backend endpoint the Codex CLI uses for usage limits.
/// Adapted from Tinybar (MIT) to Headroom's streaming `JSONScanner` parser.
enum CodexUsageAPI {
    static let baseURL = URL(string: "https://chatgpt.com/backend-api")!

    // MARK: Wire types

    struct UsageResponse: Equatable {
        var planType: String?
        var rateLimit: RateLimit?
        var additionalRateLimits: [AdditionalRateLimit] = []
        var hasKnownField = false
    }

    struct RateLimit: Equatable {
        var primaryWindow: Window?
        var secondaryWindow: Window?
    }

    struct Window: Equatable {
        var usedPercent: Double
        var resetAt: Int?
        var limitWindowSeconds: Int?
    }

    struct AdditionalRateLimit: Equatable {
        var limitName: String?
        var rateLimit: RateLimit?
    }

    // MARK: Streaming decode

    private static func scanWindow(_ scanner: inout JSONScanner, depth: Int) -> (ok: Bool, value: Window?) {
        if scanner.peek() == 0x6E { return (scanner.scanNull(), nil) }
        guard scanner.peek() == 0x7B else { return (scanner.skipValue(depth: depth), nil) }
        var usedPercent: Double?
        var resetAt: Int?
        var limitWindowSeconds: Int?
        var valid = true
        let ok = scanner.scanObject(depth: depth) { key, s in
            if s.equals(key, ascii: "used_percent") {
                if let p = s.peek(), p == 0x2D || (p >= 0x30 && p <= 0x39) {
                    var v: Double = 0
                    guard s.scanDouble(&v) else { return false }
                    if v.isFinite { usedPercent = v } else { valid = false }
                    return true
                }
                valid = false
                return s.skipValue(depth: depth + 1)
            }
            if s.equals(key, ascii: "reset_at") {
                if s.peek() == 0x6E { resetAt = nil; return s.scanNull() }
                if let p = s.peek(), p == 0x2D || (p >= 0x30 && p <= 0x39) {
                    switch s.scanExactInt64() {
                    case let .exact(v):
                        resetAt = Int(exactly: v)
                        return true
                    case .notExact:
                        valid = false
                        return true
                    case .syntaxError:
                        return false
                    }
                }
                valid = false
                return s.skipValue(depth: depth + 1)
            }
            if s.equals(key, ascii: "limit_window_seconds") {
                if s.peek() == 0x6E { limitWindowSeconds = nil; return s.scanNull() }
                if let p = s.peek(), p == 0x2D || (p >= 0x30 && p <= 0x39) {
                    switch s.scanExactInt64() {
                    case let .exact(v):
                        limitWindowSeconds = Int(exactly: v)
                        return true
                    case .notExact:
                        valid = false
                        return true
                    case .syntaxError:
                        return false
                    }
                }
                valid = false
                return s.skipValue(depth: depth + 1)
            }
            return s.skipValue(depth: depth + 1)
        }
        guard ok, valid, let usedPercent else { return (ok, nil) }
        return (true, Window(usedPercent: usedPercent, resetAt: resetAt, limitWindowSeconds: limitWindowSeconds))
    }

    private static func scanRateLimit(_ scanner: inout JSONScanner, depth: Int) -> (ok: Bool, value: RateLimit?) {
        if scanner.peek() == 0x6E { return (scanner.scanNull(), nil) }
        guard scanner.peek() == 0x7B else { return (scanner.skipValue(depth: depth), nil) }
        var primary: Window?
        var secondary: Window?
        let ok = scanner.scanObject(depth: depth) { key, s in
            if s.equals(key, ascii: "primary_window") {
                let (wOk, w) = scanWindow(&s, depth: depth + 1)
                primary = w
                return wOk
            }
            if s.equals(key, ascii: "secondary_window") {
                let (wOk, w) = scanWindow(&s, depth: depth + 1)
                secondary = w
                return wOk
            }
            return s.skipValue(depth: depth + 1)
        }
        return (ok, ok ? RateLimit(primaryWindow: primary, secondaryWindow: secondary) : nil)
    }

    private static func scanAdditionalLimit(_ scanner: inout JSONScanner, depth: Int) -> (ok: Bool, value: AdditionalRateLimit?) {
        guard scanner.peek() == 0x7B else { return (scanner.skipValue(depth: depth), nil) }
        var limitName: String?
        var rateLimit: RateLimit?
        var valid = true
        let ok = scanner.scanObject(depth: depth) { key, s in
            if s.equals(key, ascii: "limit_name") {
                if s.peek() == 0x6E { limitName = nil; return s.scanNull() }
                if s.peek() == 0x22 {
                    guard let raw = s.scanString() else { return false }
                    limitName = s.decodeString(raw)
                    return true
                }
                valid = false
                return s.skipValue(depth: depth + 1)
            }
            if s.equals(key, ascii: "rate_limit") {
                let (rOk, r) = scanRateLimit(&s, depth: depth + 1)
                rateLimit = r
                return rOk
            }
            return s.skipValue(depth: depth + 1)
        }
        guard ok, valid else { return (ok, nil) }
        return (true, AdditionalRateLimit(limitName: limitName, rateLimit: rateLimit))
    }

    static func decodeUsage(_ data: Data) throws -> UsageResponse {
        var response = UsageResponse()
        enum Outcome { case ok, html, invalid }
        let outcome: Outcome = data.withUnsafeBytes { buf in
            guard var scanner = JSONScanner(buf) else { return .invalid }
            scanner.skipUTF8BOM()
            scanner.skipWhitespace()
            if scanner.peek() == 0x3C { return .html } // '<'
            let ok = scanner.scanObject(depth: 0) { key, s in
                if s.equals(key, ascii: "plan_type") {
                    response.hasKnownField = true
                    if s.peek() == 0x6E { response.planType = nil; return s.scanNull() }
                    if s.peek() == 0x22 {
                        guard let raw = s.scanString() else { return false }
                        response.planType = s.decodeString(raw)
                        return true
                    }
                    response.planType = nil
                    return s.skipValue(depth: 1)
                }
                if s.equals(key, ascii: "rate_limit") {
                    response.hasKnownField = true
                    let (rOk, r) = scanRateLimit(&s, depth: 1)
                    response.rateLimit = r
                    return rOk
                }
                if s.equals(key, ascii: "additional_rate_limits") {
                    response.hasKnownField = true
                    if s.peek() == 0x6E { response.additionalRateLimits = []; return s.scanNull() }
                    guard s.peek() == 0x5B else {
                        response.additionalRateLimits = []
                        return s.skipValue(depth: 1)
                    }
                    var items: [AdditionalRateLimit] = []
                    let aOk = s.scanArray(depth: 1) { _, elem in
                        let (eOk, item) = scanAdditionalLimit(&elem, depth: 2)
                        if let item { items.append(item) }
                        return eOk
                    }
                    guard aOk else { return false }
                    response.additionalRateLimits = items
                    return true
                }
                if s.equals(key, ascii: "credits") {
                    response.hasKnownField = true
                    return s.skipValue(depth: 1)
                }
                return s.skipValue(depth: 1)
            }
            return ok && scanner.isAtEndAfterWhitespace() ? .ok : .invalid
        }
        switch outcome {
        case .ok: return response
        case .html: throw ProviderError.unexpectedFormat("HTML instead of JSON")
        case .invalid: throw ProviderError.unexpectedFormat("invalid JSON")
        }
    }

    // MARK: Requests

    static func request(creds: CodexCredentials, timeout: TimeInterval = 20) -> URLRequest {
        var request = URLRequest(
            url: baseURL.appendingPathComponent("wham/usage"),
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: timeout)
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let accountId = creds.accountId {
            request.setValue(accountId, forHTTPHeaderField: "ChatGPT-Account-Id")
        }
        return request
    }

    static func fetchUsage(_ creds: CodexCredentials, session: URLSession) async throws -> UsageResponse {
        let data = try await HTTP.send(request(creds: creds), session: session, providerName: "Codex")
        let usage = try decodeUsage(data)
        guard usage.hasKnownField else { throw ProviderError.unexpectedFormat("missing rate_limit") }
        return usage
    }

    static let userAgent: String = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        return "Headroom (Mac OS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion); \(arch))"
    }()

    // MARK: Mapping

    static func snapshot(from usage: UsageResponse, now: Date = Date()) -> ProviderSnapshot {
        var windows: [LimitWindow] = []
        var seen: Set<String> = []
        for (window, fallbackID) in [(usage.rateLimit?.primaryWindow, "primary"), (usage.rateLimit?.secondaryWindow, "secondary")] {
            guard let window else { continue }
            let mapped = limitWindow(window, idPrefix: nil, fallbackID: fallbackID, titlePrefix: nil)
            if seen.insert(mapped.id).inserted { windows.append(mapped) }
        }
        for extra in usage.additionalRateLimits {
            let name = extra.limitName?.trimmingCharacters(in: .whitespaces)
            let display = name.flatMap { $0.isEmpty ? nil : $0 }
            let slug = slugify(display ?? "extra")
            for (window, fallbackID) in [(extra.rateLimit?.primaryWindow, "primary"), (extra.rateLimit?.secondaryWindow, "secondary")] {
                guard let window else { continue }
                var mapped = limitWindow(window, idPrefix: slug, fallbackID: fallbackID, titlePrefix: display)
                mapped.isModelSpecific = true
                if seen.insert(mapped.id).inserted { windows.append(mapped) }
            }
        }
        return ProviderSnapshot(
            provider: .codex,
            plan: usage.planType.flatMap { $0.isEmpty ? nil : formatPlan($0) },
            windows: windows,
            source: .cli,
            fetchedAt: now)
    }

    private static func limitWindow(_ w: Window, idPrefix: String?, fallbackID: String, titlePrefix: String?) -> LimitWindow {
        let duration = w.limitWindowSeconds.flatMap { $0 > 0 ? $0 : nil }
        let kind = WindowKind(durationSeconds: duration)
        let base = kind.idComponent ?? fallbackID
        let title = WindowKind.title(durationSeconds: duration)
        return LimitWindow(
            id: idPrefix.map { "\($0)-\(base)" } ?? base,
            title: titlePrefix.map { "\($0) \(title)" } ?? title,
            usedPercent: min(max(w.usedPercent, 0), 100),
            resetsAt: w.resetAt.map { Date(timeIntervalSince1970: TimeInterval($0)) },
            durationSeconds: duration)
    }

    static func formatPlan(_ raw: String) -> String {
        switch raw.lowercased() {
        case "pro": "Pro"
        case "plus": "Plus"
        case "team": "Team"
        case "business": "Business"
        case "enterprise": "Enterprise"
        case "edu": "Edu"
        case "free": "Free"
        default: raw.prefix(1).uppercased() + raw.dropFirst()
        }
    }

    static func slugify(_ s: String) -> String {
        let lowered = s.lowercased()
        let mapped = lowered.map { $0.isLetter || $0.isNumber ? $0 : "-" }
        return String(mapped).split(separator: "-").joined(separator: "-")
    }
}
