import Foundation

/// The call GitHub's own clients make for a user's Copilot quotas. It isn't documented, but the
/// Copilot SDK's types describe it and the rules here follow VS Code's `parseQuotas`.
enum CopilotUsageAPI {
    // MARK: Wire types

    struct Report {
        var sku: String?
        var plan: String?
        var tokenBasedBilling: Bool?
        var quotaResetDateUTC: String?
        var quotaResetDate: String?
        var limitedUserResetDate: String?
        var snapshots: [String: Quota]?
        var monthlyQuotas: [String: Double]?
        var limitedUserQuotas: [String: Double]?
    }

    struct Quota {
        var unlimited: Bool?
        var entitlement: Double?
        var remaining: Double?
        var percentRemaining: Double?
        var resetAt: Double?

        /// The SDK documents an entitlement of -1 as this too.
        var isUnlimited: Bool { unlimited == true || entitlement == -1 }
    }

    static func decode(_ data: Data) throws -> Report {
        guard let root = JSON.object(data) else { throw ProviderError.unexpectedFormat("invalid JSON") }
        func numbers(_ raw: Any?) throws -> [String: Double]? {
            try JSON.optional(raw, JSON.dict)?.compactMapValues(JSON.lossyDouble)
        }
        // A quota that is null or unreadable is one quota lost, not the report.
        let snapshots: [String: Quota]? = try JSON.optional(root["quota_snapshots"], JSON.dict)?.compactMapValues { raw in
            guard let q = JSON.dict(raw) else { return nil }
            let unlimited = JSON.bool(q["unlimited"])
            if unlimited == nil, let flag = q["unlimited"], !(flag is NSNull) { return nil }
            return Quota(
                unlimited: unlimited,
                entitlement: JSON.lossyDouble(q["entitlement"]),
                remaining: JSON.lossyDouble(q["remaining"]),
                percentRemaining: JSON.lossyDouble(q["percent_remaining"]),
                resetAt: JSON.lossyDouble(q["quota_reset_at"]))
        }
        return Report(
            sku: try JSON.optional(root["access_type_sku"], JSON.string),
            plan: try JSON.optional(root["copilot_plan"], JSON.string),
            tokenBasedBilling: try JSON.optional(root["token_based_billing"], JSON.bool),
            quotaResetDateUTC: try JSON.optional(root["quota_reset_date_utc"], JSON.string),
            quotaResetDate: try JSON.optional(root["quota_reset_date"], JSON.string),
            limitedUserResetDate: try JSON.optional(root["limited_user_reset_date"], JSON.string),
            snapshots: snapshots,
            monthlyQuotas: try numbers(root["monthly_quotas"]),
            limitedUserQuotas: try numbers(root["limited_user_quotas"]))
    }

    // MARK: Fetch

    /// Where a host's API is. A token only goes to GitHub, GitHub Enterprise Cloud (`*.ghe.com`) or
    /// this Mac (for tests), never to any other host named in a file.
    static func origin(host raw: String) -> URL? {
        guard let c = URLComponents(string: raw.contains("://") ? raw : "https://\(raw)"),
              let scheme = c.scheme?.lowercased(), let host = c.host?.lowercased()
        else { return nil }
        var origin = URLComponents()
        if HTTP.isLoopback(scheme: scheme, host: host) {
            origin.scheme = scheme
            origin.host = c.host
            origin.port = c.port
            return origin.url
        }
        guard scheme == "https", c.port == nil, host == "github.com" || host.hasSuffix(".ghe.com") else { return nil }
        origin.scheme = "https"
        origin.host = host.hasPrefix("api.") ? host : "api.\(host)"
        return origin.url
    }

