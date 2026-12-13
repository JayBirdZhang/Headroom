import Foundation

/// Read-only calls to the endpoint Claude Code itself uses for `/usage`.
enum ClaudeUsageAPI {
    static let baseURL = URL(string: "https://api.anthropic.com")!
    static let betaHeader = "oauth-2025-04-20"

    // MARK: Wire types

    private struct Lossy<T: Decodable>: Decodable {
        var value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    struct UsageResponse: Decodable {
        var fiveHour: Window?
        var sevenDay: Window?
        var sevenDayOpus: Window?
        var sevenDaySonnet: Window?
        var extraUsage: ExtraUsage?
        var limits: [LimitEntry]?
        var hasKnownField = false

        enum CodingKeys: String, CodingKey {
            case fiveHour = "five_hour"
            case sevenDay = "seven_day"
            case sevenDayOpus = "seven_day_opus"
            case sevenDaySonnet = "seven_day_sonnet"
            case extraUsage = "extra_usage"
            case limits
        }

        init(
            fiveHour: Window? = nil,
            sevenDay: Window? = nil,
            sevenDayOpus: Window? = nil,
            sevenDaySonnet: Window? = nil,
            extraUsage: ExtraUsage? = nil,
            limits: [LimitEntry]? = nil
        ) {
            self.fiveHour = fiveHour
            self.sevenDay = sevenDay
            self.sevenDayOpus = sevenDayOpus
            self.sevenDaySonnet = sevenDaySonnet
            self.extraUsage = extraUsage
            self.limits = limits
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            fiveHour = try? c.decodeIfPresent(Window.self, forKey: .fiveHour)
            sevenDay = try? c.decodeIfPresent(Window.self, forKey: .sevenDay)
            sevenDayOpus = try? c.decodeIfPresent(Window.self, forKey: .sevenDayOpus)
            sevenDaySonnet = try? c.decodeIfPresent(Window.self, forKey: .sevenDaySonnet)
            extraUsage = try? c.decodeIfPresent(ExtraUsage.self, forKey: .extraUsage)
            limits = (try? c.decodeIfPresent([Lossy<LimitEntry>].self, forKey: .limits))?.compactMap(\.value)
            hasKnownField = c.contains(.fiveHour) || c.contains(.sevenDay) || c.contains(.sevenDayOpus)
                || c.contains(.sevenDaySonnet) || c.contains(.extraUsage) || c.contains(.limits)
        }
    }

    struct Window: Decodable {
        /// Already a percentage, 0–100.
        var utilization: Double?
        var resetsAt: String?

        enum CodingKeys: String, CodingKey {
            case utilization
            case resetsAt = "resets_at"
        }
    }

    /// Newer shape for model-scoped weekly limits.
    struct LimitEntry: Decodable {
        var kind: String?
        var group: String?
        var percent: Double?
        var resetsAt: String?
        var scope: Scope?

        /// The model the limit is scoped to. Nil without one, and for "All models", which is the
        /// plain weekly window again.
        var modelName: String? {
            guard let model = scope?.model else { return nil }
            let id = model.id ?? ""
            if model.displayName?.lowercased() == "all models" || id == "all-models" || id.hasSuffix("-all-models") {
                return nil
            }
            return [model.displayName, model.id]
                .compactMap { $0?.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty }
        }

        struct Scope: Decodable {
            var model: Model?
        }

        struct Model: Decodable {
            var id: String?
            var displayName: String?
            enum CodingKeys: String, CodingKey {
                case id
                case displayName = "display_name"
            }
        }

        enum CodingKeys: String, CodingKey {
            case kind, group, percent, scope
            case resetsAt = "resets_at"
        }
    }

    struct ExtraUsage: Decodable {
        var isEnabled: Bool?
        var monthlyLimit: Double?
        var usedCredits: Double?
        var currency: String?

        enum CodingKeys: String, CodingKey {
            case isEnabled = "is_enabled"
            case monthlyLimit = "monthly_limit"
            case usedCredits = "used_credits"
            case currency
        }
    }

    // MARK: Streaming decode

