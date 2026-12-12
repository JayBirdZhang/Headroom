import Foundation

/// RFC 8259 streaming UTF-8 JSON scanner over an `UnsafeRawBufferPointer`.
/// Skips unused values and compares unescaped keys/literals directly in raw bytes with zero heap allocations.
struct JSONScanner {
    static let maxDepth = 512

    struct RawString {
        let start: Int
        let end: Int
        let hasEscape: Bool
    }

    let base: UnsafePointer<UInt8>
    let count: Int
    var pos: Int = 0

    init?(_ buffer: UnsafeRawBufferPointer) {
        guard let raw = buffer.baseAddress, buffer.count > 0 else { return nil }
        self.base = raw.assumingMemoryBound(to: UInt8.self)
        self.count = buffer.count
    }

    init(base: UnsafePointer<UInt8>, count: Int, pos: Int = 0) {
        self.base = base
        self.count = count
        self.pos = pos
    }

    @inline(__always)
    mutating func skipUTF8BOM() {
        if count - pos >= 3, base[pos] == 0xEF, base[pos + 1] == 0xBB, base[pos + 2] == 0xBF {
            pos += 3
        }
    }

    @inline(__always)
    mutating func skipWhitespace() {
        while pos < count {
            let b = base[pos]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                pos += 1
            } else {
                return
            }
        }
    }

    @inline(__always)
    func peek() -> UInt8? {
        pos < count ? base[pos] : nil
    }

    @inline(__always)
    func isAtEndAfterWhitespace() -> Bool {
        var i = pos
        while i < count {
            let b = base[i]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                i += 1
            } else {
                return false
            }
        }
        return true
    }

    // MARK: Strings

    @inline(__always)
    private static func hexValue(_ b: UInt8) -> UInt32? {
        if b >= 0x30 && b <= 0x39 { return UInt32(b - 0x30) }
        if b >= 0x41 && b <= 0x46 { return UInt32(b - 0x41 + 10) }
        if b >= 0x61 && b <= 0x66 { return UInt32(b - 0x61 + 10) }
        return nil
    }

    @inline(__always)
    private func parseHex4(at offset: Int) -> UInt32? {
        guard offset + 4 <= count,
              let a = Self.hexValue(base[offset]),
              let b = Self.hexValue(base[offset + 1]),
              let c = Self.hexValue(base[offset + 2]),
              let d = Self.hexValue(base[offset + 3])
        else { return nil }
        return (a << 12) | (b << 8) | (c << 4) | d
    }

    @inline(__always)
    private static func isContinuation(_ b: UInt8) -> Bool {
        (b & 0xC0) == 0x80
    }

    /// Scans and validates a JSON string starting at `"`, advancing `pos` past the closing `"`.
    @inline(never)
    mutating func scanString() -> RawString? {
        guard pos < count, base[pos] == 0x22 else { return nil }
        pos += 1
        let start = pos
        var hasEscape = false
        while pos < count {
            #if _endian(little)
            // SWAR 8-byte fast path: skip 8 ordinary printable ASCII bytes (0x20...0x7F, not '"' or '\') per iteration.
            let lo: UInt64 = 0x0101_0101_0101_0101
            let hi: UInt64 = 0x8080_8080_8080_8080
            let cMask: UInt64 = 0x2020_2020_2020_2020
            let qMask: UInt64 = 0x2222_2222_2222_2222
            let sMask: UInt64 = 0x5C5C_5C5C_5C5C_5C5C
            while pos + 8 <= count {
                let w = UnsafeRawPointer(base + pos).loadUnaligned(as: UInt64.self)
                let nonASCII = w & hi
                let ctrl = (w &- cMask) & ~w & hi
                let q = w ^ qMask
                let hasQ = (q &- lo) & ~q & hi
                let s = w ^ sMask
                let hasS = (s &- lo) & ~s & hi
                let special = nonASCII | ctrl | hasQ | hasS
                if special == 0 {
                    pos += 8
                    continue
                }
                pos += special.trailingZeroBitCount >> 3
                break
            }
            guard pos < count else { return nil }
            #endif
            let b = base[pos]
            if b == 0x22 { // '"'
                let end = pos
                pos += 1
                return RawString(start: start, end: end, hasEscape: hasEscape)
            }
            if b >= 0x20 && b < 0x80 {
                if b == 0x5C { // '\'
                    hasEscape = true
                    pos += 1
                    guard pos < count else { return nil }
                    switch base[pos] {
                    case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74: // " \ / b f n r t
                        pos += 1
                    case 0x75: // u
                        pos += 1
                        guard let code = parseHex4(at: pos) else { return nil }
                        pos += 4
                        if code >= 0xD800 && code <= 0xDBFF {
                            guard pos + 6 <= count,
                                  base[pos] == 0x5C, base[pos + 1] == 0x75,
                                  let low = parseHex4(at: pos + 2),
                                  low >= 0xDC00 && low <= 0xDFFF
                            else { return nil }
                            pos += 6
                        } else if code >= 0xDC00 && code <= 0xDFFF {
                            return nil
                        }
                    default:
                        return nil
                    }
                    continue
                }
                pos += 1
            } else if b < 0x20 {
                return nil
            } else {
                // Multi-byte UTF-8 validation.
                if b >= 0xC2 && b <= 0xDF {
                    guard pos + 2 <= count, Self.isContinuation(base[pos + 1]) else { return nil }
                    pos += 2
                } else if b == 0xE0 {
                    guard pos + 3 <= count,
                          base[pos + 1] >= 0xA0 && base[pos + 1] <= 0xBF,
                          Self.isContinuation(base[pos + 2])
                    else { return nil }
                    pos += 3
                } else if (b >= 0xE1 && b <= 0xEC) || (b >= 0xEE && b <= 0xEF) {
                    guard pos + 3 <= count,
                          Self.isContinuation(base[pos + 1]),
                          Self.isContinuation(base[pos + 2])
                    else { return nil }
                    pos += 3
                } else if b == 0xED {
                    guard pos + 3 <= count,
                          base[pos + 1] >= 0x80 && base[pos + 1] <= 0x9F,
                          Self.isContinuation(base[pos + 2])
                    else { return nil }
                    pos += 3
                } else if b == 0xF0 {
                    guard pos + 4 <= count,
                          base[pos + 1] >= 0x90 && base[pos + 1] <= 0xBF,
                          Self.isContinuation(base[pos + 2]),
                          Self.isContinuation(base[pos + 3])
                    else { return nil }
                    pos += 4
                } else if b >= 0xF1 && b <= 0xF3 {
                    guard pos + 4 <= count,
                          Self.isContinuation(base[pos + 1]),
                          Self.isContinuation(base[pos + 2]),
                          Self.isContinuation(base[pos + 3])
                    else { return nil }
                    pos += 4
                } else if b == 0xF4 {
                    guard pos + 4 <= count,
                          base[pos + 1] >= 0x80 && base[pos + 1] <= 0x8F,
                          Self.isContinuation(base[pos + 2]),
                          Self.isContinuation(base[pos + 3])
                    else { return nil }
                    pos += 4
                } else {
                    return nil
                }
            }
        }
        return nil
    }

    @inline(__always)
    func equals(_ raw: RawString, ascii: StaticString) -> Bool {
        if !raw.hasEscape {
            let len = raw.end - raw.start
            guard len == ascii.utf8CodeUnitCount else { return false }
            return memcmp(base + raw.start, ascii.utf8Start, len) == 0
        }
        return decodeString(raw).utf8.elementsEqual(UnsafeBufferPointer(start: ascii.utf8Start, count: ascii.utf8CodeUnitCount))
    }

    /// Decodes a previously validated `RawString` into a Swift `String`.
    @inline(never)
    func decodeString(_ raw: RawString) -> String {
        let len = raw.end - raw.start
        if len == 0 { return "" }
        if !raw.hasEscape {
            return String(decoding: UnsafeBufferPointer(start: base + raw.start, count: len), as: UTF8.self)
        }
        return String(unsafeUninitializedCapacity: len) { out in
            var i = raw.start
            var o = 0
            while i < raw.end {
                let b = base[i]
                if b != 0x5C {
                    out[o] = b
                    o += 1
                    i += 1
                    continue
                }
                i += 1
                let esc = base[i]
                i += 1
                switch esc {
                case 0x22: out[o] = 0x22; o += 1
                case 0x5C: out[o] = 0x5C; o += 1
                case 0x2F: out[o] = 0x2F; o += 1
                case 0x62: out[o] = 0x08; o += 1
                case 0x66: out[o] = 0x0C; o += 1
                case 0x6E: out[o] = 0x0A; o += 1
                case 0x72: out[o] = 0x0D; o += 1
                case 0x74: out[o] = 0x09; o += 1
                case 0x75:
                    let high = parseHex4(at: i)!
                    i += 4
                    let scalarValue: UInt32
                    if high >= 0xD800 && high <= 0xDBFF {
                        let low = parseHex4(at: i + 2)!
                        i += 6
                        scalarValue = 0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00)
                    } else {
                        scalarValue = high
                    }
                    if scalarValue < 0x80 {
                        out[o] = UInt8(scalarValue); o += 1
                    } else if scalarValue < 0x800 {
                        out[o] = UInt8(0xC0 | (scalarValue >> 6)); o += 1
                        out[o] = UInt8(0x80 | (scalarValue & 0x3F)); o += 1
                    } else if scalarValue < 0x10000 {
                        out[o] = UInt8(0xE0 | (scalarValue >> 12)); o += 1
                        out[o] = UInt8(0x80 | ((scalarValue >> 6) & 0x3F)); o += 1
                        out[o] = UInt8(0x80 | (scalarValue & 0x3F)); o += 1
                    } else {
                        out[o] = UInt8(0xF0 | (scalarValue >> 18)); o += 1
                        out[o] = UInt8(0x80 | ((scalarValue >> 12) & 0x3F)); o += 1
                        out[o] = UInt8(0x80 | ((scalarValue >> 6) & 0x3F)); o += 1
                        out[o] = UInt8(0x80 | (scalarValue & 0x3F)); o += 1
                    }
                default:
                    break
                }
            }
            return o
        }
    }

    /// Parses an ISO-8601 timestamp directly from a validated `RawString` without allocating a `String`.
    func decodeISODate(_ raw: RawString) -> Date? {
        if !raw.hasEscape {
            return parseISODateBytes(UnsafeBufferPointer(start: base + raw.start, count: raw.end - raw.start), allowOffset: true)
        }
        return parseISODate(decodeString(raw))
    }

    /// Returns the first decoded UTF-8 byte of a validated `RawString` (for checking `'+'` / `'-'` line prefixes).
    func firstDecodedByte(_ raw: RawString) -> UInt8? {
        guard raw.start < raw.end else { return nil }
        let b = base[raw.start]
        if b != 0x5C { return b }
        let esc = base[raw.start + 1]
        switch esc {
        case 0x22: return 0x22
        case 0x5C: return 0x5C
        case 0x2F: return 0x2F
        case 0x62: return 0x08
        case 0x66: return 0x0C
        case 0x6E: return 0x0A
        case 0x72: return 0x0D
        case 0x74: return 0x09
        case 0x75:
            let code = parseHex4(at: raw.start + 2)!
            return code < 0x80 ? UInt8(code) : nil
        default:
            return nil
        }
    }

    /// Counts lines in a validated `RawString` identically to `LineCount.lines(in:)` without allocating.
    func countLines(in raw: RawString) -> Int64 {
        guard raw.start < raw.end else { return 0 }
        if !raw.hasEscape {
            // Unescaped JSON strings cannot contain 0x0A, so any non-empty unescaped string is 1 line.
            return 1
        }
        var newlines: Int64 = 0
        var lastWasNewline = false
        var i = raw.start
        while i < raw.end {
            let b = base[i]
            if b == 0x5C {
                let esc = base[i + 1]
                if esc == 0x6E { // \n
                    newlines += 1
                    lastWasNewline = true
                    i += 2
                } else if esc == 0x75 { // \uXXXX
                    let code = parseHex4(at: i + 2)!
                    if code == 0x000A {
                        newlines += 1
                        lastWasNewline = true
                    } else {
                        lastWasNewline = false
                    }
                    i += (code >= 0xD800 && code <= 0xDBFF) ? 12 : 6
                } else {
                    lastWasNewline = false
                    i += 2
                }
            } else {
                lastWasNewline = false
                i += 1
            }
        }
        return lastWasNewline ? newlines : newlines + 1
    }

    /// Checks whether the decoded string begins with any of the given ASCII prefixes without allocating.
    func hasPrefix(_ raw: RawString, in prefixes: [StaticString]) -> Bool {
        if !raw.hasEscape {
            let len = raw.end - raw.start
            for p in prefixes {
                let plen = p.utf8CodeUnitCount
                if len >= plen && memcmp(base + raw.start, p.utf8Start, plen) == 0 {
                    return true
                }
            }
            return false
        }
        var maxPrefix = 0
        for p in prefixes { maxPrefix = max(maxPrefix, p.utf8CodeUnitCount) }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: maxPrefix + 4) { buf in
            var i = raw.start
            var o = 0
            while i < raw.end && o < maxPrefix {
                let b = base[i]
                if b != 0x5C {
                    buf[o] = b
                    o += 1
                    i += 1
                    continue
                }
                i += 1
                let esc = base[i]
                i += 1
                switch esc {
                case 0x22: buf[o] = 0x22; o += 1
                case 0x5C: buf[o] = 0x5C; o += 1
                case 0x2F: buf[o] = 0x2F; o += 1
                case 0x62: buf[o] = 0x08; o += 1
                case 0x66: buf[o] = 0x0C; o += 1
                case 0x6E: buf[o] = 0x0A; o += 1
                case 0x72: buf[o] = 0x0D; o += 1
                case 0x74: buf[o] = 0x09; o += 1
                case 0x75:
                    let high = parseHex4(at: i)!
                    i += 4
                    let scalarValue: UInt32
                    if high >= 0xD800 && high <= 0xDBFF {
                        let low = parseHex4(at: i + 2)!
                        i += 6
                        scalarValue = 0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00)
                    } else {
                        scalarValue = high
                    }
                    if scalarValue < 0x80 {
                        buf[o] = UInt8(scalarValue); o += 1
                    } else if scalarValue < 0x800 {
                        buf[o] = UInt8(0xC0 | (scalarValue >> 6)); o += 1
                        buf[o] = UInt8(0x80 | (scalarValue & 0x3F)); o += 1
                    } else if scalarValue < 0x10000 {
                        buf[o] = UInt8(0xE0 | (scalarValue >> 12)); o += 1
                        buf[o] = UInt8(0x80 | ((scalarValue >> 6) & 0x3F)); o += 1
                        buf[o] = UInt8(0x80 | (scalarValue & 0x3F)); o += 1
                    } else {
                        buf[o] = UInt8(0xF0 | (scalarValue >> 18)); o += 1
                        buf[o] = UInt8(0x80 | ((scalarValue >> 12) & 0x3F)); o += 1
                        buf[o] = UInt8(0x80 | ((scalarValue >> 6) & 0x3F)); o += 1
                        buf[o] = UInt8(0x80 | (scalarValue & 0x3F)); o += 1
                    }
                default:
                    break
                }
            }
            for p in prefixes {
                let plen = p.utf8CodeUnitCount
                if o >= plen && memcmp(buf.baseAddress!, p.utf8Start, plen) == 0 {
                    return true
                }
            }
            return false
        }
    }

    // MARK: Numbers & Booleans

    /// Scans a JSON number, validating RFC 8259 syntax and converting to `Int64` (truncating floats toward zero).
    mutating func scanNumberAsInt64(_ out: inout Int64) -> Bool {
        let start = pos
        guard pos < count else { return false }
        let negative = base[pos] == 0x2D // '-'
        if negative { pos += 1 }
        guard pos < count else { return false }

        var uval: UInt64 = 0
        var overflow = false
        let first = base[pos]
        if first == 0x30 { // '0'
            pos += 1
            if pos < count, base[pos] >= 0x30 && base[pos] <= 0x39 {
                return false
            }
        } else if first >= 0x31 && first <= 0x39 { // '1'...'9'
            while pos < count {
                let b = base[pos]
                guard b >= 0x30 && b <= 0x39 else { break }
                if !overflow {
                    let (m, o1) = uval.multipliedReportingOverflow(by: 10)
                    let (a, o2) = m.addingReportingOverflow(UInt64(b - 0x30))
                    if o1 || o2 { overflow = true } else { uval = a }
                }
                pos += 1
            }
        } else {
            return false
        }

        var isFloat = false
        if pos < count, base[pos] == 0x2E { // '.'
            isFloat = true
            pos += 1
            let fracStart = pos
            while pos < count, base[pos] >= 0x30 && base[pos] <= 0x39 { pos += 1 }
            guard pos > fracStart else { return false }
        }
        if pos < count, base[pos] == 0x65 || base[pos] == 0x45 { // 'e' / 'E'
            isFloat = true
            pos += 1
            if pos < count, base[pos] == 0x2B || base[pos] == 0x2D { pos += 1 }
            let expStart = pos
            while pos < count, base[pos] >= 0x30 && base[pos] <= 0x39 { pos += 1 }
            guard pos > expStart else { return false }
        }

        if !isFloat && !overflow {
            if !negative {
                if uval <= UInt64(Int64.max) {
                    out = Int64(uval)
                    return true
                }
            } else {
                if uval <= UInt64(Int64.max) {
                    out = -Int64(uval)
                    return true
                } else if uval == UInt64(Int64.max) + 1 {
                    out = Int64.min
                    return true
                }
            }
        }

        guard let d = parseDouble(start: start, end: pos), d.isFinite else { return false }
        if d >= 9223372036854775808.0 {
            out = Int64.max
        } else if d <= -9223372036854775808.0 {
            out = Int64.min
        } else {
            out = Int64(d)
        }
        return true
    }

    private static let pow10Table: (
        Double, Double, Double, Double, Double, Double, Double, Double,
        Double, Double, Double, Double, Double, Double, Double, Double,
        Double, Double, Double, Double, Double, Double, Double
    ) = (
        1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7,
        1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
        1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22
    )

    @inline(__always)
    private static func pow10(_ n: Int) -> Double {
        withUnsafeBytes(of: pow10Table) { raw in
            raw.bindMemory(to: Double.self)[n]
        }
    }

    private func parseDouble(start: Int, end: Int) -> Double? {
        let len = end - start
        if len > 0 && len < 128 {
            return withUnsafeTemporaryAllocation(of: CChar.self, capacity: len + 1) { buf in
                memcpy(buf.baseAddress!, base + start, len)
                buf[len] = 0
                var endPtr: UnsafeMutablePointer<CChar>?
                let val = strtod(buf.baseAddress!, &endPtr)
                guard endPtr == buf.baseAddress! + len else { return nil }
                return val
            }
        }
        return Double(String(decoding: UnsafeBufferPointer(start: base + start, count: len), as: UTF8.self))
    }

    /// Scans a JSON number as a finite `Double`, validating RFC 8259 syntax. Rejects booleans and non-numbers.
    @inline(never)
    mutating func scanDouble(_ out: inout Double) -> Bool {
        let start = pos
        guard pos < count else { return false }
        let negative = base[pos] == 0x2D // '-'
        if negative { pos += 1 }
        guard pos < count else { return false }

        var mantissa: UInt64 = 0
        var sigDigits = 0
        var overflow = false
        let first = base[pos]
        if first == 0x30 { // '0'
            pos += 1
            if pos < count, base[pos] >= 0x30 && base[pos] <= 0x39 {
                return false
            }
        } else if first >= 0x31 && first <= 0x39 {
            while pos < count {
                let b = base[pos]
                guard b >= 0x30 && b <= 0x39 else { break }
                if !overflow {
                    if sigDigits < 15 {
                        mantissa = mantissa &* 10 &+ UInt64(b - 0x30)
                        sigDigits += 1
                    } else {
                        overflow = true
                    }
                }
                pos += 1
            }
        } else {
            return false
        }

        var fracDigits = 0
        if pos < count, base[pos] == 0x2E { // '.'
            pos += 1
            let fracStart = pos
            while pos < count {
                let b = base[pos]
                guard b >= 0x30 && b <= 0x39 else { break }
                fracDigits += 1
                if !overflow {
                    if mantissa == 0 && b == 0x30 {
                        // Leading fractional zeros don't consume mantissa precision.
                    } else if sigDigits < 15 {
                        mantissa = mantissa &* 10 &+ UInt64(b - 0x30)
                        sigDigits += 1
                    } else {
                        overflow = true
                    }
                }
                pos += 1
            }
            guard pos > fracStart else { return false }
        }

        var hasExp = false
        if pos < count, base[pos] == 0x65 || base[pos] == 0x45 { // 'e' / 'E'
            hasExp = true
            pos += 1
            if pos < count, base[pos] == 0x2B || base[pos] == 0x2D { pos += 1 }
            let expStart = pos
            while pos < count, base[pos] >= 0x30 && base[pos] <= 0x39 { pos += 1 }
            guard pos > expStart else { return false }
        }

        // Clinger fast path: mantissa < 2^53 (<= 15 digits) and 10^fracDigits <= 10^22 are both exact in binary64.
        if !hasExp && !overflow && fracDigits <= 22 {
            let v = fracDigits == 0 ? Double(mantissa) : Double(mantissa) / Self.pow10(fracDigits)
            out = negative ? -v : v
            return true
        }

        guard let d = parseDouble(start: start, end: pos), d.isFinite else { return false }
        out = d
        return true
    }

    enum ExactIntResult {
        case exact(Int64)
        case notExact
        case syntaxError
    }

    /// Scans a JSON number (validating RFC 8259 syntax) and reports whether it represents an exact `Int64`.
    /// Always advances past a syntactically valid number (even when `.notExact`).
    mutating func scanExactInt64() -> ExactIntResult {
        let start = pos
        guard pos < count else { return .syntaxError }
        let negative = base[pos] == 0x2D
        if negative { pos += 1 }
        guard pos < count else { return .syntaxError }

        var uval: UInt64 = 0
        var overflow = false
        let first = base[pos]
        if first == 0x30 {
            pos += 1
            if pos < count, base[pos] >= 0x30 && base[pos] <= 0x39 {
                return .syntaxError
            }
        } else if first >= 0x31 && first <= 0x39 {
            while pos < count {
                let b = base[pos]
                guard b >= 0x30 && b <= 0x39 else { break }
                if !overflow {
                    let (m, o1) = uval.multipliedReportingOverflow(by: 10)
                    let (a, o2) = m.addingReportingOverflow(UInt64(b - 0x30))
                    if o1 || o2 { overflow = true } else { uval = a }
                }
                pos += 1
            }
        } else {
            return .syntaxError
        }

        var isFloat = false
        if pos < count, base[pos] == 0x2E {
            isFloat = true
            pos += 1
            let fracStart = pos
            while pos < count, base[pos] >= 0x30 && base[pos] <= 0x39 { pos += 1 }
            guard pos > fracStart else { return .syntaxError }
        }
        if pos < count, base[pos] == 0x65 || base[pos] == 0x45 {
            isFloat = true
            pos += 1
            if pos < count, base[pos] == 0x2B || base[pos] == 0x2D { pos += 1 }
            let expStart = pos
            while pos < count, base[pos] >= 0x30 && base[pos] <= 0x39 { pos += 1 }
            guard pos > expStart else { return .syntaxError }
        }

        if !isFloat {
            if overflow { return .notExact }
            if !negative {
                return uval <= UInt64(Int64.max) ? .exact(Int64(uval)) : .notExact
            } else if uval <= UInt64(Int64.max) {
                return .exact(-Int64(uval))
            } else if uval == UInt64(Int64.max) + 1 {
                return .exact(Int64.min)
            } else {
                return .notExact
            }
        }

        guard let d = parseDouble(start: start, end: pos), d.isFinite else { return .notExact }
        guard let exact = Int64(exactly: d) else { return .notExact }
        return .exact(exact)
    }

    /// Validates and skips a JSON number without converting it.
    @inline(never)
    mutating func skipNumber() -> Bool {
        let start = pos
        guard pos < count else { return false }
        if base[pos] == 0x2D { pos += 1 }
        guard pos < count else { return false }
        let first = base[pos]
        var intDigits = 0
        if first == 0x30 {
            pos += 1
            if pos < count, base[pos] >= 0x30 && base[pos] <= 0x39 { return false }
        } else if first >= 0x31 && first <= 0x39 {
            let intStart = pos
            while pos < count, base[pos] >= 0x30 && base[pos] <= 0x39 { pos += 1 }
            intDigits = pos - intStart
        } else {
            return false
        }
        if pos < count, base[pos] == 0x2E {
            pos += 1
            let fracStart = pos
            while pos < count, base[pos] >= 0x30 && base[pos] <= 0x39 { pos += 1 }
            guard pos > fracStart else { return false }
        }
        var mayOverflow = intDigits >= 309
        if pos < count, base[pos] == 0x65 || base[pos] == 0x45 {
            pos += 1
            let negExp = pos < count && base[pos] == 0x2D
            if pos < count, base[pos] == 0x2B || base[pos] == 0x2D { pos += 1 }
            let expStart = pos
            var expVal = 0
            while pos < count, base[pos] >= 0x30 && base[pos] <= 0x39 {
                if expVal < 1000 { expVal = expVal * 10 + Int(base[pos] - 0x30) }
                pos += 1
            }
            guard pos > expStart else { return false }
            if !negExp && intDigits + expVal >= 308 { mayOverflow = true }
        }
        if mayOverflow {
            guard let d = parseDouble(start: start, end: pos), d.isFinite else { return false }
        }
        return true
    }

    mutating func scanBool(_ out: inout Bool) -> Bool {
        if pos + 4 <= count,
           base[pos] == 0x74, base[pos + 1] == 0x72, base[pos + 2] == 0x75, base[pos + 3] == 0x65
        {
            pos += 4
            out = true
            return true
        }
        if pos + 5 <= count,
           base[pos] == 0x66, base[pos + 1] == 0x61, base[pos + 2] == 0x6C, base[pos + 3] == 0x73, base[pos + 4] == 0x65
        {
            pos += 5
            out = false
            return true
        }
        return false
    }

    mutating func scanNull() -> Bool {
        guard pos + 4 <= count,
              base[pos] == 0x6E, base[pos + 1] == 0x75, base[pos + 2] == 0x6C, base[pos + 3] == 0x6C
        else { return false }
        pos += 4
        return true
    }

    // MARK: Containers & Skipping

    mutating func scanObject(depth: Int = 0, _ onField: (RawString, inout JSONScanner) -> Bool) -> Bool {
        guard depth < Self.maxDepth else { return false }
        skipWhitespace()
        guard pos < count, base[pos] == 0x7B else { return false } // '{'
        pos += 1
        skipWhitespace()
        if pos < count, base[pos] == 0x7D { // '}'
            pos += 1
            return true
        }
        while true {
            skipWhitespace()
            guard let key = scanString() else { return false }
            skipWhitespace()
            guard pos < count, base[pos] == 0x3A else { return false } // ':'
            pos += 1
            skipWhitespace()
            guard onField(key, &self) else { return false }
            skipWhitespace()
            guard pos < count else { return false }
            let sep = base[pos]
            if sep == 0x2C { // ','
                pos += 1
                continue
            } else if sep == 0x7D { // '}'
                pos += 1
                return true
            } else {
                return false
            }
        }
    }

    mutating func scanArray(depth: Int = 0, _ onElement: (Int, inout JSONScanner) -> Bool) -> Bool {
        guard depth < Self.maxDepth else { return false }
        skipWhitespace()
        guard pos < count, base[pos] == 0x5B else { return false } // '['
        pos += 1
        skipWhitespace()
        if pos < count, base[pos] == 0x5D { // ']'
            pos += 1
            return true
        }
        var index = 0
        while true {
            skipWhitespace()
            guard onElement(index, &self) else { return false }
            index += 1
            skipWhitespace()
            guard pos < count else { return false }
            let sep = base[pos]
            if sep == 0x2C { // ','
                pos += 1
                continue
            } else if sep == 0x5D { // ']'
                pos += 1
                return true
            } else {
                return false
            }
        }
    }

    @inline(never)
    mutating func skipValue(depth: Int) -> Bool {
        skipWhitespace()
        guard pos < count else { return false }
        let b0 = base[pos]
        if b0 != 0x7B && b0 != 0x5B {
            switch b0 {
            case 0x22: return scanString() != nil
            case 0x74, 0x66:
                var b = false
                return scanBool(&b)
            case 0x6E: return scanNull()
            case 0x2D, 0x30...0x39: return skipNumber()
            default: return false
            }
        }

        // Iterative container skip with a 512-bit stack-allocated bitset (bit=1 for object, 0 for array).
        var stack: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0, 0, 0)
        var level = 0
        @inline(__always)
        func setContainer(at idx: Int, isObject: Bool) {
            let word = idx >> 6
            let bit = UInt64(1) << UInt64(idx & 63)
            withUnsafeMutableBytes(of: &stack) { raw in
                let words = raw.bindMemory(to: UInt64.self)
                if isObject { words[word] |= bit } else { words[word] &= ~bit }
            }
        }
        @inline(__always)
        func isObject(at idx: Int) -> Bool {
            let word = idx >> 6
            let bit = UInt64(1) << UInt64(idx & 63)
            return withUnsafeBytes(of: stack) { raw in
                (raw.bindMemory(to: UInt64.self)[word] & bit) != 0
            }
        }

        guard depth + 1 < Self.maxDepth else { return false }
        setContainer(at: 0, isObject: b0 == 0x7B)
        level = 1
        pos += 1

        enum SkipState { case afterOpen, expectingValue, afterValue }
        var state: SkipState = .afterOpen

        while true {
            switch state {
            case .afterOpen:
                skipWhitespace()
                guard pos < count else { return false }
                if isObject(at: level - 1) {
                    if base[pos] == 0x7D { // '}'
                        pos += 1
                        level -= 1
                        state = .afterValue
                    } else {
                        guard scanString() != nil else { return false }
                        skipWhitespace()
                        guard pos < count, base[pos] == 0x3A else { return false } // ':'
                        pos += 1
                        state = .expectingValue
                    }
                } else {
                    if base[pos] == 0x5D { // ']'
                        pos += 1
                        level -= 1
                        state = .afterValue
                    } else {
                        state = .expectingValue
                    }
                }
            case .expectingValue:
                skipWhitespace()
                guard pos < count else { return false }
                let b = base[pos]
                switch b {
                case 0x22: // '"'
                    guard scanString() != nil else { return false }
                    state = .afterValue
                case 0x7B: // '{'
                    guard depth + level + 1 < Self.maxDepth else { return false }
                    setContainer(at: level, isObject: true)
                    level += 1
                    pos += 1
                    state = .afterOpen
                case 0x5B: // '['
                    guard depth + level + 1 < Self.maxDepth else { return false }
                    setContainer(at: level, isObject: false)
                    level += 1
                    pos += 1
                    state = .afterOpen
                case 0x74, 0x66: // 't' / 'f'
                    var bv = false
                    guard scanBool(&bv) else { return false }
                    state = .afterValue
                case 0x6E: // 'n'
                    guard scanNull() else { return false }
                    state = .afterValue
                case 0x2D, 0x30...0x39:
                    guard skipNumber() else { return false }
                    state = .afterValue
                default:
                    return false
                }
            case .afterValue:
                if level == 0 { return true }
                skipWhitespace()
                guard pos < count else { return false }
                let sep = base[pos]
                if isObject(at: level - 1) {
                    if sep == 0x2C { // ','
                        pos += 1
                        skipWhitespace()
                        guard scanString() != nil else { return false }
                        skipWhitespace()
                        guard pos < count, base[pos] == 0x3A else { return false } // ':'
                        pos += 1
                        state = .expectingValue
                    } else if sep == 0x7D { // '}'
                        pos += 1
                        level -= 1
                    } else {
                        return false
                    }
                } else {
                    if sep == 0x2C { // ','
                        pos += 1
                        state = .expectingValue
                    } else if sep == 0x5D { // ']'
                        pos += 1
                        level -= 1
                    } else {
                        return false
                    }
                }
            }
        }
    }

    // MARK: Typed field helpers (handle wrong-type values without failing JSON validation)

    /// Scans a JSON string if present, else skips the value and sets `out = nil`. Returns `false` only on JSON syntax error.
    mutating func readOptionalString(_ out: inout String?, depth: Int) -> Bool {
        if peek() == 0x22 {
            guard let raw = scanString() else { return false }
            out = decodeString(raw)
            return true
        }
        out = nil
        return skipValue(depth: depth)
    }

    /// Scans a JSON string as an ISO date if present, else skips the value and sets `out = nil`.
    mutating func readOptionalISODate(_ out: inout Date?, depth: Int) -> Bool {
        if peek() == 0x22 {
            guard let raw = scanString() else { return false }
            out = decodeISODate(raw)
            return true
        }
        out = nil
        return skipValue(depth: depth)
    }

    /// Scans a JSON boolean if present, else skips the value and sets `out = false`.
    mutating func readOptionalBool(_ out: inout Bool, depth: Int) -> Bool {
        let p = peek()
        if p == 0x74 || p == 0x66 {
            return scanBool(&out)
        }
        out = false
        return skipValue(depth: depth)
    }

    /// Scans a JSON number as `Int64` if present, else skips the value and sets `out = nil`.
    mutating func readOptionalInt64(_ out: inout Int64?, depth: Int) -> Bool {
        if let p = peek(), p == 0x2D || (p >= 0x30 && p <= 0x39) {
            var v: Int64 = 0
            guard scanNumberAsInt64(&v) else { return false }
            out = v
            return true
        }
        out = nil
        return skipValue(depth: depth)
    }

    /// Scans a JSON number as `Double` if present (strictly rejecting booleans), else skips the value and sets `out = nil`.
    mutating func readOptionalDouble(_ out: inout Double?, depth: Int) -> Bool {
        if let p = peek(), p == 0x2D || (p >= 0x30 && p <= 0x39) {
            var v: Double = 0
            guard scanDouble(&v) else { return false }
            out = v
            return true
        }
        out = nil
        return skipValue(depth: depth)
    }
}