    /// GitHub's API doesn't redirect this call, so the token follows none.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void)
        {
            completionHandler(nil)
        }
    }

    /// Not through `HTTP.send`: telling a 403 rate limit from a refusal takes its body and headers.
    static func fetch(origin: URL, token: String, session: URLSession) async throws -> ProviderSnapshot {
        let request = HTTP.jsonRequest(
            origin.appendingPathComponent("copilot_internal/user"),
            headers: [("Authorization", "Bearer \(token)")])
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: NoRedirects())
        } catch {
            throw ProviderError.network(HTTP.safeNetworkTag(error))
        }
        guard let http = response as? HTTPURLResponse else { throw ProviderError.unexpectedFormat("no HTTP response") }
        var retryAfter: TimeInterval? {
            http.value(forHTTPHeaderField: "Retry-After").flatMap { HTTP.retryAfter($0) }
        }
        switch http.statusCode {
        case 200..<300: break
        case 401: throw ProviderError.unauthorized(status: 401)
        case 403:
            // The rate limit is per GitHub user, and `gh` and everything else share it.
            guard String(decoding: data, as: UTF8.self).lowercased().contains("rate limit") else {
                throw ProviderError.unauthorized(status: 403)
            }
            throw ProviderError.rateLimited(retryAfter: retryAfter)
        case 404: throw ProviderError.noPlan("no copilot plan")
        case 429: throw ProviderError.rateLimited(retryAfter: retryAfter)
        default: throw HTTP.failure(providerName: "GitHub", status: http.statusCode)
        }
        return try snapshot(from: try decode(data))
    }

    // MARK: Mapping

    /// All of them run for a calendar month. `chat` and `completions` are unlimited on paid plans.
    static func snapshot(from report: Report, now: Date = Date()) throws -> ProviderSnapshot {
        if report.sku == "subscription_ended" { throw ProviderError.noPlan("subscription ended") }
        let reset = [report.quotaResetDateUTC, report.quotaResetDate, report.limitedUserResetDate]
            .lazy.compactMap { $0.flatMap(parseResetDate) }.first
        let billedByTokens = report.tokenBasedBilling == true
        let windows = [
            ("premium_interactions", "premium", billedByTokens ? "AI Credits" : "Premium"),
            ("chat", "chat", "Chat"),
            ("completions", "completions", "Completions"),
        ].compactMap { key, id, title in window(report, key: key, id: id, title: title, reset: reset) }

        // A seat billed by tokens, or on a pool with no budget per user, has no share to report.
        guard !windows.isEmpty else {
            let unmetered = billedByTokens || report.snapshots?.values.contains { $0.isUnlimited } == true
            throw ProviderError.noPlan(unmetered ? "unlimited" : "no copilot plan")
        }
        return ProviderSnapshot(
            provider: .copilot, plan: planName(report), windows: windows, source: .cli, fetchedAt: now)
    }

    private static func window(_ report: Report, key: String, id: String, title: String, reset: Date?) -> LimitWindow? {
        let quota = report.snapshots?[key]
        if quota?.isUnlimited == true { return nil }
        var remaining: Double?
        var ends = reset
        // A snapshot decides, unless it has no entitlement to speak of, as on Free's premium
        // requests. Under token billing `has_quota` is always false, so it says nothing.
        if let quota, quota.entitlement != 0 {
            remaining = quota.percentRemaining ?? share(quota.remaining, of: quota.entitlement)
            if let at = quota.resetAt, at > 0 { ends = Date(timeIntervalSince1970: at) }
        } else {
            // Older Free accounts report what's left beside the month's allotment.
            remaining = share(report.limitedUserQuotas?[key], of: report.monthlyQuotas?[key])
        }
        guard let remaining else { return nil }
        return LimitWindow(
            id: id, title: title, usedPercent: min(max(100 - remaining, 0), 100),
            resetsAt: ends, durationSeconds: LimitWindow.monthSeconds(endingAt: ends))
    }

    private static func share(_ part: Double?, of whole: Double?) -> Double? {
        guard let part, let whole, whole > 0 else { return nil }
        return part / whole * 100
    }

    /// `quota_reset_date` is a day, the others an instant.
    private static func parseResetDate(_ raw: String) -> Date? {
        parseISODate(raw) ?? parseISODate("\(raw)T00:00:00Z")
    }

    /// As VS Code names them. `individual` is what GitHub sells as Pro.
    private static func planName(_ report: Report) -> String? {
        switch report.sku {
        case "free_limited_copilot": return "Free"
        case "free_educational_quota": return "Education"
        default: break
        }
        switch report.plan {
        case "individual_edu": return "Education"
        case "individual": return "Pro"
        case "individual_pro": return "Pro+"
        case "individual_max": return "Max"
        case "business": return "Business"
        case "enterprise": return "Enterprise"
        default: return nil
        }
    }
}
