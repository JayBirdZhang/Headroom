import Foundation
import SQLite3

/// Antigravity conversations, one SQLite database each (ADR 0017).
public enum AntigravityHistory {
    /// Existing Antigravity conversation folders.
    public static func conversationsRoots(home: URL = Paths.home) -> [URL] {
        Paths.antigravityConversationRoots(home: home)
    }

    /// The conversation database a changed path belongs to: `<id>.db` itself or its WAL.
    static func database(of path: String, under roots: [URL]) -> String? {
        for root in roots {
            let prefix = root.path + "/"
            guard path.hasPrefix(prefix) else { continue }
            var name = path.dropFirst(prefix.count)
            if name.hasSuffix("-wal") { name = name.dropLast(4) }
            guard name.hasSuffix(".db"), name.count > 3, !name.contains("/") else { return nil }
            return prefix + name
        }
        return nil
    }

    struct Row {
        /// The API's response id, unique per request even if a conversation is copied.
        var key: String
        var record: UsageRecord
    }

    struct Reading {
        var rows: [Row]
        /// The first generation the next read has to look at again.
        var next: Int64
    }

    private struct GenerationInfo {
        var model: String
        var completed: Date
        var input: UInt64
        var output: UInt64
        var cacheRead: UInt64
        var responseID: String?
    }

    /// The finished generations from `start` on, read from a clone of the database and its WAL.
    /// nil if the database couldn't be read as expected, so the next ingest tries again.
    static func read(database: URL, from start: Int64) -> Reading? {
        let fallbackKey = database.deletingPathExtension().lastPathComponent
        return CredentialDatabase.read(database, cloneFirst: true) { handle -> Reading? in
            guard SQLiteDB.hasTable("gen_metadata", in: handle), SQLiteDB.hasTable("steps", in: handle),
                  let indexes = SQLiteDB.rows(handle, "SELECT idx FROM gen_metadata WHERE idx >= ? ORDER BY idx", [.int(start)])
            else { return nil }

            var stepStmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "SELECT metadata FROM steps WHERE idx = ?", -1, &stepStmt, nil) == SQLITE_OK,
                  let stepStmt
            else { return nil }
            defer { sqlite3_finalize(stepStmt) }

            let scratchCapacity = 4096
            let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: scratchCapacity)
            defer { scratch.deallocate() }

            var reading = Reading(rows: [], next: start)
            for row in indexes {
                // One still streaming is read again next time. One that never finished is passed
                // over once a later one has: a conversation runs one generation at a time.
                guard case let .int(index) = row[0], index < .max,
                      let info = generation(index, in: handle, stepStmt: stepStmt, scratch: scratch, scratchCapacity: scratchCapacity)
                else { continue }
                reading.next = index + 1
                // A corrupt or negative count would trap on conversion, so each is bounded first.
                guard info.input < 1 << 40, info.output < 1 << 40, info.cacheRead < 1 << 40 else { continue }
                let tokens = TokenCounts(input: Int64(info.input), output: Int64(info.output), cacheRead: Int64(info.cacheRead))
                guard !tokens.isZero else { continue }
                reading.rows.append(Row(
                    key: info.responseID.flatMap { $0.isEmpty ? nil : $0 } ?? "\(fallbackKey):\(index)",
                    record: UsageRecord(timestamp: info.completed, model: info.model, tokens: tokens)))
            }
            return reading
        }
    }

    /// A generation lists the steps it produced. Its first step is the model's reply, which gets a
    /// completion time and the request's usage in one write. The request itself can be tens of
    /// megabytes (inline video), so only the fields needed are read from the blob.
    private static func generation(
        _ index: Int64, in handle: OpaquePointer, stepStmt: OpaquePointer,
        scratch: UnsafeMutablePointer<UInt8>, scratchCapacity: Int
    ) -> GenerationInfo? {
        var blob: OpaquePointer?
        guard sqlite3_blob_open(handle, "main", "gen_metadata", "data", index, 0, &blob) == SQLITE_OK, let blob else {
            sqlite3_blob_close(blob)
            return nil
        }
        defer { sqlite3_blob_close(blob) }
        let size = Int(sqlite3_blob_bytes(blob))
        guard size >= 0 else { return nil }
        let reader = Proto.BlobReader(blob: blob, size: size, buffer: scratch, capacity: scratchCapacity)
        guard let top = Proto(blob: reader),
              let step = top.firstVarint(in: 2).flatMap({ Int64(exactly: $0) })
        else { return nil }

        sqlite3_reset(stepStmt)
        sqlite3_clear_bindings(stepStmt)
        sqlite3_bind_int64(stepStmt, 1, step)
        defer { sqlite3_reset(stepStmt) }
        guard sqlite3_step(stepStmt) == SQLITE_ROW else { return nil }
        guard let metaPtr = sqlite3_column_blob(stepStmt, 0) else { return nil }
        let metaCount = Int(sqlite3_column_bytes(stepStmt, 0))
        guard metaCount > 0 else { return nil }

        let metaBuf = UnsafeRawBufferPointer(start: metaPtr, count: metaCount)
        guard let metadata = Proto(metaBuf),
              let completed = metadata.message(7), let seconds = completed.varint(1),
              // Before the year 10000, so a corrupt time can't file the tokens under no real day.
              seconds < 253_402_300_800,
              let usage = metadata.message(9),
              let model = top.message(1)?.string(19), !model.isEmpty
        else { return nil }

        // Whole seconds: only the day is kept, and adding the nanoseconds as a Double could round
        // a reply at 23:59:59.999999999 into the next day.
        return GenerationInfo(
            model: ModelName.normalize(model),
            completed: Date(timeIntervalSince1970: TimeInterval(seconds)),
            input: usage.varint(2) ?? 0,
            output: usage.varint(3) ?? 0,
            cacheRead: usage.varint(5) ?? 0,
            responseID: usage.string(7))
    }
}

