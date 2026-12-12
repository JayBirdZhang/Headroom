import Foundation

/// An id as the database keeps it. The ids Claude Code writes have a fixed shape, so they pack into
/// 17 or 19 bytes; anything else is kept as it is. Packing loses nothing: `string` gives back exactly
/// what went in. Base62 digits are in ASCII order, so packed ids sort like the strings they came from.
struct CompactID: Hashable, Comparable {
    private enum Tag {
        static let raw: UInt8 = 0x00      // any string, as UTF-8
        static let message: UInt8 = 0x01  // "msg_" + 24 base62 characters
        static let tool: UInt8 = 0x02     // "toolu_" + 24 base62 characters
        static let prompt: UInt8 = 0x03   // "p:" + a lowercase UUID
        static let compaction: UInt8 = 0x04  // "c:" + a lowercase UUID
        static let edit: UInt8 = 0x05     // "e:toolu_" + 24 base62 characters
        static let uuid: UInt8 = 0x06     // a lowercase UUID
    }

    let bytes: [UInt8]

    init(_ string: String) {
        var out: [UInt8] = []
        out.reserveCapacity(20)
        var string = string
        string.withUTF8 { text in
            if !Self.pack(text, into: &out) {
                out.append(Tag.raw)
                out.append(contentsOf: text)
            }
        }
        bytes = out
    }

    init(stored: UnsafeRawBufferPointer) {
        bytes = Array(stored)
    }

    /// nil only for bytes `init(_:)` never makes.
    var string: String? {
        bytes.withUnsafeBytes { buffer in
            guard let tag = buffer.first else { return nil }
            if tag == Tag.raw { return String(decoding: buffer.dropFirst(), as: UTF8.self) }
            var reader = ByteReader(buffer)
            guard let string = Self.read(from: &reader), reader.isAtEnd else { return nil }
            return string
        }
    }

    static func < (a: CompactID, b: CompactID) -> Bool {
        a.bytes.withUnsafeBytes { x in
            b.bytes.withUnsafeBytes { y in
                guard let xBase = x.baseAddress, let yBase = y.baseAddress else { return x.count < y.count }
                let order = memcmp(xBase, yBase, min(x.count, y.count))
                return order == 0 ? x.count < y.count : order < 0
            }
        }
    }

    // MARK: Inside a larger blob

    /// Appends the packed id so `read` can tell where it ends: a raw one carries its length.
    static func append(_ string: String, to out: inout [UInt8]) {
        var string = string
        string.withUTF8 { text in
            if !pack(text, into: &out) {
                out.append(Tag.raw)
                out.appendVarint(UInt64(text.count))
                out.append(contentsOf: text)
            }
        }
    }

    static func read(from reader: inout ByteReader) -> String? {
        guard let tag = reader.byte() else { return nil }
        switch tag {
        case Tag.raw:
            guard let count = reader.varint().flatMap({ Int(exactly: $0) }), let text = reader.take(count) else { return nil }
            return String(decoding: text, as: UTF8.self)
        case Tag.message: return base62(&reader, prefix: "msg_")
        case Tag.tool: return base62(&reader, prefix: "toolu_")
        case Tag.edit: return base62(&reader, prefix: "e:toolu_")
        case Tag.prompt: return uuid(&reader, prefix: "p:")
        case Tag.compaction: return uuid(&reader, prefix: "c:")
        case Tag.uuid: return uuid(&reader, prefix: "")
        default: return nil
        }
    }

    // MARK: Packing

    /// False, with nothing appended, for a string that has no shorter form.
    private static func pack(_ text: UnsafeBufferPointer<UInt8>, into out: inout [UInt8]) -> Bool {
        switch text.count {
        case 28 where starts(text, "msg_"): packBase62(text, from: 4, tag: Tag.message, into: &out)
        case 30 where starts(text, "toolu_"): packBase62(text, from: 6, tag: Tag.tool, into: &out)
        case 32 where starts(text, "e:toolu_"): packBase62(text, from: 8, tag: Tag.edit, into: &out)
        case 38 where starts(text, "p:"): packUUID(text, from: 2, tag: Tag.prompt, into: &out)
        case 38 where starts(text, "c:"): packUUID(text, from: 2, tag: Tag.compaction, into: &out)
        case 36: packUUID(text, from: 0, tag: Tag.uuid, into: &out)
        default: false
        }
    }

