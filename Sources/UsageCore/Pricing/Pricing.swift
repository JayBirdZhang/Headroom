import Foundation

/// USD per million tokens.
public struct ModelPrice: Sendable, Hashable, Codable {
    public var input: Double
    public var output: Double
    public var cacheRead: Double?
    public var cacheWrite: Double?
    /// Long-context Prices: a whole request whose context is over `size` tokens costs these
    /// instead (CONTEXT.md). Smallest size first.
    public var tiers: [Tier]?

    public struct Tier: Sendable, Hashable, Codable {
        public var size: Int64
        public var price: ModelPrice
    }

    public init(input: Double, output: Double, cacheRead: Double? = nil, cacheWrite: Double? = nil, tiers: [Tier]? = nil) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.tiers = tiers
    }

    var isValid: Bool {
        [input, output, cacheRead, cacheWrite].compactMap { $0 }.allSatisfy { $0.isFinite && $0 >= 0 }
            && (tiers?.allSatisfy { $0.size > 0 && $0.price.isValid } ?? true)
            && (tiers?.map(\.size) == tiers?.map(\.size).sorted())
    }

    public func cost(_ t: TokenCounts) -> Double {
        let m = 1_000_000.0
        return Double(t.input) * input / m
            + Double(t.output) * output / m
            + Double(t.cacheRead) * (cacheRead ?? input) / m
            + Double(t.cacheWrite) * (cacheWrite ?? input) / m
            + Double(t.cacheWrite1h) * (2 * input) / m
    }

    /// `total` priced at the base rates, except the long requests in it: `long` holds their
    /// tokens by Context Band, and each band takes the highest tier its requests all exceed.
    public func cost(_ total: TokenCounts, long: [Int64: TokenCounts]) -> Double {
        var c = cost(total)
        var remaining = total
        for (band, raw) in long.inOrder({ $0.key < $1.key }) {
            // Old or corrupt band rows must not price more tokens than the daily total holds.
            let t = TokenCounts(
                input: min(max(raw.input, 0), max(remaining.input, 0)),
                output: min(max(raw.output, 0), max(remaining.output, 0)),
                cacheWrite: min(max(raw.cacheWrite, 0), max(remaining.cacheWrite, 0)),
                cacheWrite1h: min(max(raw.cacheWrite1h, 0), max(remaining.cacheWrite1h, 0)),
                cacheRead: min(max(raw.cacheRead, 0), max(remaining.cacheRead, 0)))
            remaining += -t
            guard let tier = tiers?.last(where: { $0.size <= band }) else { continue }
            c += tier.price.cost(t) - cost(t)
        }
        return c
    }
}

/// Current API prices from models.dev (SPEC §10). No bundled table: an unknown model has no
/// price and the UI shows "—".
public struct PriceTable: Sendable {
    public var prices: [ProviderID: [String: ModelPrice]]
    public var fetchedAt: Date?

    public static let empty = PriceTable(prices: [:], fetchedAt: nil)

    public func price(provider: ProviderID, model: String) -> ModelPrice? {
        let key = ModelName.normalize(model)
        // Claude models used through Antigravity are priced from Anthropic's table.
        let lookupProvider: ProviderID = (provider == .antigravity && key.hasPrefix("claude")) ? .claude : provider
        guard let table = prices[lookupProvider] else { return nil }
        if let exact = table[key] { return exact }
        // Dated snapshots use their base id; providers spell dates as YYYYMMDD or YYYY-MM-DD.
        if case let base = ModelName.undated(key), base != key {
            return table[base]
        }
        // Antigravity adds the reasoning effort to some names; it doesn't change the price.
        for effort in ["-low", "-medium", "-high", "-xhigh", "-max"] where key.hasSuffix(effort) {
            return table[String(key.dropLast(effort.count))]
        }
        return nil
    }

    public func cost(provider: ProviderID, model: String, tokens: TokenCounts, long: [Int64: TokenCounts] = [:]) -> Double? {
        price(provider: provider, model: model)?.cost(tokens, long: long)
    }

    public func cost(_ row: DailyUsage) -> Double? {
        if row.provider == .grok { return row.reportedCost }
        return cost(provider: row.provider, model: row.model, tokens: row.tokens, long: row.long)
    }

    /// models.dev provider ids for each Provider.
    static let sourceProviders: [ProviderID: String] = [.claude: "anthropic", .antigravity: "google", .codex: "openai"]

    private enum RateField {
        case absent
        case valid(Double)
        case invalid
    }

