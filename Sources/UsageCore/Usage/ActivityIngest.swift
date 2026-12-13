import Foundation

extension TokenCounts {
    /// The context a response read: everything sent in, cached or not.
    public var context: Int64 { input + cacheWrite + cacheWrite1h + cacheRead }

    /// Whether a later copy of a Claude message is at least as complete as an earlier one.
    /// More output means a more complete copy; on a tie, the later copy wins.
    static func shouldReplaceUsage(
        oldTokens: TokenCounts, oldAdvisors: [ClaudeLogParser.AdvisorUsage],
        newTokens: TokenCounts, newAdvisors: [ClaudeLogParser.AdvisorUsage]
    ) -> Bool {
        let oldKey = (oldTokens.output, oldAdvisors.reduce(Int64(0)) { $0 + $1.tokens.output }, oldAdvisors.count)
        let newKey = (newTokens.output, newAdvisors.reduce(Int64(0)) { $0 + $1.tokens.output }, newAdvisors.count)
        return newKey >= oldKey
    }
}

/// One Claude message as seen across its streamed lines in a single read of a file.
struct ClaudeMessage {
    var record: UsageRecord
    var advisors: [ClaudeLogParser.AdvisorUsage]
    var tools: [String: String]
    var start: Date
    var end: Date
    var request: Date?
    var stepStart: Date?

    init(_ m: ClaudeLogParser.Message) {
        record = m.entry.record
        advisors = m.entry.advisors
        tools = Dictionary(m.tools.map { ($0.id, $0.name) }) { a, _ in a }
        start = m.at
        end = m.at
        request = m.request
        stepStart = m.stepStart
    }

    mutating func merge(_ m: ClaudeLogParser.Message) {
        if TokenCounts.shouldReplaceUsage(
            oldTokens: record.tokens, oldAdvisors: advisors,
            newTokens: m.entry.record.tokens, newAdvisors: m.entry.advisors)
        {
            record.tokens = m.entry.record.tokens
            advisors = m.entry.advisors
        }
        for t in m.tools where tools[t.id] == nil { tools[t.id] = t.name }
        start = min(start, m.at)
        end = max(end, m.at)
        request = Self.earliest(request, m.request)
        stepStart = Self.earliest(stepStart, m.stepStart)
    }

    static func earliest(_ a: Date?, _ b: Date?) -> Date? {
        switch (a, b) {
        case let (a?, b?): min(a, b)
        default: a ?? b
        }
    }
}

/// What has been counted for a Claude message, kept in `claude_message.stats`. Stats are derived
/// from it, so when a later read of the message adds a tool call or a later line, the old
/// contribution is replaced rather than added to (like the token counts).
struct MessageStats: Codable, Equatable {
    /// Tool call id → normalized tool name.
    var t: [String: String]
    /// First and last line, request sent, step start (epoch milliseconds).
    var s: Int64
    var e: Int64
    var r: Int64?
    var p: Int64?
    /// The hour originally counted, unaffected by later timezone changes.
    var h: Int?

    init(t: [String: String], s: Int64, e: Int64, r: Int64?, p: Int64?, h: Int?) {
        self.t = t
        self.s = s
        self.e = e
        self.r = r
        self.p = p
        self.h = h
    }

    init(_ m: ClaudeMessage) {
        t = m.tools
        s = m.start.millis
        e = m.end.millis
        r = m.request?.millis
        p = m.stepStart?.millis
        h = DayKey.hour(for: m.start)
    }

    func merged(with old: MessageStats?) -> MessageStats {
        guard let old else { return self }
        var m = old
        m.t.merge(t) { a, _ in a }
        m.s = min(old.s, s)
        m.e = max(old.e, e)
        m.r = [old.r, r].compactMap { $0 }.min()
        m.p = [old.p, p].compactMap { $0 }.min()
        m.h = old.h ?? h
        return m
    }