    private static func starts(_ text: UnsafeBufferPointer<UInt8>, _ prefix: StaticString) -> Bool {
        memcmp(text.baseAddress!, prefix.utf8Start, prefix.utf8CodeUnitCount) == 0
    }

    /// 62^8, which fits in 48 bits. 24 digits are three of these, and 62^24 < 2^144.
    private static let eightDigits: UInt64 = 218_340_105_584_896

    private static func packBase62(_ text: UnsafeBufferPointer<UInt8>, from start: Int, tag: UInt8, into out: inout [UInt8]) -> Bool {
        func group(_ at: Int) -> UInt64? {
            var value: UInt64 = 0
            for i in at..<at + 8 {
                let c = text[i]
                let digit: UInt8
                switch c {
                case 0x30...0x39: digit = c - 0x30
                case 0x41...0x5A: digit = c - 0x41 + 10
                case 0x61...0x7A: digit = c - 0x61 + 36
                default: return nil
                }
                value = value * 62 + UInt64(digit)
            }
            return value
        }
        guard let a = group(start), let b = group(start + 8), let c = group(start + 16) else { return false }
        // ((a * 62^8) + b) * 62^8 + c, in three 64-bit words.
        let first = a.multipliedFullWidth(by: eightDigits)
        let (low, carried) = first.low.addingReportingOverflow(b)
        let high = first.high + (carried ? 1 : 0)
        let lowProduct = low.multipliedFullWidth(by: eightDigits), highProduct = high.multipliedFullWidth(by: eightDigits)
        let (word0, carry0) = lowProduct.low.addingReportingOverflow(c)
        let (partial, carryA) = lowProduct.high.addingReportingOverflow(highProduct.low)
        let (word1, carryB) = partial.addingReportingOverflow(carry0 ? 1 : 0)
        let word2 = highProduct.high + (carryA ? 1 : 0) + (carryB ? 1 : 0)
        out.append(tag)
        out.append(UInt8(truncatingIfNeeded: word2 >> 8))
        out.append(UInt8(truncatingIfNeeded: word2))
        out.appendBigEndian(word1)
        out.appendBigEndian(word0)
        return true
    }

    private static func base62(_ reader: inout ByteReader, prefix: StaticString) -> String? {
        guard let top = reader.byte(), let next = reader.byte(),
              let word1 = reader.bigEndian(), let word0 = reader.bigEndian()
        else { return nil }
        let word2 = UInt64(top) << 8 | UInt64(next)
        let m = eightDigits
        let upper = m.dividingFullWidth((word2, word1))
        let lower = m.dividingFullWidth((upper.remainder, word0))
        guard upper.quotient < m else { return nil }
        let rest = m.dividingFullWidth((upper.quotient, lower.quotient))
        guard rest.quotient < m else { return nil }

        let start = prefix.utf8CodeUnitCount
        return String(unsafeUninitializedCapacity: start + 24) { out in
            memcpy(out.baseAddress!, prefix.utf8Start, start)
            for (i, group) in [rest.quotient, rest.remainder, lower.remainder].enumerated() {
                var value = group
                for at in stride(from: start + i * 8 + 7, through: start + i * 8, by: -1) {
                    let digit = UInt8(value % 62)
                    value /= 62
                    out[at] = digit < 10 ? 0x30 + digit : digit < 36 ? 0x41 + digit - 10 : 0x61 + digit - 36
                }
            }
            return start + 24
        }
    }

    private static func isDash(_ i: Int) -> Bool { i == 8 || i == 13 || i == 18 || i == 23 }

    private static func packUUID(_ text: UnsafeBufferPointer<UInt8>, from start: Int, tag: UInt8, into out: inout [UInt8]) -> Bool {
        var words: (UInt64, UInt64) = (0, 0), digits = 0
        for i in 0..<36 {
            let c = text[start + i]
            if isDash(i) {
                guard c == 0x2D else { return false }
                continue
            }
            let digit: UInt8
            switch c {
            case 0x30...0x39: digit = c - 0x30
            case 0x61...0x66: digit = c - 0x61 + 10
            default: return false
            }
            if digits < 16 { words.0 = words.0 << 4 | UInt64(digit) } else { words.1 = words.1 << 4 | UInt64(digit) }
            digits += 1
        }
        out.append(tag)
        out.appendBigEndian(words.0)
        out.appendBigEndian(words.1)
        return true
    }