    private static func scanWindow(_ scanner: inout JSONScanner, depth: Int) -> (ok: Bool, value: Window?) {
        if scanner.peek() == 0x6E { return (scanner.scanNull(), nil) }
        guard scanner.peek() == 0x7B else { return (scanner.skipValue(depth: depth), nil) }
        var utilization: Double?
        var resetsAt: String?
        var valid = true
        let ok = scanner.scanObject(depth: depth) { key, s in
            if s.equals(key, ascii: "utilization") {
                if s.peek() == 0x6E { utilization = nil; return s.scanNull() }
                if let p = s.peek(), p == 0x2D || (p >= 0x30 && p <= 0x39) {
                    var v: Double = 0
                    guard s.scanDouble(&v) else { return false }
                    utilization = v
                    return true
                }
                valid = false
                return s.skipValue(depth: depth + 1)
            }
            if s.equals(key, ascii: "resets_at") {
                if s.peek() == 0x6E { resetsAt = nil; return s.scanNull() }
                if s.peek() == 0x22 {
                    guard let raw = s.scanString() else { return false }
                    resetsAt = s.decodeString(raw)
                    return true
                }
                valid = false
                return s.skipValue(depth: depth + 1)
            }
            return s.skipValue(depth: depth + 1)
        }
        return (ok, valid ? Window(utilization: utilization, resetsAt: resetsAt) : nil)
    }

    private static func scanExtraUsage(_ scanner: inout JSONScanner, depth: Int) -> (ok: Bool, value: ExtraUsage?) {
        if scanner.peek() == 0x6E { return (scanner.scanNull(), nil) }
        guard scanner.peek() == 0x7B else { return (scanner.skipValue(depth: depth), nil) }
        var isEnabled: Bool?
        var monthlyLimit: Double?
        var usedCredits: Double?
        var currency: String?
        var valid = true
        let ok = scanner.scanObject(depth: depth) { key, s in
            if s.equals(key, ascii: "is_enabled") {
                if s.peek() == 0x6E { isEnabled = nil; return s.scanNull() }
                let p = s.peek()
                if p == 0x74 || p == 0x66 {
                    var b = false
                    guard s.scanBool(&b) else { return false }
                    isEnabled = b
                    return true
                }
                valid = false
                return s.skipValue(depth: depth + 1)
            }
            if s.equals(key, ascii: "monthly_limit") {
                if s.peek() == 0x6E { monthlyLimit = nil; return s.scanNull() }
                if let p = s.peek(), p == 0x2D || (p >= 0x30 && p <= 0x39) {
                    var v: Double = 0
                    guard s.scanDouble(&v) else { return false }
                    monthlyLimit = v
                    return true
                }
                valid = false
                return s.skipValue(depth: depth + 1)
            }
            if s.equals(key, ascii: "used_credits") {
                if s.peek() == 0x6E { usedCredits = nil; return s.scanNull() }
                if let p = s.peek(), p == 0x2D || (p >= 0x30 && p <= 0x39) {
                    var v: Double = 0
                    guard s.scanDouble(&v) else { return false }
                    usedCredits = v
                    return true
                }
                valid = false
                return s.skipValue(depth: depth + 1)
            }
            if s.equals(key, ascii: "currency") {
                if s.peek() == 0x6E { currency = nil; return s.scanNull() }
                if s.peek() == 0x22 {
                    guard let raw = s.scanString() else { return false }
                    currency = s.decodeString(raw)
                    return true
                }
                valid = false
                return s.skipValue(depth: depth + 1)
            }
            return s.skipValue(depth: depth + 1)
        }
        return (ok, valid ? ExtraUsage(isEnabled: isEnabled, monthlyLimit: monthlyLimit, usedCredits: usedCredits, currency: currency) : nil)
    }