    func encodeUTF8(into out: inout [UInt8]) {
        out.append(contentsOf: #"{"t":{"#.utf8)
        var first = true
        for (k, v) in t {
            if !first { out.append(0x2C) }
            first = false
            JSONBytes.appendQuoted(k, to: &out)
            out.append(0x3A)
            JSONBytes.appendQuoted(v, to: &out)
        }
        out.append(contentsOf: #"},"s":"#.utf8)
        JSONBytes.appendInt64(s, to: &out)
        out.append(contentsOf: #","e":"#.utf8)
        JSONBytes.appendInt64(e, to: &out)
        if let r {
            out.append(contentsOf: #","r":"#.utf8)
            JSONBytes.appendInt64(r, to: &out)
        }
        if let p {
            out.append(contentsOf: #","p":"#.utf8)
            JSONBytes.appendInt64(p, to: &out)
        }
        if let h {
            out.append(contentsOf: #","h":"#.utf8)
            JSONBytes.appendInt64(Int64(h), to: &out)
        }
        out.append(0x7D)
    }

    var encoded: String {
        var buf: [UInt8] = []
        buf.reserveCapacity(96)
        encodeUTF8(into: &buf)
        return String(decoding: buf, as: UTF8.self)
    }

    static func decode(from bytes: UnsafeRawBufferPointer) -> MessageStats? {
        guard var scanner = JSONScanner(bytes) else { return nil }
        var tools: [String: String]?
        var s: Int64?
        var e: Int64?
        var r: Int64?
        var p: Int64?
        var h: Int?
        var valid = true

        let ok = scanner.scanObject(depth: 0) { key, sc in
            if sc.equals(key, ascii: "t") {
                guard sc.peek() == 0x7B else { valid = false; return sc.skipValue(depth: 1) }
                var map: [String: String] = [:]
                let mOk = sc.scanObject(depth: 1) { tk, tsc in
                    guard tsc.peek() == 0x22, let rawVal = tsc.scanString() else {
                        valid = false
                        return tsc.skipValue(depth: 2)
                    }
                    map[tsc.decodeString(tk)] = tsc.decodeString(rawVal)
                    return true
                }
                guard mOk else { return false }
                tools = map
                return true
            }
            if sc.equals(key, ascii: "s") {
                guard let pk = sc.peek(), pk == 0x2D || (pk >= 0x30 && pk <= 0x39) else {
                    valid = false; return sc.skipValue(depth: 1)
                }
                switch sc.scanExactInt64() {
                case let .exact(v): s = v; return true
                case .notExact: valid = false; return true
                case .syntaxError: return false
                }
            }
            if sc.equals(key, ascii: "e") {
                guard let pk = sc.peek(), pk == 0x2D || (pk >= 0x30 && pk <= 0x39) else {
                    valid = false; return sc.skipValue(depth: 1)
                }
                switch sc.scanExactInt64() {
                case let .exact(v): e = v; return true
                case .notExact: valid = false; return true
                case .syntaxError: return false
                }
            }
            if sc.equals(key, ascii: "r") {
                if sc.peek() == 0x6E { r = nil; return sc.scanNull() }
                guard let pk = sc.peek(), pk == 0x2D || (pk >= 0x30 && pk <= 0x39) else {
                    valid = false; return sc.skipValue(depth: 1)
                }
                switch sc.scanExactInt64() {
                case let .exact(v): r = v; return true
                case .notExact: valid = false; return true
                case .syntaxError: return false
                }
            }
            if sc.equals(key, ascii: "p") {
                if sc.peek() == 0x6E { p = nil; return sc.scanNull() }
                guard let pk = sc.peek(), pk == 0x2D || (pk >= 0x30 && pk <= 0x39) else {
                    valid = false; return sc.skipValue(depth: 1)
                }
                switch sc.scanExactInt64() {
                case let .exact(v): p = v; return true
                case .notExact: valid = false; return true
                case .syntaxError: return false
                }
            }
            if sc.equals(key, ascii: "h") {
                if sc.peek() == 0x6E { h = nil; return sc.scanNull() }
                guard let pk = sc.peek(), pk == 0x2D || (pk >= 0x30 && pk <= 0x39) else {
                    valid = false; return sc.skipValue(depth: 1)
                }
                switch sc.scanExactInt64() {
                case let .exact(v):
                    guard let iv = Int(exactly: v) else { valid = false; return true }
                    h = iv
                    return true
                case .notExact: valid = false; return true
                case .syntaxError: return false
                }
            }
            return sc.skipValue(depth: 1)
        }
        guard ok, valid, scanner.isAtEndAfterWhitespace(), let tools, let s, let e else { return nil }
        return MessageStats(t: tools, s: s, e: e, r: r, p: p, h: h)
    }

    /// The counters this message adds, keyed by stat key.
    func contributions(tokens: TokenCounts) -> [String: Int64] {
        var c: [String: Int64] = [StatKey.responses: 1]
        let hour = h ?? DayKey.hour(for: Date(timeIntervalSince1970: Double(s) / 1000))
        c[StatKey.hour(hour)] = 1
        c[StatKey.hourTokens(hour)] = tokens.total
        for name in t.values { c[StatKey.tool(name), default: 0] += 1 }
        if t.count > 1 { c[StatKey.parallel] = 1 }
        if let r, SpeedSample.accepts(outputTokens: tokens.output, millis: e - r) {
            c[StatKey.speedTokens] = tokens.output
            c[StatKey.speedMillis] = e - r
            c[StatKey.speedSamples] = 1
        }
        if let p, (0...AgentTime.maximumStepMillis).contains(e - p) {
            c[StatKey.agentMillis] = e - p
        }
        return c
    }
}

/// Zero-Foundation compact JSON byte-buffer helpers matching Foundation `JSONEncoder` output.
enum JSONBytes {
    @inline(__always)
    static func appendQuoted(_ value: String, to out: inout [UInt8]) {
        out.append(0x22)
        var s = value
        s.withUTF8 { buf in
            var chunkStart = 0
            let n = buf.count
            for i in 0..<n {
                let b = buf[i]
                if b >= 0x20 && b != 0x22 && b != 0x5C { continue }
                if i > chunkStart {
                    out.append(contentsOf: UnsafeBufferPointer(start: buf.baseAddress! + chunkStart, count: i - chunkStart))
                }
                switch b {
                case 0x22: out.append(0x5C); out.append(0x22)
                case 0x5C: out.append(0x5C); out.append(0x5C)
                case 0x08: out.append(0x5C); out.append(0x62)
                case 0x0C: out.append(0x5C); out.append(0x66)
                case 0x0A: out.append(0x5C); out.append(0x6E)
                case 0x0D: out.append(0x5C); out.append(0x72)
                case 0x09: out.append(0x5C); out.append(0x74)
                default:
                    out.append(0x5C); out.append(0x75); out.append(0x30); out.append(0x30)
                    let hi = b >> 4
                    let lo = b & 0x0F
                    out.append(hi < 10 ? 0x30 + hi : 0x61 + hi - 10)
                    out.append(lo < 10 ? 0x30 + lo : 0x61 + lo - 10)
                }
                chunkStart = i + 1
            }
            if chunkStart < n {
                out.append(contentsOf: UnsafeBufferPointer(start: buf.baseAddress! + chunkStart, count: n - chunkStart))
            }
        }
        out.append(0x22)
    }

    @inline(__always)
    static func appendInt64(_ value: Int64, to out: inout [UInt8]) {
        if value == 0 {
            out.append(0x30)
            return
        }
        var mag: UInt64
        if value < 0 {
            out.append(0x2D)
            mag = UInt64(bitPattern: 0 &- value)
        } else {
            mag = UInt64(value)
        }
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 20) { digits in
            var idx = 20
            while mag > 0 {
                idx -= 1
                digits[idx] = 0x30 &+ UInt8(mag % 10)
                mag /= 10
            }
            out.append(contentsOf: UnsafeBufferPointer(start: digits.baseAddress! + idx, count: 20 - idx))
        }
    }

    @inline(__always)
    static func appendDate(_ date: Date, to out: inout [UInt8]) {
        let secs = date.timeIntervalSinceReferenceDate
        out.append(contentsOf: String(secs).utf8)
    }

    @inline(__always)
    static func appendBool(_ value: Bool, to out: inout [UInt8]) {
        if value {
            out.append(contentsOf: "true".utf8)
        } else {
            out.append(contentsOf: "false".utf8)
        }
    }
}

extension ClaudeLogParser.Session {
    func encodeUTF8(into out: inout [UInt8]) {
        out.append(0x7B)
        out.append(contentsOf: #""lastUserWasPrompt":"#.utf8)
        JSONBytes.appendBool(lastUserWasPrompt, to: &out)
        out.append(contentsOf: #","subagentFile":"#.utf8)
        JSONBytes.appendBool(subagentFile, to: &out)
        if let lastUser {
            out.append(contentsOf: #","lastUser":"#.utf8)
            JSONBytes.appendDate(lastUser, to: &out)
        }
        if let lastAssistant {
            out.append(contentsOf: #","lastAssistant":"#.utf8)
            JSONBytes.appendDate(lastAssistant, to: &out)
        }
        if let current {
            out.append(contentsOf: #","current":"#.utf8)
            JSONBytes.appendQuoted(current, to: &out)
        }
        if let currentRequest {
            out.append(contentsOf: #","currentRequest":"#.utf8)
            JSONBytes.appendDate(currentRequest, to: &out)
        }
        if let currentStepStart {
            out.append(contentsOf: #","currentStepStart":"#.utf8)
            JSONBytes.appendDate(currentStepStart, to: &out)
        }
        if let model {
            out.append(contentsOf: #","model":"#.utf8)
            JSONBytes.appendQuoted(model, to: &out)
        }
        if let unanswered {
            out.append(contentsOf: #","unanswered":{"id":"#.utf8)
            JSONBytes.appendQuoted(unanswered.id, to: &out)
            out.append(contentsOf: #","at":"#.utf8)
            JSONBytes.appendDate(unanswered.at, to: &out)
            out.append(0x7D)
        }
        if let pendingEdits {
            out.append(contentsOf: #","pendingEdits":{"#.utf8)
            var first = true
            for (k, v) in pendingEdits {
                if !first { out.append(0x2C) }
                first = false
                JSONBytes.appendQuoted(k, to: &out)
                out.append(0x3A)
                JSONBytes.appendQuoted(v, to: &out)
            }
            out.append(0x7D)
        }
        out.append(0x7D)
    }

    func encodeJSON() -> String {
        var buf: [UInt8] = []
        buf.reserveCapacity(256)
        encodeUTF8(into: &buf)
        return String(decoding: buf, as: UTF8.self)
    }

    static func decodeJSON(_ bytes: UnsafeRawBufferPointer) -> ClaudeLogParser.Session? {
        guard var scanner = JSONScanner(bytes) else { return nil }
        var session = ClaudeLogParser.Session()
        var hasLastUserWasPrompt = false
        var hasSubagentFile = false
        var valid = true

        @inline(__always)
        func readOptionalDate(_ sc: inout JSONScanner, into out: inout Date?) -> Bool {
            if sc.peek() == 0x6E { out = nil; return sc.scanNull() }
            if let pk = sc.peek(), pk == 0x2D || (pk >= 0x30 && pk <= 0x39) {
                var v: Double = 0
                guard sc.scanDouble(&v) else { return false }
                out = Date(timeIntervalSinceReferenceDate: v)
                return true
            }
            valid = false
            return sc.skipValue(depth: 1)
        }

        @inline(__always)
        func readOptionalStrictString(_ sc: inout JSONScanner, into out: inout String?) -> Bool {
            if sc.peek() == 0x6E { out = nil; return sc.scanNull() }
            if sc.peek() == 0x22 {
                guard let raw = sc.scanString() else { return false }
                out = sc.decodeString(raw)
                return true
            }
            valid = false
            return sc.skipValue(depth: 1)
        }

        let ok = scanner.scanObject(depth: 0) { key, sc in
            if sc.equals(key, ascii: "lastUser") {
                return readOptionalDate(&sc, into: &session.lastUser)
            }
            if sc.equals(key, ascii: "lastUserWasPrompt") {
                var b = false
                guard sc.peek() == 0x74 || sc.peek() == 0x66 else { valid = false; return sc.skipValue(depth: 1) }
                guard sc.scanBool(&b) else { return false }
                session.lastUserWasPrompt = b
                hasLastUserWasPrompt = true
                return true
            }
            if sc.equals(key, ascii: "lastAssistant") {
                return readOptionalDate(&sc, into: &session.lastAssistant)
            }
            if sc.equals(key, ascii: "current") {
                return readOptionalStrictString(&sc, into: &session.current)
            }
            if sc.equals(key, ascii: "currentRequest") {
                return readOptionalDate(&sc, into: &session.currentRequest)
            }
            if sc.equals(key, ascii: "currentStepStart") {
                return readOptionalDate(&sc, into: &session.currentStepStart)
            }
            if sc.equals(key, ascii: "subagentFile") {
                var b = false
                guard sc.peek() == 0x74 || sc.peek() == 0x66 else { valid = false; return sc.skipValue(depth: 1) }
                guard sc.scanBool(&b) else { return false }
                session.subagentFile = b
                hasSubagentFile = true
                return true
            }
            if sc.equals(key, ascii: "model") {
                return readOptionalStrictString(&sc, into: &session.model)
            }
            if sc.equals(key, ascii: "unanswered") {
                if sc.peek() == 0x6E { session.unanswered = nil; return sc.scanNull() }
                guard sc.peek() == 0x7B else { valid = false; return sc.skipValue(depth: 1) }
                var id: String?
                var at: Date?
                let pOk = sc.scanObject(depth: 1) { pk, psc in
                    if psc.equals(pk, ascii: "id") {
                        guard psc.peek() == 0x22, let raw = psc.scanString() else {
                            valid = false; return psc.skipValue(depth: 2)
                        }
                        id = psc.decodeString(raw)
                        return true
                    }
                    if psc.equals(pk, ascii: "at") {
                        guard let c = psc.peek(), c == 0x2D || (c >= 0x30 && c <= 0x39) else {
                            valid = false; return psc.skipValue(depth: 2)
                        }
                        var v: Double = 0
                        guard psc.scanDouble(&v) else { return false }
                        at = Date(timeIntervalSinceReferenceDate: v)
                        return true
                    }
                    return psc.skipValue(depth: 2)
                }
                guard pOk else { return false }
                guard let id, let at else { valid = false; return true }
                session.unanswered = Prompt(id: id, at: at)
                return true
            }
            if sc.equals(key, ascii: "pendingEdits") {
                if sc.peek() == 0x6E { session.pendingEdits = nil; return sc.scanNull() }
                guard sc.peek() == 0x7B else { valid = false; return sc.skipValue(depth: 1) }
                var map: [String: String] = [:]
                let mOk = sc.scanObject(depth: 1) { ek, esc in
                    guard esc.peek() == 0x22, let rawVal = esc.scanString() else {
                        valid = false
                        return esc.skipValue(depth: 2)
                    }
                    map[esc.decodeString(ek)] = esc.decodeString(rawVal)
                    return true
                }
                guard mOk else { return false }
                session.pendingEdits = map
                return true
            }
            return sc.skipValue(depth: 1)
        }
        guard ok, valid, hasLastUserWasPrompt, hasSubagentFile, scanner.isAtEndAfterWhitespace() else { return nil }
        return session
    }
}

/// Token deltas collected across a batch of files and flushed once per transaction.
struct TokenBatch {
    struct DailyKey: Hashable {
        var day: String
        var provider: ProviderID
        var model: String
    }

    struct LongKey: Hashable {
        var day: String
        var provider: ProviderID
        var model: String
        var band: Int64
    }

    private(set) var daily: [DailyKey: TokenCounts] = [:]
    private(set) var dailyTouchedNegative: Set<DailyKey> = []
    private(set) var long: [LongKey: TokenCounts] = [:]
    private(set) var longTouchedNegative: Set<LongKey> = []

    mutating func addTokens(day: String, provider: ProviderID, model: String, _ t: TokenCounts) {
        addDaily(day: day, provider: provider, model: model, t)
        if let band = ContextBand.of(t) {
            addLong(day: day, provider: provider, model: model, band: band, t)
        }
    }

    mutating func addDaily(day: String, provider: ProviderID, model: String, _ t: TokenCounts) {
        let key = DailyKey(day: day, provider: provider, model: model)
        daily[key, default: TokenCounts()] += t
        if t.input < 0 || t.output < 0 || t.cacheWrite < 0 || t.cacheWrite1h < 0 || t.cacheRead < 0 {
            dailyTouchedNegative.insert(key)
        }
    }

    mutating func addLong(day: String, provider: ProviderID, model: String, band: Int64, _ t: TokenCounts) {
        let key = LongKey(day: day, provider: provider, model: model, band: band)
        long[key, default: TokenCounts()] += t
        if t.input < 0 || t.output < 0 || t.cacheWrite < 0 || t.cacheWrite1h < 0 || t.cacheRead < 0 {
            longTouchedNegative.insert(key)
        }
    }
}

/// Stat changes collected during one batch, written in one go.
struct StatBatch {
    struct Slot: Hashable {
        var day: String
        var provider: ProviderID
        var model: String
        var key: String
    }

    private(set) var sums: [Slot: Int64] = [:]
    private(set) var maxima: [Slot: Int64] = [:]

    private func slot(_ day: String, _ provider: ProviderID, _ model: String, _ key: String) -> Slot {
        Slot(day: day, provider: provider, model: model, key: key)
    }

    mutating func add(day: String, provider: ProviderID, model: String, key: String, value: Int64) {
        guard value != 0 else { return }
        sums[slot(day, provider, model, key), default: 0] += value
    }

    mutating func add(_ event: StatEvent, provider: ProviderID, model: String) {
        let day = DayKey.string(for: event.timestamp)
        for (key, value) in event.values { sums[slot(day, provider, model, key), default: 0] += value }
    }

    mutating func addMaximum(day: String, provider: ProviderID, model: String, _ key: String, _ value: Int64) {
        guard value > 0 else { return }
        let s = slot(day, provider, model, key)
        maxima[s] = max(maxima[s] ?? 0, value)
    }

    /// Records a non-Claude model response (e.g. Codex) in hourly, response and max-context stats.
    mutating func addResponse(day: String, provider: ProviderID, model: String, at timestamp: Date, tokens: TokenCounts) {
        sums[slot(day, provider, model, StatKey.responses), default: 0] += 1
        let hour = DayKey.hour(for: timestamp)
        sums[slot(day, provider, model, StatKey.hour(hour)), default: 0] += 1
        let total = tokens.total
        if total != 0 {
            sums[slot(day, provider, model, StatKey.hourTokens(hour)), default: 0] += total
        }
        let ctx = tokens.context
        if ctx > 0 {
            addMaximum(day: day, provider: provider, model: model, StatKey.contextMax, ctx)
        }
    }

    /// Adds a brand-new message's activity stats directly without allocating temporary dictionaries.
    mutating func addNewMessage(
        day: String, provider: ProviderID, model: String, stats m: MessageStats, tokens: TokenCounts
    ) {
        sums[slot(day, provider, model, StatKey.responses), default: 0] += 1
        let hour = m.h ?? DayKey.hour(for: Date(timeIntervalSince1970: Double(m.s) / 1000))
        sums[slot(day, provider, model, StatKey.hour(hour)), default: 0] += 1
        let total = tokens.total
        if total != 0 {
            sums[slot(day, provider, model, StatKey.hourTokens(hour)), default: 0] += total
        }
        for name in m.t.values {
            sums[slot(day, provider, model, StatKey.tool(name)), default: 0] += 1
        }
        if m.t.count > 1 {
            sums[slot(day, provider, model, StatKey.parallel), default: 0] += 1
        }
        if let r = m.r, SpeedSample.accepts(outputTokens: tokens.output, millis: m.e - r) {
            sums[slot(day, provider, model, StatKey.speedTokens), default: 0] += tokens.output
            sums[slot(day, provider, model, StatKey.speedMillis), default: 0] += (m.e - r)
            sums[slot(day, provider, model, StatKey.speedSamples), default: 0] += 1
        }
        if let p = m.p, (0...AgentTime.maximumStepMillis).contains(m.e - p) {
            let elapsed = m.e - p
            if elapsed != 0 {
                sums[slot(day, provider, model, StatKey.agentMillis), default: 0] += elapsed
            }
        }
        let ctx = tokens.context
        if ctx > 0 {
            addMaximum(day: day, provider: provider, model: model, StatKey.contextMax, ctx)
        }
    }

    /// Swaps an earlier contribution for a new one.
    mutating func replace(day: String, provider: ProviderID, model: String, old: [String: Int64], new: [String: Int64]) {
        for key in Set(old.keys).union(new.keys) {
            let delta = (new[key] ?? 0) - (old[key] ?? 0)
            if delta != 0 { sums[slot(day, provider, model, key), default: 0] += delta }
        }
    }
}