    private static func uuid(_ reader: inout ByteReader, prefix: StaticString) -> String? {
        guard let high = reader.bigEndian(), let low = reader.bigEndian() else { return nil }
        let start = prefix.utf8CodeUnitCount
        return String(unsafeUninitializedCapacity: start + 36) { out in
            memcpy(out.baseAddress!, prefix.utf8Start, start)
            var digits = 0
            for i in 0..<36 {
                if isDash(i) { out[start + i] = 0x2D; continue }
                let word = digits < 16 ? high : low
                let digit = UInt8(truncatingIfNeeded: word >> UInt64(60 - (digits % 16) * 4)) & 0xF
                out[start + i] = digit < 10 ? 0x30 + digit : 0x61 + digit - 10
                digits += 1
            }
            return start + 36
        }
    }
}

// MARK: - Bytes

extension [UInt8] {
    mutating func appendVarint(_ value: UInt64) {
        var rest = value
        while rest >= 0x80 {
            append(UInt8(truncatingIfNeeded: rest) | 0x80)
            rest >>= 7
        }
        append(UInt8(rest))
    }

    /// Zigzag, so a small negative number is as short as a small positive one.
    mutating func appendSigned(_ value: Int64) {
        appendVarint(UInt64(bitPattern: (value << 1) ^ (value >> 63)))
    }

    mutating func appendBigEndian(_ value: UInt64) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    mutating func appendDate(_ date: Date) {
        appendBigEndian(date.timeIntervalSinceReferenceDate.bitPattern)
    }
}

/// Reads what the functions above wrote. Every read is nil past the end.
struct ByteReader {
    private let bytes: UnsafeRawBufferPointer
    private var position = 0

    init(_ bytes: UnsafeRawBufferPointer) { self.bytes = bytes }

    var isAtEnd: Bool { position == bytes.count }

    mutating func byte() -> UInt8? {
        guard position < bytes.count else { return nil }
        defer { position += 1 }
        return bytes[position]
    }

    mutating func take(_ count: Int) -> UnsafeRawBufferPointer? {
        guard count >= 0, count <= bytes.count - position else { return nil }
        defer { position += count }
        return UnsafeRawBufferPointer(rebasing: bytes[position..<position + count])
    }

    mutating func varint() -> UInt64? {
        var value: UInt64 = 0
        for shift in stride(from: UInt64(0), to: 70, by: 7) {
            guard let next = byte() else { return nil }
            if shift == 63, next > 1 { return nil }
            value |= UInt64(next & 0x7F) << shift
            if next < 0x80 { return value }
        }
        return nil
    }

    mutating func signed() -> Int64? {
        varint().map { Int64(bitPattern: $0 >> 1) ^ -Int64(bitPattern: $0 & 1) }
    }

    mutating func bigEndian() -> UInt64? {
        take(8).map { UInt64(bigEndian: $0.loadUnaligned(as: UInt64.self)) }
    }

    mutating func date() -> Date? {
        bigEndian().map { Date(timeIntervalSinceReferenceDate: Double(bitPattern: $0)) }
    }
}

// MARK: - A counted message

/// `claude_message.data`: the model, the tokens and the `MessageStats` counted for a message.
///
/// A version byte, the model's id, a byte saying which token counts follow, those counts, then a byte
/// for the stats: bit 0 is whether there are any, bits 1–3 whether `r`, `p` and `h` follow, and the
/// high half the number of tools (15 means the number follows). Times are stored as differences,
/// which wrap, so any `Int64` survives.
enum MessageData {
    private static let version: UInt8 = 1
    private static let millisPerDay: Int64 = 86_400_000