    private struct RateFields {
        var input: RateField = .absent
        var output: RateField = .absent
        var cacheRead: RateField = .absent
        var cacheWrite: RateField = .absent

        @inline(__always)
        private static func readRate(_ scanner: inout JSONScanner, depth: Int) -> (ok: Bool, field: RateField) {
            guard let p = scanner.peek() else { return (false, .invalid) }
            if p == 0x6E { // null
                return (scanner.scanNull(), .absent)
            }
            if p == 0x2D || (p >= 0x30 && p <= 0x39) {
                var v: Double = 0
                guard scanner.scanDouble(&v) else { return (false, .invalid) }
                return (true, (v.isFinite && v >= 0) ? .valid(v) : .invalid)
            }
            return (scanner.skipValue(depth: depth), .invalid)
        }

        mutating func readField(key: JSONScanner.RawString, scanner: inout JSONScanner, depth: Int) -> Bool? {
            if scanner.equals(key, ascii: "input") {
                let (ok, f) = Self.readRate(&scanner, depth: depth)
                input = f
                return ok
            }
            if scanner.equals(key, ascii: "output") {
                let (ok, f) = Self.readRate(&scanner, depth: depth)
                output = f
                return ok
            }
            if scanner.equals(key, ascii: "cache_read") {
                let (ok, f) = Self.readRate(&scanner, depth: depth)
                cacheRead = f
                return ok
            }
            if scanner.equals(key, ascii: "cache_write") {
                let (ok, f) = Self.readRate(&scanner, depth: depth)
                cacheWrite = f
                return ok
            }
            return nil
        }

        func build() -> ModelPrice? {
            guard case let .valid(inp) = input, case let .valid(out) = output else { return nil }
            let cr: Double?
            switch cacheRead {
            case .absent: cr = nil
            case let .valid(v): cr = v
            case .invalid: return nil
            }
            let cw: Double?
            switch cacheWrite {
            case .absent: cw = nil
            case let .valid(v): cw = v
            case .invalid: return nil
            }
            return ModelPrice(input: inp, output: out, cacheRead: cr, cacheWrite: cw)
        }
    }

    private enum TiersState {
        case absent
        case valid([ModelPrice.Tier])
        case invalid
    }

    private enum Over200kState {
        case absent
        case valid(ModelPrice)
        case invalid
    }