/// A Protocol Buffers message that reads only needed fields (skipping large payloads without
/// loading them) and supports zero-copy parsing over raw memory or buffered `sqlite3_blob` reads.
struct Proto {
    enum Value {
        case varint(UInt64)
        case bytes(Range<Int>)
    }

    /// Buffered incremental reader over an open `sqlite3_blob`. Small sequential reads (headers,
    /// scalar fields) hit the 4 KB window with zero allocations; skipped fields advance the offset
    /// without reading their bytes from SQLite.
    final class BlobReader {
        private let blob: OpaquePointer
        let size: Int
        private let buffer: UnsafeMutablePointer<UInt8>
        private let capacity: Int
        private var windowStart: Int = 0
        private var windowEnd: Int = 0

        init(blob: OpaquePointer, size: Int, buffer: UnsafeMutablePointer<UInt8>, capacity: Int) {
            self.blob = blob
            self.size = size
            self.buffer = buffer
            self.capacity = capacity
        }

        func withBytes<T>(offset: Int, count: Int, upperBound: Int, _ body: (UnsafeBufferPointer<UInt8>) -> T?) -> T? {
            if count == 0 {
                return body(UnsafeBufferPointer(start: nil, count: 0))
            }
            guard offset >= 0, count > 0, offset <= size, count <= size - offset else { return nil }
            if offset >= windowStart && offset + count <= windowEnd {
                return body(UnsafeBufferPointer(start: buffer + (offset - windowStart), count: count))
            }
            if count <= capacity {
                let limit = min(size, max(offset + count, upperBound))
                let readCount = min(capacity, limit - offset)
                guard let cCount = Int32(exactly: readCount), let cOffset = Int32(exactly: offset),
                      sqlite3_blob_read(blob, buffer, cCount, cOffset) == SQLITE_OK else {
                    windowStart = 0
                    windowEnd = 0
                    return nil
                }
                windowStart = offset
                windowEnd = offset + readCount
                return body(UnsafeBufferPointer(start: buffer, count: count))
            }
            guard let cCount = Int32(exactly: count), let cOffset = Int32(exactly: offset) else { return nil }
            var tmp = [UInt8](repeating: 0, count: count)
            guard sqlite3_blob_read(blob, &tmp, cCount, cOffset) == SQLITE_OK else { return nil }
            return tmp.withUnsafeBufferPointer(body)
        }
    }

    private enum Source {
        case bytes([UInt8])
        case raw(UnsafeRawBufferPointer)
        case blob(BlobReader)
        case closure((Int, Int) -> [UInt8]?)