    private static func scanLimitEntry(_ scanner: inout JSONScanner, depth: Int) -> (ok: Bool, value: LimitEntry?) {
        guard scanner.peek() == 0x7B else { return (scanner.skipValue(depth: depth), nil) }
        var kind: String?
        var group: String?
        var percent: Double?
        var resetsAt: String?
        var scope: LimitEntry.Scope?
        var valid = true

        @inline(__always)
        func readStrictOptionalString(_ s: inout JSONScanner, into out: inout String?, d: Int) -> Bool {
            if s.peek() == 0x6E { out = nil; return s.scanNull() }
            if s.peek() == 0x22 {
                guard let raw = s.scanString() else { return false }
                out = s.decodeString(raw)
                return true
            }
            valid = false
            return s.skipValue(depth: d)
        }

        let ok = scanner.scanObject(depth: depth) { key, s in
            if s.equals(key, ascii: "kind") {
                return readStrictOptionalString(&s, into: &kind, d: depth + 1)
            }
            if s.equals(key, ascii: "group") {
                return readStrictOptionalString(&s, into: &group, d: depth + 1)
            }
            if s.equals(key, ascii: "resets_at") {
                return readStrictOptionalString(&s, into: &resetsAt, d: depth + 1)
            }
            if s.equals(key, ascii: "percent") {
                if s.peek() == 0x6E { percent = nil; return s.scanNull() }
                if let p = s.peek(), p == 0x2D || (p >= 0x30 && p <= 0x39) {
                    var v: Double = 0
                    guard s.scanDouble(&v) else { return false }
                    percent = v
                    return true
                }
                valid = false
                return s.skipValue(depth: depth + 1)
            }
            if s.equals(key, ascii: "scope") {
                if s.peek() == 0x6E { scope = nil; return s.scanNull() }
                guard s.peek() == 0x7B else { valid = false; return s.skipValue(depth: depth + 1) }
                var model: LimitEntry.Model?
                let sOk = s.scanObject(depth: depth + 1) { sk, ss in
                    if ss.equals(sk, ascii: "model") {
                        if ss.peek() == 0x6E { model = nil; return ss.scanNull() }
                        guard ss.peek() == 0x7B else { valid = false; return ss.skipValue(depth: depth + 2) }
                        var id: String?
                        var displayName: String?
                        let mOk = ss.scanObject(depth: depth + 2) { mk, ms in
                            if ms.equals(mk, ascii: "id") {
                                return readStrictOptionalString(&ms, into: &id, d: depth + 3)
                            }
                            if ms.equals(mk, ascii: "display_name") {
                                return readStrictOptionalString(&ms, into: &displayName, d: depth + 3)
                            }
                            return ms.skipValue(depth: depth + 3)
                        }
                        guard mOk else { return false }
                        model = LimitEntry.Model(id: id, displayName: displayName)
                        return true
                    }
                    return ss.skipValue(depth: depth + 2)
                }
                guard sOk else { return false }
                scope = LimitEntry.Scope(model: model)
                return true
            }
            return s.skipValue(depth: depth + 1)
        }
        return (ok, valid ? LimitEntry(kind: kind, group: group, percent: percent, resetsAt: resetsAt, scope: scope) : nil)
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
                if s.equals(key, ascii: "five_hour") {
                    response.hasKnownField = true
                    let (wOk, w) = scanWindow(&s, depth: 1)
                    response.fiveHour = w
                    return wOk
                }
                if s.equals(key, ascii: "seven_day") {
                    response.hasKnownField = true
                    let (wOk, w) = scanWindow(&s, depth: 1)
                    response.sevenDay = w
                    return wOk
                }
                if s.equals(key, ascii: "seven_day_opus") {
                    response.hasKnownField = true
                    let (wOk, w) = scanWindow(&s, depth: 1)
                    response.sevenDayOpus = w
                    return wOk
                }
                if s.equals(key, ascii: "seven_day_sonnet") {
                    response.hasKnownField = true
                    let (wOk, w) = scanWindow(&s, depth: 1)
                    response.sevenDaySonnet = w
                    return wOk
                }
                if s.equals(key, ascii: "extra_usage") {
                    response.hasKnownField = true
                    let (eOk, e) = scanExtraUsage(&s, depth: 1)
                    response.extraUsage = e
                    return eOk
                }
                if s.equals(key, ascii: "limits") {
                    response.hasKnownField = true
                    if s.peek() == 0x6E { response.limits = nil; return s.scanNull() }
                    guard s.peek() == 0x5B else {
                        response.limits = nil
                        return s.skipValue(depth: 1)
                    }
                    var entries: [LimitEntry] = []
                    let aOk = s.scanArray(depth: 1) { _, elem in
                        let (lOk, entry) = scanLimitEntry(&elem, depth: 2)
                        if let entry { entries.append(entry) }
                        return lOk
                    }
                    guard aOk else { return false }
                    response.limits = entries
                    return true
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

    static func fetchUsage(accessToken: String, session: URLSession) async throws -> UsageResponse {
        var request = URLRequest(
            url: baseURL.appendingPathComponent("api/oauth/usage"),
            cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(betaHeader, forHTTPHeaderField: "anthropic-beta")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let data = try await HTTP.send(request, session: session, providerName: "Claude")
        return try decodeUsage(data)
    }

    /// Matches the official CLI's User-Agent, using the installed Claude Code version when known.
    static var userAgent: String {
        "claude-cli/\(ClaudeCodeVersion.installed ?? "2.1.0") (external, cli)"
    }

    // MARK: Mapping

    static func snapshot(from usage: UsageResponse, plan: String?, now: Date = Date()) -> ProviderSnapshot {
        var windows: [LimitWindow] = []

        func add(_ w: Window?, id: String, title: String, seconds: Int, modelSpecific: Bool) {
            guard let w, let util = w.utilization else { return }
            windows.append(LimitWindow(
                id: id, title: title,
                usedPercent: min(max(util, 0), 100),
                resetsAt: w.resetsAt.flatMap(parseISODate),
                durationSeconds: seconds,
                isModelSpecific: modelSpecific))
        }

        add(usage.fiveHour, id: "session", title: "5-hour", seconds: 5 * 3600, modelSpecific: false)
        add(usage.sevenDay, id: "weekly", title: "Weekly", seconds: 7 * 86400, modelSpecific: false)

        // Prefer the newer scoped `limits` list; fall back to the flat per-model fields.
        var scopedIDs: Set<String> = []
        for entry in usage.limits ?? [] where entry.kind == "weekly_scoped" {
            guard let name = entry.modelName, let used = entry.percent else { continue }
            let id = "\(name.lowercased().replacingOccurrences(of: " ", with: "-"))-weekly"
            guard scopedIDs.insert(id).inserted else { continue }
            windows.append(LimitWindow(
                id: id, title: "\(name) Weekly",
                usedPercent: min(max(used, 0), 100),
                resetsAt: entry.resetsAt.flatMap(parseISODate),
                durationSeconds: 7 * 86400,
                isModelSpecific: true))
        }
        if scopedIDs.isEmpty {
            add(usage.sevenDayOpus, id: "opus-weekly", title: "Opus Weekly", seconds: 7 * 86400, modelSpecific: true)
            add(usage.sevenDaySonnet, id: "sonnet-weekly", title: "Sonnet Weekly", seconds: 7 * 86400, modelSpecific: true)
        }

        var extra: ExtraUsageSpend?
        if let e = usage.extraUsage, e.isEnabled == true, let used = e.usedCredits {
            // The API reports credits in cents.
            extra = ExtraUsageSpend(used: used / 100, limit: e.monthlyLimit.map { $0 / 100 }, currency: e.currency ?? "USD")
        }
        return ProviderSnapshot(provider: .claude, plan: plan, windows: windows, extraUsage: extra, fetchedAt: now)
    }
}

/// Claude Code's version from its install, for the User-Agent. Read once, no process spawn.
enum ClaudeCodeVersion {
    static let installed: String? = {
        let fm = FileManager.default
        // Native installer keeps versions under ~/.local/share/claude/versions/<semver>.
        let versionsDir = Paths.home.appendingPathComponent(".local/share/claude/versions")
        if let names = try? fm.contentsOfDirectory(atPath: versionsDir.path) {
            let versions = names.filter { $0.first?.isNumber == true }
            if let newest = versions.max(by: { $0.compare($1, options: .numeric) == .orderedAscending }) {
                return newest
            }
        }
        // npm global install.
        for prefix in ["/opt/homebrew/lib", "/usr/local/lib"] {
            let pkg = URL(fileURLWithPath: "\(prefix)/node_modules/@anthropic-ai/claude-code/package.json")
            if let data = try? Data(contentsOf: pkg),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let v = json["version"] as? String
            {
                return v
            }
        }
        return nil
    }()
}