    private static func scanCost(_ scanner: inout JSONScanner, depth: Int) -> (ok: Bool, price: ModelPrice?) {
        guard scanner.peek() == 0x7B else {
            return (scanner.skipValue(depth: depth), nil)
        }
        var baseRates = RateFields()
        var tiersState: TiersState = .absent
        var over200kState: Over200kState = .absent

        let ok = scanner.scanObject(depth: depth) { key, s in
            if let handled = baseRates.readField(key: key, scanner: &s, depth: depth + 1) {
                return handled
            }
            if s.equals(key, ascii: "tiers") {
                guard s.peek() == 0x5B else {
                    tiersState = .invalid
                    return s.skipValue(depth: depth + 1)
                }
                var collected: [ModelPrice.Tier] = []
                var tiersValid = true
                let aOk = s.scanArray(depth: depth + 1) { _, elem in
                    guard elem.peek() == 0x7B else {
                        tiersValid = false
                        return elem.skipValue(depth: depth + 2)
                    }
                    var tierRates = RateFields()
                    var specIsObject = false
                    var specType: String?
                    var specSizeValid = false
                    var specSize: Int64 = 0

                    let tOk = elem.scanObject(depth: depth + 2) { tk, ts in
                        if let handled = tierRates.readField(key: tk, scanner: &ts, depth: depth + 3) {
                            return handled
                        }
                        if ts.equals(tk, ascii: "tier") {
                            specIsObject = false
                            specType = nil
                            specSizeValid = false
                            specSize = 0
                            guard ts.peek() == 0x7B else {
                                return ts.skipValue(depth: depth + 3)
                            }
                            specIsObject = true
                            return ts.scanObject(depth: depth + 3) { sk, ss in
                                if ss.equals(sk, ascii: "type") {
                                    if ss.peek() == 0x22 {
                                        guard let raw = ss.scanString() else { return false }
                                        specType = ss.decodeString(raw)
                                        return true
                                    }
                                    specType = nil
                                    return ss.skipValue(depth: depth + 4)
                                }
                                if ss.equals(sk, ascii: "size") {
                                    specSizeValid = false
                                    if let p = ss.peek(), p == 0x2D || (p >= 0x30 && p <= 0x39) {
                                        switch ss.scanExactInt64() {
                                        case let .exact(v) where v > 0:
                                            specSize = v
                                            specSizeValid = true
                                            return true
                                        case .exact, .notExact:
                                            return true
                                        case .syntaxError:
                                            return false
                                        }
                                    }
                                    return ss.skipValue(depth: depth + 4)
                                }
                                return ss.skipValue(depth: depth + 4)
                            }
                        }
                        return ts.skipValue(depth: depth + 3)
                    }
                    guard tOk else { return false }
                    guard specIsObject, let type = specType else {
                        tiersValid = false
                        return true
                    }
                    guard type == "context" else { return true }
                    guard specSizeValid, let p = tierRates.build() else {
                        tiersValid = false
                        return true
                    }
                    collected.append(.init(size: specSize, price: p))
                    return true
                }
                guard aOk else { return false }
                tiersState = tiersValid ? .valid(collected) : .invalid
                return true
            }
            if s.equals(key, ascii: "context_over_200k") {
                guard s.peek() == 0x7B else {
                    over200kState = .invalid
                    return s.skipValue(depth: depth + 1)
                }
                var overRates = RateFields()
                let oOk = s.scanObject(depth: depth + 1) { okKey, os in
                    if let handled = overRates.readField(key: okKey, scanner: &os, depth: depth + 2) {
                        return handled
                    }
                    return os.skipValue(depth: depth + 2)
                }
                guard oOk else { return false }
                if let p = overRates.build() {
                    over200kState = .valid(p)
                } else {
                    over200kState = .invalid
                }
                return true
            }
            return s.skipValue(depth: depth + 1)
        }
        guard ok else { return (false, nil) }
        guard var price = baseRates.build() else { return (true, nil) }

        var tiers: [ModelPrice.Tier]
        switch tiersState {
        case .absent: tiers = []
        case let .valid(list): tiers = list
        case .invalid: return (true, nil)
        }

        if tiers.isEmpty {
            switch over200kState {
            case .absent: break
            case let .valid(p): tiers.append(.init(size: 200_000, price: p))
            case .invalid: return (true, nil)
            }
        }

        price.tiers = tiers.isEmpty ? nil : tiers.inOrder { $0.size < $1.size }
        return (true, price)
    }

    private static func scanProviderModels(_ scanner: inout JSONScanner, depth: Int) -> (ok: Bool, table: [String: ModelPrice]?) {
        guard scanner.peek() == 0x7B else {
            return (scanner.skipValue(depth: depth), nil)
        }
        var table: [String: ModelPrice]?
        let ok = scanner.scanObject(depth: depth) { pKey, ps in
            guard ps.equals(pKey, ascii: "models") else {
                return ps.skipValue(depth: depth + 1)
            }
            guard ps.peek() == 0x7B else {
                table = nil
                return ps.skipValue(depth: depth + 1)
            }
            var modelsTable: [String: ModelPrice] = [:]
            let mOk = ps.scanObject(depth: depth + 1) { modelKey, ms in
                guard ms.peek() == 0x7B else {
                    return ms.skipValue(depth: depth + 2)
                }
                var modelPrice: ModelPrice?
                let objOk = ms.scanObject(depth: depth + 2) { fKey, fs in
                    guard fs.equals(fKey, ascii: "cost") else {
                        return fs.skipValue(depth: depth + 3)
                    }
                    let (cOk, parsed) = scanCost(&fs, depth: depth + 3)
                    modelPrice = parsed
                    return cOk
                }
                guard objOk else { return false }
                if let modelPrice {
                    let id = ms.decodeString(modelKey)
                    modelsTable[ModelName.normalize(id)] = modelPrice
                }
                return true
            }
            guard mOk else { return false }
            table = modelsTable
            return true
        }
        return (ok, table)
    }

