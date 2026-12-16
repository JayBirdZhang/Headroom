import Foundation

/// The call GitHub's own clients make for a user's Copilot quotas. It isn't documented, but the
/// Copilot SDK's types describe it and the rules here follow VS Code's `parseQuotas`.
enum CopilotUsageAPI {
    // MARK: Wire types

    struct Report: Decodable {
        var sku: String?
        var plan: String?
        var tokenBasedBilling: Bool?
        var quotaResetDateUTC: String?
        var quotaResetDate: String?
        var limitedUserResetDate: String?
        var snapshots: [String: Entry]?
        var monthlyQuotas: [String: LossyNumber]?
        var limitedUserQuotas: [String: LossyNumber]?

        enum CodingKeys: String, CodingKey {
            case sku = "access_type_sku"
            case plan = "copilot_plan"
            case tokenBasedBilling = "token_based_billing"
            case quotaResetDateUTC = "quota_reset_date_utc"
            case quotaResetDate = "quota_reset_date"
            case limitedUserResetDate = "limited_user_reset_date"
            case snapshots = "quota_snapshots"
            case monthlyQuotas = "monthly_quotas"
            case limitedUserQuotas = "limited_user_quotas"
        }
    }

    /// A quota that is null or unreadable is one quota lost, not the report.
    struct Entry: Decodable {
        var quota: Quota?

        init(from decoder: any Decoder) throws {
            quota = try? Quota(from: decoder)
        }
    }

    struct Quota: Decodable {
        var unlimited: Bool?
        var entitlement: LossyNumber?
        var remaining: LossyNumber?
        var percentRemaining: LossyNumber?
        var resetAt: LossyNumber?

        /// The SDK documents an entitlement of -1 as this too.
        var isUnlimited: Bool { unlimited == true || entitlement?.value == -1 }

        enum CodingKeys: String, CodingKey {
            case unlimited
            case entitlement
            case remaining
            case percentRemaining = "percent_remaining"
            case resetAt = "quota_reset_at"
        }
    }

    /// A number, sometimes as a string. Anything else counts as absent rather than failing the report.
    struct LossyNumber: Decodable {
        var value: Double?

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            let number = (try? container.decode(Double.self)) ?? (try? container.decode(String.self)).flatMap(Double.init)
            value = number.flatMap { $0.isFinite ? $0 : nil }
        }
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
        var request = URLRequest(
            url: origin.appendingPathComponent("copilot_internal/user"),
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Headroom", forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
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
        guard let report = try? JSONDecoder().decode(Report.self, from: data) else {
            throw ProviderError.unexpectedFormat("invalid JSON")
        }
        return try snapshot(from: report)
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
            let unmetered = billedByTokens || report.snapshots?.values.contains { $0.quota?.isUnlimited == true } == true
            throw ProviderError.noPlan(unmetered ? "unlimited" : "no copilot plan")
        }
        return ProviderSnapshot(
            provider: .copilot, plan: planName(report), windows: windows, source: .cli, fetchedAt: now)
    }

    private static func window(_ report: Report, key: String, id: String, title: String, reset: Date?) -> LimitWindow? {
        let quota = report.snapshots?[key]?.quota
        if quota?.isUnlimited == true { return nil }
        var remaining: Double?
        var ends = reset
        // A snapshot decides, unless it has no entitlement to speak of, as on Free's premium
        // requests. Under token billing `has_quota` is always false, so it says nothing.
        if let quota, quota.entitlement?.value != 0 {
            remaining = quota.percentRemaining?.value ?? share(quota.remaining?.value, of: quota.entitlement?.value)
            if let at = quota.resetAt?.value, at > 0 { ends = Date(timeIntervalSince1970: at) }
        } else {
            // Older Free accounts report what's left beside the month's allotment.
            remaining = share(report.limitedUserQuotas?[key]?.value, of: report.monthlyQuotas?[key]?.value)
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