        func withBytes<T>(offset: Int, count: Int, upperBound: Int, _ body: (UnsafeBufferPointer<UInt8>) -> T?) -> T? {
            switch self {
            case let .bytes(arr):
                guard offset >= 0, count >= 0, offset + count <= arr.count else { return nil }
                return arr.withUnsafeBufferPointer { buf in
                    guard let base = buf.baseAddress else {
                        return count == 0 ? body(UnsafeBufferPointer(start: nil, count: 0)) : nil
                    }
                    return body(UnsafeBufferPointer(start: base + offset, count: count))
                }
            case let .raw(buf):
                guard offset >= 0, count >= 0, offset + count <= buf.count else { return nil }
                guard let base = buf.baseAddress else {
                    return count == 0 ? body(UnsafeBufferPointer(start: nil, count: 0)) : nil
                }
                return body(UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self) + offset, count: count))
            case let .blob(reader):
                return reader.withBytes(offset: offset, count: count, upperBound: upperBound, body)
            case let .closure(read):
                guard let chunk = read(offset, count) else { return nil }
                return chunk.withUnsafeBufferPointer(body)
            }
        }
    }

    private let source: Source
    private let fields: [(number: Int, value: Value)]

    init?(_ bytes: [UInt8]) {
        self.init(range: 0..<bytes.count, source: .bytes(bytes))
    }

    init?(_ buffer: UnsafeRawBufferPointer) {
        self.init(range: 0..<buffer.count, source: .raw(buffer))
    }

    init?(blob reader: BlobReader) {
        self.init(range: 0..<reader.size, source: .blob(reader))
    }

    init?(count: Int, read: @escaping (Int, Int) -> [UInt8]?) {
        self.init(range: 0..<count, source: .closure(read))
    }

    private init?(range: Range<Int>, source: Source) {
        var fields: [(Int, Value)] = []
        var offset = range.lowerBound
        while offset < range.upperBound {
            // A key and a length are at most 10 bytes each.
            let headerLen = min(20, range.upperBound - offset)
            enum Step {
                case varint(number: Int, value: UInt64, advance: Int)
                case skip(advance: Int)
                case bytes(number: Int, range: Range<Int>, nextOffset: Int)
            }
            let step: Step? = source.withBytes(offset: offset, count: headerLen, upperBound: range.upperBound) { header in
                var i = 0
                // Field numbers run from 1 to 2^29 - 1. Zeros, as in a misread media field, aren't a message.
                guard let key = Self.varint(header, at: &i), (1..<1 << 29).contains(key >> 3) else { return nil }
                let number = Int(key >> 3)
                switch key & 7 {
                case 0:
                    guard let value = Self.varint(header, at: &i) else { return nil }
                    return .varint(number: number, value: value, advance: i)
                case 1:
                    let advance = i + 8
                    guard offset + advance <= range.upperBound else { return nil }
                    return .skip(advance: advance)
                case 5:
                    let advance = i + 4
                    guard offset + advance <= range.upperBound else { return nil }
                    return .skip(advance: advance)
                case 2:
                    guard let length = Self.varint(header, at: &i),
                          length <= UInt64(range.upperBound - offset - i)
                    else { return nil }
                    let start = offset + i
                    let end = start + Int(length)
                    return .bytes(number: number, range: start..<end, nextOffset: end)
                default:
                    return nil
                }
            }
            guard let step else { return nil }
            switch step {
            case let .varint(number, value, advance):
                fields.append((number, .varint(value)))
                offset += advance
            case let .skip(advance):
                offset += advance
            case let .bytes(number, fieldRange, nextOffset):
                fields.append((number, .bytes(fieldRange)))
                offset = nextOffset
            }
        }
        guard offset == range.upperBound else { return nil }
        self.source = source
        self.fields = fields
    }

    func varint(_ number: Int) -> UInt64? {
        for field in fields where field.number == number {
            if case let .varint(v) = field.value { return v }
        }
        return nil
    }

    /// Decodes the first varint inside a length-delimited field (e.g. packed repeated field) without allocating.
    func firstVarint(in number: Int, limit: Int = 1 << 16) -> UInt64? {
        for field in fields where field.number == number {
            guard case let .bytes(range) = field.value else { continue }
            guard range.count <= limit else { return nil }
            let count = min(10, range.count)
            return source.withBytes(offset: range.lowerBound, count: count, upperBound: range.upperBound) { buf in
                var i = 0
                return Self.varint(buf, at: &i)
            }
        }
        return nil
    }

    /// A length-delimited field, refused past `limit` bytes so a corrupt length can't load a request.
    func bytes(_ number: Int, limit: Int = 1 << 16) -> [UInt8]? {
        for field in fields where field.number == number {
            guard case let .bytes(range) = field.value else { continue }
            guard range.count <= limit else { return nil }
            return source.withBytes(offset: range.lowerBound, count: range.count, upperBound: range.upperBound) { buf in
                Array(buf)
            }
        }
        return nil
    }

    func string(_ number: Int, limit: Int = 1 << 16) -> String? {
        for field in fields where field.number == number {
            guard case let .bytes(range) = field.value else { continue }
            guard range.count <= limit else { return nil }
            return source.withBytes(offset: range.lowerBound, count: range.count, upperBound: range.upperBound) { buf in
                String(decoding: buf, as: UTF8.self)
            }
        }
        return nil
    }

    /// A nested message, read through the same source.
    func message(_ number: Int) -> Proto? {
        for field in fields where field.number == number {
            if case let .bytes(range) = field.value { return Proto(range: range, source: source) }
        }
        return nil
    }

    /// The first varint in `bytes`, as in a packed repeated field.
    static func varint(_ bytes: [UInt8]) -> UInt64? {
        bytes.withUnsafeBufferPointer { buf in
            var i = 0
            return varint(buf, at: &i)
        }
    }

    private static func varint(_ bytes: UnsafeBufferPointer<UInt8>, at i: inout Int) -> UInt64? {
        var value: UInt64 = 0
        let count = bytes.count
        for shift in stride(from: 0, to: 70, by: 7) {
            guard i < count else { return nil }
            let byte = bytes[i]
            i += 1
            // The tenth byte holds the 64th bit alone; more would be dropped, not decoded.
            if shift == 63, byte > 1 { return nil }
            value |= UInt64(byte & 0x7F) << UInt64(shift)
            if byte < 0x80 { return value }
        }
        return nil
    }
}