    static func encode(
        day: Int64, model: Int64, tokens: TokenCounts, stats: MessageStats?, toolID: (String) throws -> Int64
    ) rethrows -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(64)
        out.append(version)
        out.appendVarint(UInt64(bitPattern: model))
        let mask = out.count
        out.append(0)
        func add(_ count: Int64, bit: UInt8) {
            guard count != 0 else { return }
            out[mask] |= bit
            out.appendVarint(UInt64(bitPattern: count))
        }
        add(tokens.input, bit: 1)
        add(tokens.output, bit: 2)
        add(tokens.cacheWrite, bit: 4)
        add(tokens.cacheWrite1h, bit: 8)
        add(tokens.cacheRead, bit: 16)

        guard let stats else { out.append(0); return out }
        let count = stats.t.count
        out.append(1 | (stats.r == nil ? 0 : 2) | (stats.p == nil ? 0 : 4) | (stats.h == nil ? 0 : 8) | UInt8(min(count, 15)) << 4)
        if count >= 15 { out.appendVarint(UInt64(count)) }
        out.appendSigned(stats.s &- day &* millisPerDay)
        out.appendSigned(stats.e &- stats.s)
        if let r = stats.r { out.appendSigned(stats.s &- r) }
        if let p = stats.p { out.appendSigned(stats.s &- p) }
        if let h = stats.h { out.appendSigned(Int64(h)) }
        for (id, name) in stats.t {
            CompactID.append(id, to: &out)
            out.appendVarint(UInt64(bitPattern: try toolID(name)))
        }
        return out
    }

    /// The start of the blob, all that finding a day's largest context needs.
    static func usage(_ reader: inout ByteReader) -> (model: Int64, tokens: TokenCounts)? {
        guard reader.byte() == version, let model = reader.varint(), let mask = reader.byte() else { return nil }
        var valid = true
        func count(_ bit: UInt8) -> Int64 {
            guard mask & bit != 0 else { return 0 }
            guard let value = reader.varint() else { valid = false; return 0 }
            return Int64(bitPattern: value)
        }
        let tokens = TokenCounts(
            input: count(1), output: count(2), cacheWrite: count(4), cacheWrite1h: count(8), cacheRead: count(16))
        return valid ? (Int64(bitPattern: model), tokens) : nil
    }

    static func decode(
        _ bytes: UnsafeRawBufferPointer, day: Int64, toolName: (Int64) throws -> String?
    ) rethrows -> (model: Int64, tokens: TokenCounts, stats: MessageStats?)? {
        var reader = ByteReader(bytes)
        guard let (model, tokens) = usage(&reader), let flags = reader.byte() else { return nil }
        guard flags & 1 != 0 else { return flags == 0 && reader.isAtEnd ? (model, tokens, nil) : nil }
        var count = Int(flags >> 4)
        if count == 15 {
            guard let more = reader.varint().flatMap({ Int(exactly: $0) }) else { return nil }
            count = more
        }
        guard let start = reader.signed(), let length = reader.signed() else { return nil }
        let s = start &+ day &* millisPerDay
        var stats = MessageStats(t: [:], s: s, e: s &+ length, r: nil, p: nil, h: nil)
        if flags & 2 != 0 {
            guard let r = reader.signed() else { return nil }
            stats.r = s &- r
        }
        if flags & 4 != 0 {
            guard let p = reader.signed() else { return nil }
            stats.p = s &- p
        }
        if flags & 8 != 0 {
            guard let h = reader.signed() else { return nil }
            stats.h = Int(h)
        }
        for _ in 0..<count {
            guard let id = CompactID.read(from: &reader), let name = reader.varint(),
                  let tool = try toolName(Int64(bitPattern: name))
            else { return nil }
            stats.t[id] = tool
        }
        return reader.isAtEnd ? (model, tokens, stats) : nil
    }
}

// MARK: - A file's reading state

extension ClaudeLogParser.Session {
    /// `file_cursor.state`. The first byte can't start JSON, which is what the state used to be.
    private static let compactVersion: UInt8 = 1