    static func parse(_ data: Data, fetchedAt: Date?) throws -> PriceTable {
        var prices: [ProviderID: [String: ModelPrice]] = [:]
        let parsedOK: Bool = data.withUnsafeBytes { buf in
            guard var scanner = JSONScanner(buf) else { return false }
            scanner.skipUTF8BOM()
            let ok = scanner.scanObject(depth: 0) { key, s in
                let provider: ProviderID?
                if s.equals(key, ascii: "anthropic") {
                    provider = .claude
                } else if s.equals(key, ascii: "google") {
                    provider = .antigravity
                } else if s.equals(key, ascii: "openai") {
                    provider = .codex
                } else {
                    provider = nil
                }
                guard let provider else {
                    return s.skipValue(depth: 1)
                }
                let (pOk, table) = scanProviderModels(&s, depth: 1)
                guard pOk else { return false }
                if let table {
                    prices[provider] = table
                } else {
                    prices.removeValue(forKey: provider)
                }
                return true
            }
            return ok && scanner.isAtEndAfterWhitespace()
        }
        guard parsedOK else {
            throw ProviderError.unexpected("models.dev: unexpected JSON")
        }
        guard prices.values.contains(where: { !$0.isEmpty }) else {
            throw ProviderError.unexpected("models.dev: no model prices")
        }
        return PriceTable(prices: prices, fetchedAt: fetchedAt)
    }
}

/// Fetches models.dev at most once per 24 h and keeps only the providers Tinybar needs on disk.
public actor PricingService {
    public static let sourceURL = URL(string: "https://models.dev/api.json")!
    private let cacheURL: URL
    private let session: URLSession
    private var table: PriceTable?
    private var lastAttempt: Date?

    public init(cacheURL: URL = Paths.appSupport.appendingPathComponent("prices.json"), session: URLSession = .headroom) {
        self.cacheURL = cacheURL
        self.session = session
    }

    public func current() -> PriceTable {
        if let table { return table }
        let loaded = loadCache() ?? .empty
        table = loaded
        return loaded
    }

    /// Whether `refreshIfNeeded` would ask for new prices now.
    public func isDue(maxAge: TimeInterval = 24 * 3600) -> Bool {
        let cached = current(), now = Date()
        return ![cached.fetchedAt, lastAttempt].contains { $0.map { now.timeIntervalSince($0) < maxAge } ?? false }
    }

    /// Refreshes if the cache is older than `maxAge`. Failures keep the cached table.
    @discardableResult
    public func refreshIfNeeded(maxAge: TimeInterval = 24 * 3600) async -> PriceTable {
        let cached = current()
        guard isDue(maxAge: maxAge) else { return cached }
        lastAttempt = Date()
        saveCache(cached)
        do {
            var request = URLRequest(url: Self.sourceURL, timeoutInterval: 30)
            request.setValue("mac-app", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return cached }
            let fresh = try PriceTable.parse(data, fetchedAt: Date())
            table = fresh
            saveCache(fresh)
            return fresh
        } catch {
            return cached
        }
    }

    /// One malformed model must not discard every other cached price.
    private struct CachedModel: Codable {
        var price: ModelPrice?
        init(_ price: ModelPrice) { self.price = price }
        init(from decoder: Decoder) throws { price = try? ModelPrice(from: decoder) }
        func encode(to encoder: Encoder) throws { try price.encode(to: encoder) }
    }

    /// 5 since OpenAI prices were added for Codex.
    private static let format = 5

    private struct CacheFile: Codable {
        var fetchedAt: Date?
        var lastAttempt: Date?
        var prices: [String: [String: CachedModel]]
        /// An older format is used but fetched again right away.
        var format: Int?
    }

    private func loadCache() -> PriceTable? {
        guard let data = try? Data(contentsOf: cacheURL),
              let file = try? JSONDecoder().decode(CacheFile.self, from: data)
        else { return nil }
        var prices: [ProviderID: [String: ModelPrice]] = [:]
        var valid = true
        for (k, v) in file.prices {
            guard let provider = ProviderID(rawValue: k) else { continue }
            let checked = v.compactMapValues { $0.price }.filter { $0.value.isValid }
            if checked.count != v.count { valid = false }
            prices[provider] = checked
        }
        if file.fetchedAt != nil, !prices.values.contains(where: { !$0.isEmpty }) { valid = false }
        lastAttempt = valid && file.format == Self.format ? file.lastAttempt : nil
        return PriceTable(prices: prices, fetchedAt: valid && file.format == Self.format ? file.fetchedAt : nil)
    }

    private func saveCache(_ t: PriceTable) {
        let file = CacheFile(
            fetchedAt: t.fetchedAt, lastAttempt: lastAttempt,
            prices: Dictionary(uniqueKeysWithValues: t.prices.map { ($0.key.rawValue, $0.value.mapValues(CachedModel.init)) }),
            format: Self.format)
        if let data = try? JSONEncoder().encode(file) {
            try? data.write(to: cacheURL, options: .atomic)
        }
    }
}
