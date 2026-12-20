import Foundation

/// Read-only calls to the endpoint Cursor's own dashboard uses (cursor.com/dashboard → Usage).
enum CursorUsageAPI {
    static let baseURL = URL(string: "https://cursor.com")!
    static let sessionCookie = "WorkosCursorSessionToken"

    // MARK: Wire types

    struct Summary {
        var billingCycleStart: String?
        var billingCycleEnd: String?
        var membershipType: String?
        var isUnlimited: Bool?
        var individualUsage: Individual?
        var teamUsage: Team?
    }

    struct Individual {
        var plan: Plan?
        var onDemand: Amount?
        var overall: Amount?
    }

    struct Team {
        var onDemand: Amount?
        var pooled: Amount?
    }

    /// Money values are in cents; `*PercentUsed` are already percentages (0.36 means 0.36%).
    struct Plan {
        var enabled: Bool?
        var used: Int?
        var limit: Int?
        var autoPercentUsed: Double?
        var apiPercentUsed: Double?
        var totalPercentUsed: Double?
    }

    struct Amount {
        var enabled: Bool?
        var used: Int?
        var limit: Int?
    }

    // MARK: Fetch

    static func fetch(cookieHeader: String, source: DataSource, session: URLSession) async throws -> ProviderSnapshot {
        let request = HTTP.jsonRequest(
            baseURL.appendingPathComponent("api/usage-summary"),
            headers: [("Cookie", cookieHeader)])
        let data = try await HTTP.send(request, session: session, providerName: "Grok Build")
        let summary = try decode(data)
        var snapshot = try limitedSnapshot(from: summary)
        snapshot.source = source
        return snapshot
    }

    static func decode(_ data: Data) throws -> Summary {
        guard let root = JSON.object(data) else { throw ProviderError.unexpectedFormat("invalid JSON") }
        func amount(_ raw: Any?) throws -> Amount? {
            guard let d = try JSON.optional(raw, JSON.dict) else { return nil }
            return Amount(
                enabled: try JSON.optional(d["enabled"], JSON.bool), used: try JSON.optional(d["used"], JSON.int),
                limit: try JSON.optional(d["limit"], JSON.int))
        }
        func plan(_ raw: Any?) throws -> Plan? {
            guard let d = try JSON.optional(raw, JSON.dict) else { return nil }
            return Plan(
                enabled: try JSON.optional(d["enabled"], JSON.bool), used: try JSON.optional(d["used"], JSON.int),
                limit: try JSON.optional(d["limit"], JSON.int),
                autoPercentUsed: try JSON.optional(d["autoPercentUsed"], JSON.double),
                apiPercentUsed: try JSON.optional(d["apiPercentUsed"], JSON.double),
                totalPercentUsed: try JSON.optional(d["totalPercentUsed"], JSON.double))
        }
        let individual = try JSON.optional(root["individualUsage"], JSON.dict).map {
            Individual(plan: try plan($0["plan"]), onDemand: try amount($0["onDemand"]), overall: try amount($0["overall"]))
        }
        let team = try JSON.optional(root["teamUsage"], JSON.dict).map {
            Team(onDemand: try amount($0["onDemand"]), pooled: try amount($0["pooled"]))
        }
        return Summary(
            billingCycleStart: try JSON.optional(root["billingCycleStart"], JSON.string),
            billingCycleEnd: try JSON.optional(root["billingCycleEnd"], JSON.string),
            membershipType: try JSON.optional(root["membershipType"], JSON.string),
            isUnlimited: try JSON.optional(root["isUnlimited"], JSON.bool),
            individualUsage: individual,
            teamUsage: team)
    }

    // MARK: Mapping

    /// The snapshot, or `noPlan` when there is no limit to show.
    static func limitedSnapshot(from s: Summary, now: Date = Date()) throws -> ProviderSnapshot {
        let result = snapshot(from: s, now: now)
        guard !result.windows.isEmpty else {
            throw ProviderError.noPlan(s.isUnlimited == true ? "unlimited" : "no usage limit")
        }
        return result
    }

    /// One window per billing cycle: the plan's included usage, split into Auto and API
    /// (named models) when Cursor reports them separately. Team plans without an individual
    /// plan fall back to the member's cap, then the shared pool.
    static func snapshot(from s: Summary, now: Date = Date()) -> ProviderSnapshot {
        let start = s.billingCycleStart.flatMap(parseISODate)
        let end = s.billingCycleEnd.flatMap(parseISODate)
        let duration: Int? = if let start, let end, end > start {
            Int(end.timeIntervalSince(start))
        } else {
            LimitWindow.monthSeconds(endingAt: end)
        }

        func window(_ id: String, _ title: String, _ percent: Double, modelSpecific: Bool = false) -> LimitWindow {
            LimitWindow(
                id: id, title: title, usedPercent: min(max(percent, 0), 100),
                resetsAt: end, durationSeconds: duration, isModelSpecific: modelSpecific)
        }
        func percent(_ used: Int?, _ limit: Int?) -> Double? {
            guard let used, let limit, limit > 0 else { return nil }
            return Double(used) / Double(limit) * 100
        }

        var windows: [LimitWindow] = []
        let plan = s.individualUsage?.plan
        let total = plan?.totalPercentUsed
            ?? percent(plan?.used, plan?.limit)
            ?? percent(s.individualUsage?.overall?.used, s.individualUsage?.overall?.limit)
            ?? percent(s.teamUsage?.pooled?.used, s.teamUsage?.pooled?.limit)
        if s.isUnlimited != true, let total {
            windows.append(window("monthly", "Billing cycle", total))
            if let auto = plan?.autoPercentUsed { windows.append(window("monthly-auto", "Auto", auto, modelSpecific: true)) }
            if let api = plan?.apiPercentUsed { windows.append(window("monthly-api", "API models", api, modelSpecific: true)) }
        }

        // On-demand spend beyond the plan, like Claude's extra usage.
        var extra: ExtraUsageSpend?
        if let od = s.individualUsage?.onDemand ?? s.teamUsage?.onDemand, od.enabled == true || (od.used ?? 0) > 0 {
            extra = ExtraUsageSpend(
                used: Double(od.used ?? 0) / 100, limit: od.limit.map { Double($0) / 100 }, currency: "USD")
        }

        return ProviderSnapshot(
            provider: .cursor,
            plan: s.membershipType.map(formatPlan),
            windows: windows,
            extraUsage: extra,
            source: .cli,
            fetchedAt: now)
    }

    static func formatPlan(_ raw: String) -> String {
        switch raw.lowercased() {
        case "free", "hobby": "Hobby"
        case "free_trial": "Trial"
        case "pro": "Pro"
        case "pro_plus", "pro+": "Pro+"
        case "ultra": "Ultra"
        case "team", "business": "Teams"
        case "enterprise": "Enterprise"
        default: raw.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}