    private struct Fields: OptionSet {
        var rawValue: UInt16
        static let lastUserWasPrompt = Fields(rawValue: 1 << 0)
        static let subagentFile = Fields(rawValue: 1 << 1)
        static let lastUser = Fields(rawValue: 1 << 2)
        static let lastAssistant = Fields(rawValue: 1 << 3)
        static let current = Fields(rawValue: 1 << 4)
        static let currentRequest = Fields(rawValue: 1 << 5)
        static let currentStepStart = Fields(rawValue: 1 << 6)
        static let model = Fields(rawValue: 1 << 7)
        static let unanswered = Fields(rawValue: 1 << 8)
        static let pendingEdits = Fields(rawValue: 1 << 9)
    }

    func encodeCompact(modelID: (String) throws -> Int64) rethrows -> [UInt8] {
        var fields: Fields = []
        if lastUserWasPrompt { fields.insert(.lastUserWasPrompt) }
        if subagentFile { fields.insert(.subagentFile) }
        if lastUser != nil { fields.insert(.lastUser) }
        if lastAssistant != nil { fields.insert(.lastAssistant) }
        if current != nil { fields.insert(.current) }
        if currentRequest != nil { fields.insert(.currentRequest) }
        if currentStepStart != nil { fields.insert(.currentStepStart) }
        if model != nil { fields.insert(.model) }
        if unanswered != nil { fields.insert(.unanswered) }
        if pendingEdits != nil { fields.insert(.pendingEdits) }

        var out: [UInt8] = []
        out.reserveCapacity(64)
        out.append(Self.compactVersion)
        out.appendVarint(UInt64(fields.rawValue))
        if let lastUser { out.appendDate(lastUser) }
        if let lastAssistant { out.appendDate(lastAssistant) }
        if let current { CompactID.append(current, to: &out) }
        if let currentRequest { out.appendDate(currentRequest) }
        if let currentStepStart { out.appendDate(currentStepStart) }
        if let model { out.appendVarint(UInt64(bitPattern: try modelID(model))) }
        if let unanswered {
            CompactID.append(unanswered.id, to: &out)
            out.appendDate(unanswered.at)
        }
        if let pendingEdits {
            out.appendVarint(UInt64(pendingEdits.count))
            for (id, model) in pendingEdits {
                CompactID.append(id, to: &out)
                out.appendVarint(UInt64(bitPattern: try modelID(model)))
            }
        }
        return out
    }

    /// Reads either form; nil if it's neither.
    static func decode(_ bytes: UnsafeRawBufferPointer, modelName: (Int64) throws -> String?) rethrows -> Self? {
        guard bytes.first == compactVersion else { return decodeJSON(bytes) }
        var reader = ByteReader(bytes)
        _ = reader.byte()
        guard let raw = reader.varint().flatMap({ UInt16(exactly: $0) }) else { return nil }
        let fields = Fields(rawValue: raw)
        var valid = true
        func read<T>(_ field: Fields, _ value: (inout ByteReader) throws -> T?) rethrows -> T? {
            guard valid, fields.contains(field) else { return nil }
            let found = try value(&reader)
            if found == nil { valid = false }
            return found
        }
        var session = Self(subagentFile: fields.contains(.subagentFile))
        session.lastUserWasPrompt = fields.contains(.lastUserWasPrompt)
        session.lastUser = read(.lastUser) { $0.date() }
        session.lastAssistant = read(.lastAssistant) { $0.date() }
        session.current = read(.current) { CompactID.read(from: &$0) }
        session.currentRequest = read(.currentRequest) { $0.date() }
        session.currentStepStart = read(.currentStepStart) { $0.date() }
        session.model = try read(.model) { reader in
            guard let id = reader.varint() else { return nil }
            return try modelName(Int64(bitPattern: id))
        }
        session.unanswered = read(.unanswered) { reader in
            guard let id = CompactID.read(from: &reader), let at = reader.date() else { return nil }
            return Prompt(id: id, at: at)
        }
        session.pendingEdits = try read(.pendingEdits) { reader in
            guard let count = reader.varint() else { return nil }
            var edits: [String: String] = [:]
            for _ in 0..<count {
                guard let id = CompactID.read(from: &reader), let model = reader.varint(),
                      let name = try modelName(Int64(bitPattern: model))
                else { return nil }
                edits[id] = name
            }
            return edits
        }
        return valid && reader.isAtEnd ? session : nil
    }
}
