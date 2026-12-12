import Foundation

/// Parser for Claude Code transcripts (`~/.claude/projects/**/*.jsonl`).
///
/// Claude Code writes an `assistant` line per content block of a response while it streams,
/// all sharing one `message.id`: early copies carry partial or zero usage, the last one the
/// final counts. So a message's usage is not known from any single line. We keep the latest
/// usage per `message.id` and let the store count it once, replacing earlier counts.
///
/// The same `message.id` also recurs across files when a session is resumed or forked (the
/// history is copied into the new transcript), so de-duplication is global, not per file.
public enum ClaudeLogParser {
    /// An advisor call recorded inside `message.usage.iterations` (`type: "advisor_message"`).
    public struct AdvisorUsage: Sendable, Equatable {
        /// Position in `message.usage.iterations`, used to build a stable key per message.
        public var position: Int
        public var model: String
        public var tokens: TokenCounts

        public init(position: Int, model: String, tokens: TokenCounts) {
            self.position = position
            self.model = model
            self.tokens = tokens
        }
    }

    public struct Entry: Sendable, Equatable {
        public var messageID: String
        public var record: UsageRecord
        public var advisors: [AdvisorUsage] = []
    }

    private static let assistantMarker: StaticString = #""type":"assistant""#
    private static let assistantLiteral: StaticString = #""assistant""#
    private static let typeKeyLiteral: StaticString = #""type""#

    @inline(__always)
    fileprivate static func hasMarker(_ marker: StaticString, in base: UnsafeRawPointer, count: Int) -> Bool {
        memmem(base, count, marker.utf8Start, marker.utf8CodeUnitCount) != nil
    }

    /// Detects non-compact JSON where `"type"` has whitespace before or after `:`.
    fileprivate static func hasSpacedType(in base: UnsafeRawPointer, count: Int) -> Bool {
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let keyLen = typeKeyLiteral.utf8CodeUnitCount
        var offset = 0
        while offset + keyLen < count {
            guard let match = memmem(base + offset, count - offset, typeKeyLiteral.utf8Start, keyLen) else {
                return false
            }
            let after = base.distance(to: match) + keyLen
            if after < count {
                let b = ptr[after]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { return true }
                if b == 0x3A, after + 1 < count {
                    let b2 = ptr[after + 1]
                    if b2 == 0x20 || b2 == 0x09 || b2 == 0x0A || b2 == 0x0D { return true }
                }
            }
            offset = after
        }
        return false
    }

    public static func parse(line: UnsafeRawBufferPointer) -> Entry? {
        // Cheap filter first: only assistant lines carry usage.
        guard let base = line.baseAddress, line.count > 0 else { return nil }
        guard hasMarker(assistantMarker, in: base, count: line.count)
            || (hasMarker(assistantLiteral, in: base, count: line.count) && hasSpacedType(in: base, count: line.count))
        else { return nil }
        guard case let .matched(parsed) = parseAssistant(line: line, collectTools: false) else { return nil }
        return parsed.entry
    }

    /// Finds the first `"name":"value"` in compact JSON and returns the unescaped value.
    static func stringField(_ name: String, in data: Data) -> String? {
        data.withUnsafeBytes { buf in
            guard let base = buf.baseAddress, buf.count > 0 else { return nil }
            let key = "\"\(name)\":\""
            let quoteOffset: Int? = key.utf8.withContiguousStorageIfAvailable { kbuf -> Int? in
                guard let kbase = kbuf.baseAddress,
                      let found = memmem(base, buf.count, kbase, kbuf.count)
                else { return nil }
                return base.distance(to: found) + kbuf.count - 1
            } ?? Array(key.utf8).withUnsafeBytes { kbuf -> Int? in
                guard let kbase = kbuf.baseAddress,
                      let found = memmem(base, buf.count, kbase, kbuf.count)
                else { return nil }
                return base.distance(to: found) + kbuf.count - 1
            }
            guard let quoteOffset else { return nil }
            var scanner = JSONScanner(base: base.assumingMemoryBound(to: UInt8.self), count: buf.count, pos: quoteOffset)
            guard let raw = scanner.scanString() else { return nil }
            return scanner.decodeString(raw)
        }
    }

    // MARK: Streaming JSON Parsers

    fileprivate enum ParseOutcome<T> {
        case matched(T)
        case wrongType
        case invalid
    }

    fileprivate struct ParsedAssistant {
        var entry: Entry?
        var tools: [ToolUse]
        var isSidechain: Bool
    }

    fileprivate struct ParsedUser {
        var timestamp: Date?
        var isMeta: Bool
        var isCompactSummary: Bool
        var isSidechain: Bool
        var uuid: String?
        var originIsObject: Bool
        var originIsHuman: Bool
        var hasToolResult: Bool
        var toolResultID: String?
        var toolResultIsError: Bool
        var textIsNotTyped: Bool
        var patch: (added: Int64, removed: Int64)?
        var createLines: Int64?
    }

    fileprivate struct ParsedCompaction {
        var id: String
        var at: Date
        var droppedTokens: Int64
    }

    private struct RawUsageFields {
        var input: Int64?
        var output: Int64?
        var totalWrite: Int64?
        var write1h: Int64?
        var cacheRead: Int64?

        var tokens: TokenCounts {
            let tw = max(totalWrite ?? 0, 0)
            let w1h = min(max(write1h ?? 0, 0), tw)
            return TokenCounts(
                input: max(input ?? 0, 0),
                output: max(output ?? 0, 0),
                cacheWrite: tw - w1h,
                cacheWrite1h: w1h,
                cacheRead: max(cacheRead ?? 0, 0))
        }

        mutating func readField(key: JSONScanner.RawString, scanner: inout JSONScanner, depth: Int) -> Bool? {
            if scanner.equals(key, ascii: "input_tokens") {
                return scanner.readOptionalInt64(&input, depth: depth)
            }
            if scanner.equals(key, ascii: "output_tokens") {
                return scanner.readOptionalInt64(&output, depth: depth)
            }
            if scanner.equals(key, ascii: "cache_creation_input_tokens") {
                return scanner.readOptionalInt64(&totalWrite, depth: depth)
            }
            if scanner.equals(key, ascii: "cache_read_input_tokens") {
                return scanner.readOptionalInt64(&cacheRead, depth: depth)
            }
            if scanner.equals(key, ascii: "cache_creation") {
                write1h = nil
                if scanner.peek() == 0x7B {
                    var ephemeral1h: Int64?
                    let ok = scanner.scanObject(depth: depth) { cKey, cs in
                        if cs.equals(cKey, ascii: "ephemeral_1h_input_tokens") {
                            return cs.readOptionalInt64(&ephemeral1h, depth: depth + 1)
                        }
                        return cs.skipValue(depth: depth + 1)
                    }
                    if !ok { return false }
                    write1h = ephemeral1h
                    return true
                }
                return scanner.skipValue(depth: depth)
            }
            return nil
        }
    }

    fileprivate static func parseAssistant(line: UnsafeRawBufferPointer, collectTools: Bool) -> ParseOutcome<ParsedAssistant> {
        guard var scanner = JSONScanner(line) else { return .invalid }
        var isAssistant = false
        var timestamp: Date?
        var isSidechain = false

        var messageID: String?
        var messageModel: String?
        var hasUsage = false
        var usageTokens = TokenCounts()
        var advisors: [AdvisorUsage] = []
        var tools: [ToolUse] = []

        let ok = scanner.scanObject(depth: 0) { key, s in
            if s.equals(key, ascii: "type") {
                if s.peek() == 0x22 {
                    guard let raw = s.scanString() else { return false }
                    isAssistant = s.equals(raw, ascii: "assistant")
                    return true
                }
                isAssistant = false
                return s.skipValue(depth: 1)
            }
            if s.equals(key, ascii: "timestamp") {
                return s.readOptionalISODate(&timestamp, depth: 1)
            }
            if s.equals(key, ascii: "isSidechain") {
                return s.readOptionalBool(&isSidechain, depth: 1)
            }
            if s.equals(key, ascii: "message") {
                messageID = nil
                messageModel = nil
                hasUsage = false
                usageTokens = TokenCounts()
                advisors.removeAll(keepingCapacity: true)
                tools.removeAll(keepingCapacity: true)
                guard s.peek() == 0x7B else { return s.skipValue(depth: 1) }
                return s.scanObject(depth: 1) { mKey, ms in
                    if ms.equals(mKey, ascii: "id") {
                        return ms.readOptionalString(&messageID, depth: 2)
                    }
                    if ms.equals(mKey, ascii: "model") {
                        return ms.readOptionalString(&messageModel, depth: 2)
                    }
                    if ms.equals(mKey, ascii: "usage") {
                        hasUsage = false
                        usageTokens = TokenCounts()
                        advisors.removeAll(keepingCapacity: true)
                        guard ms.peek() == 0x7B else { return ms.skipValue(depth: 2) }
                        var rawUsage = RawUsageFields()
                        var parsedAdvisors: [AdvisorUsage] = []
                        let uOk = ms.scanObject(depth: 2) { uKey, us in
                            if let handled = rawUsage.readField(key: uKey, scanner: &us, depth: 3) {
                                return handled
                            }
                            if us.equals(uKey, ascii: "iterations") {
                                parsedAdvisors.removeAll(keepingCapacity: true)
                                guard us.peek() == 0x5B else { return us.skipValue(depth: 3) }
                                var allObjects = true
                                let aOk = us.scanArray(depth: 3) { idx, ais in
                                    guard ais.peek() == 0x7B else {
                                        allObjects = false
                                        return ais.skipValue(depth: 4)
                                    }
                                    var isAdvisor = false
                                    var advModel: String?
                                    var advUsage = RawUsageFields()
                                    let iOk = ais.scanObject(depth: 4) { iKey, isc in
                                        if isc.equals(iKey, ascii: "type") {
                                            if isc.peek() == 0x22 {
                                                guard let raw = isc.scanString() else { return false }
                                                isAdvisor = isc.equals(raw, ascii: "advisor_message")
                                                return true
                                            }
                                            isAdvisor = false
                                            return isc.skipValue(depth: 5)
                                        }
                                        if isc.equals(iKey, ascii: "model") {
                                            return isc.readOptionalString(&advModel, depth: 5)
                                        }
                                        if let handled = advUsage.readField(key: iKey, scanner: &isc, depth: 5) {
                                            return handled
                                        }
                                        return isc.skipValue(depth: 5)
                                    }
                                    guard iOk else { return false }
                                    if isAdvisor {
                                        let m = advModel ?? "unknown"
                                        if m != "<synthetic>" {
                                            let t = advUsage.tokens
                                            if !t.isZero {
                                                parsedAdvisors.append(AdvisorUsage(position: idx, model: m, tokens: t))
                                            }
                                        }
                                    }
                                    return true
                                }
                                guard aOk else { return false }
                                if !allObjects { parsedAdvisors.removeAll() }
                                return true
                            }
                            return us.skipValue(depth: 3)
                        }
                        guard uOk else { return false }
                        hasUsage = true
                        usageTokens = rawUsage.tokens
                        advisors = parsedAdvisors
                        return true
                    }
                    if collectTools, ms.equals(mKey, ascii: "content") {
                        tools.removeAll(keepingCapacity: true)
                        guard ms.peek() == 0x5B else { return ms.skipValue(depth: 2) }
                        var allObjects = true
                        let cOk = ms.scanArray(depth: 2) { _, cs in
                            guard cs.peek() == 0x7B else {
                                allObjects = false
                                return cs.skipValue(depth: 3)
                            }
                            var isToolUse = false
                            var toolID: String?
                            var toolName: String?
                            let bOk = cs.scanObject(depth: 3) { bKey, bs in
                                if bs.equals(bKey, ascii: "type") {
                                    if bs.peek() == 0x22 {
                                        guard let raw = bs.scanString() else { return false }
                                        isToolUse = bs.equals(raw, ascii: "tool_use")
                                        return true
                                    }
                                    isToolUse = false
                                    return bs.skipValue(depth: 4)
                                }
                                if bs.equals(bKey, ascii: "id") {
                                    return bs.readOptionalString(&toolID, depth: 4)
                                }
                                if bs.equals(bKey, ascii: "name") {
                                    return bs.readOptionalString(&toolName, depth: 4)
                                }
                                return bs.skipValue(depth: 4)
                            }
                            guard bOk else { return false }
                            if isToolUse, let id = toolID {
                                tools.append(ToolUse(id: id, name: ToolName.normalize(toolName ?? "")))
                            }
                            return true
                        }
                        guard cOk else { return false }
                        if !allObjects { tools.removeAll() }
                        return true
                    }
                    return ms.skipValue(depth: 2)
                }
            }
            return s.skipValue(depth: 1)
        }
        guard ok, scanner.isAtEndAfterWhitespace() else { return .invalid }
        guard isAssistant else { return .wrongType }

        var entry: Entry?
        if hasUsage, let id = messageID, let ts = timestamp {
            let model = messageModel ?? "unknown"
            if model != "<synthetic>" {
                entry = Entry(
                    messageID: id,
                    record: UsageRecord(timestamp: ts, model: model, tokens: usageTokens),
                    advisors: advisors)
            }
        }
        return .matched(ParsedAssistant(entry: entry, tools: tools, isSidechain: isSidechain))
    }

    /// User lines older Claude Code versions write without an `origin` that nobody typed.
    private static let notTypedPrefixes: [StaticString] = [
        "<task-notification>",
        "<local-command",
        "[Request interrupted",
        "<system-reminder>",
    ]

    fileprivate static func parseUser(line: UnsafeRawBufferPointer) -> ParseOutcome<ParsedUser> {
        guard var scanner = JSONScanner(line) else { return .invalid }
        var isUser = false
        var timestamp: Date?
        var isMeta = false
        var isCompactSummary = false
        var isSidechain = false
        var uuid: String?
        var originIsObject = false
        var originIsHuman = false

        var contentIsString = false
        var contentStringNotTyped = false
        var hasToolResult = false
        var toolResultID: String?
        var toolResultIsError = false
        var firstTextFound = false
        var firstTextNotTyped = false

        var hasToolUseResult = false
        var patch: (added: Int64, removed: Int64)?
        var editIsCreate = false
        var createContentRaw: JSONScanner.RawString?

        let ok = scanner.scanObject(depth: 0) { key, s in
            if s.equals(key, ascii: "type") {
                if s.peek() == 0x22 {
                    guard let raw = s.scanString() else { return false }
                    isUser = s.equals(raw, ascii: "user")
                    return true
                }
                isUser = false
                return s.skipValue(depth: 1)
            }
            if s.equals(key, ascii: "timestamp") {
                return s.readOptionalISODate(&timestamp, depth: 1)
            }
            if s.equals(key, ascii: "isMeta") {
                return s.readOptionalBool(&isMeta, depth: 1)
            }
            if s.equals(key, ascii: "isCompactSummary") {
                return s.readOptionalBool(&isCompactSummary, depth: 1)
            }
            if s.equals(key, ascii: "isSidechain") {
                return s.readOptionalBool(&isSidechain, depth: 1)
            }
            if s.equals(key, ascii: "uuid") {
                return s.readOptionalString(&uuid, depth: 1)
            }
            if s.equals(key, ascii: "origin") {
                originIsObject = false
                originIsHuman = false
                guard s.peek() == 0x7B else { return s.skipValue(depth: 1) }
                originIsObject = true
                return s.scanObject(depth: 1) { oKey, os in
                    if os.equals(oKey, ascii: "kind") {
                        if os.peek() == 0x22 {
                            guard let raw = os.scanString() else { return false }
                            originIsHuman = os.equals(raw, ascii: "human")
                            return true
                        }
                        originIsHuman = false
                        return os.skipValue(depth: 2)
                    }
                    return os.skipValue(depth: 2)
                }
            }
            if s.equals(key, ascii: "message") {
                contentIsString = false
                contentStringNotTyped = false
                hasToolResult = false
                toolResultID = nil
                toolResultIsError = false
                firstTextFound = false
                firstTextNotTyped = false
                guard s.peek() == 0x7B else { return s.skipValue(depth: 1) }
                return s.scanObject(depth: 1) { mKey, ms in
                    if ms.equals(mKey, ascii: "content") {
                        contentIsString = false
                        contentStringNotTyped = false
                        hasToolResult = false
                        toolResultID = nil
                        toolResultIsError = false
                        firstTextFound = false
                        firstTextNotTyped = false
                        let p = ms.peek()
                        if p == 0x22 {
                            guard let raw = ms.scanString() else { return false }
                            contentIsString = true
                            contentStringNotTyped = ms.hasPrefix(raw, in: notTypedPrefixes)
                            return true
                        }
                        if p == 0x5B {
                            var allObjects = true
                            let aOk = ms.scanArray(depth: 2) { _, bs in
                                guard bs.peek() == 0x7B else {
                                    allObjects = false
                                    return bs.skipValue(depth: 3)
                                }
                                var blockKind: UInt8 = 0 // 0=other, 1=tool_result, 2=text
                                var blockToolUseID: String?
                                var blockIsError = false
                                var blockTextNotTyped = false
                                let bOk = bs.scanObject(depth: 3) { bKey, bsc in
                                    if bsc.equals(bKey, ascii: "type") {
                                        if bsc.peek() == 0x22 {
                                            guard let raw = bsc.scanString() else { return false }
                                            if bsc.equals(raw, ascii: "tool_result") {
                                                blockKind = 1
                                            } else if bsc.equals(raw, ascii: "text") {
                                                blockKind = 2
                                            } else {
                                                blockKind = 0
                                            }
                                            return true
                                        }
                                        blockKind = 0
                                        return bsc.skipValue(depth: 4)
                                    }
                                    if bsc.equals(bKey, ascii: "tool_use_id") {
                                        if !hasToolResult {
                                            return bsc.readOptionalString(&blockToolUseID, depth: 4)
                                        }
                                        return bsc.skipValue(depth: 4)
                                    }
                                    if bsc.equals(bKey, ascii: "is_error") {
                                        if !hasToolResult {
                                            return bsc.readOptionalBool(&blockIsError, depth: 4)
                                        }
                                        return bsc.skipValue(depth: 4)
                                    }
                                    if bsc.equals(bKey, ascii: "text") {
                                        if !firstTextFound {
                                            if bsc.peek() == 0x22 {
                                                guard let raw = bsc.scanString() else { return false }
                                                blockTextNotTyped = bsc.hasPrefix(raw, in: notTypedPrefixes)
                                                return true
                                            }
                                            blockTextNotTyped = false
                                        }
                                        return bsc.skipValue(depth: 4)
                                    }
                                    return bsc.skipValue(depth: 4)
                                }
                                guard bOk else { return false }
                                if blockKind == 1, !hasToolResult {
                                    hasToolResult = true
                                    toolResultID = blockToolUseID
                                    toolResultIsError = blockIsError
                                } else if blockKind == 2, !firstTextFound {
                                    firstTextFound = true
                                    firstTextNotTyped = blockTextNotTyped
                                }
                                return true
                            }
                            guard aOk else { return false }
                            if !allObjects {
                                hasToolResult = false
                                toolResultID = nil
                                toolResultIsError = false
                                firstTextFound = false
                                firstTextNotTyped = false
                            }
                            return true
                        }
                        return ms.skipValue(depth: 2)
                    }
                    return ms.skipValue(depth: 2)
                }
            }
            if s.equals(key, ascii: "toolUseResult") {
                hasToolUseResult = false
                patch = nil
                editIsCreate = false
                createContentRaw = nil
                guard s.peek() == 0x7B else { return s.skipValue(depth: 1) }
                hasToolUseResult = true
                return s.scanObject(depth: 1) { rKey, rs in
                    if rs.equals(rKey, ascii: "structuredPatch") {
                        patch = nil
                        guard rs.peek() == 0x5B else { return rs.skipValue(depth: 2) }
                        var allHunkObjects = true
                        var hunkCount = 0
                        var totalAdded: Int64 = 0
                        var totalRemoved: Int64 = 0
                        let pOk = rs.scanArray(depth: 2) { _, hs in
                            hunkCount += 1
                            guard hs.peek() == 0x7B else {
                                allHunkObjects = false
                                return hs.skipValue(depth: 3)
                            }
                            var hunkAdded: Int64 = 0
                            var hunkRemoved: Int64 = 0
                            let hOk = hs.scanObject(depth: 3) { hKey, hsc in
                                if hsc.equals(hKey, ascii: "lines") {
                                    hunkAdded = 0
                                    hunkRemoved = 0
                                    guard hsc.peek() == 0x5B else { return hsc.skipValue(depth: 4) }
                                    var allStrings = true
                                    var a: Int64 = 0
                                    var r: Int64 = 0
                                    let lOk = hsc.scanArray(depth: 4) { _, ls in
                                        guard ls.peek() == 0x22 else {
                                            allStrings = false
                                            return ls.skipValue(depth: 5)
                                        }
                                        guard let raw = ls.scanString() else { return false }
                                        if let first = ls.firstDecodedByte(raw) {
                                            if first == 0x2B { a += 1 } // '+'
                                            else if first == 0x2D { r += 1 } // '-'
                                        }
                                        return true
                                    }
                                    guard lOk else { return false }
                                    if allStrings {
                                        hunkAdded = a
                                        hunkRemoved = r
                                    }
                                    return true
                                }
                                return hsc.skipValue(depth: 4)
                            }
                            guard hOk else { return false }
                            totalAdded += hunkAdded
                            totalRemoved += hunkRemoved
                            return true
                        }
                        guard pOk else { return false }
                        if allHunkObjects && hunkCount > 0 {
                            patch = (totalAdded, totalRemoved)
                        }
                        return true
                    }
                    if rs.equals(rKey, ascii: "type") {
                        if rs.peek() == 0x22 {
                            guard let raw = rs.scanString() else { return false }
                            editIsCreate = rs.equals(raw, ascii: "create")
                            return true
                        }
                        editIsCreate = false
                        return rs.skipValue(depth: 2)
                    }
                    if rs.equals(rKey, ascii: "content") {
                        if rs.peek() == 0x22 {
                            guard let raw = rs.scanString() else { return false }
                            createContentRaw = raw
                            return true
                        }
                        createContentRaw = nil
                        return rs.skipValue(depth: 2)
                    }
                    return rs.skipValue(depth: 2)
                }
            }
            return s.skipValue(depth: 1)
        }
        guard ok, scanner.isAtEndAfterWhitespace() else { return .invalid }
        guard isUser else { return .wrongType }

        let textIsNotTyped = contentIsString ? contentStringNotTyped : firstTextNotTyped
        let finalCreateLines: Int64? = (hasToolUseResult && editIsCreate && patch == nil)
            ? createContentRaw.map { scanner.countLines(in: $0) }
            : nil
        return .matched(ParsedUser(
            timestamp: timestamp,
            isMeta: isMeta,
            isCompactSummary: isCompactSummary,
            isSidechain: isSidechain,
            uuid: uuid,
            originIsObject: originIsObject,
            originIsHuman: originIsHuman,
            hasToolResult: hasToolResult,
            toolResultID: toolResultID,
            toolResultIsError: toolResultIsError,
            textIsNotTyped: textIsNotTyped,
            patch: hasToolUseResult ? patch : nil,
            createLines: finalCreateLines))
    }

    fileprivate static func parseCompaction(line: UnsafeRawBufferPointer) -> ParseOutcome<ParsedCompaction> {
        guard var scanner = JSONScanner(line) else { return .invalid }
        var isSystem = false
        var isCompactBoundary = false
        var uuid: String?
        var timestamp: Date?
        var preTokens: Int64?
        var postTokens: Int64?

        let ok = scanner.scanObject(depth: 0) { key, s in
            if s.equals(key, ascii: "type") {
                if s.peek() == 0x22 {
                    guard let raw = s.scanString() else { return false }
                    isSystem = s.equals(raw, ascii: "system")
                    return true
                }
                isSystem = false
                return s.skipValue(depth: 1)
            }
            if s.equals(key, ascii: "subtype") {
                if s.peek() == 0x22 {
                    guard let raw = s.scanString() else { return false }
                    isCompactBoundary = s.equals(raw, ascii: "compact_boundary")
                    return true
                }
                isCompactBoundary = false
                return s.skipValue(depth: 1)
            }
            if s.equals(key, ascii: "uuid") {
                return s.readOptionalString(&uuid, depth: 1)
            }
            if s.equals(key, ascii: "timestamp") {
                return s.readOptionalISODate(&timestamp, depth: 1)
            }
            if s.equals(key, ascii: "compactMetadata") {
                preTokens = nil
                postTokens = nil
                guard s.peek() == 0x7B else { return s.skipValue(depth: 1) }
                return s.scanObject(depth: 1) { mKey, ms in
                    if ms.equals(mKey, ascii: "preTokens") {
                        return ms.readOptionalInt64(&preTokens, depth: 2)
                    }
                    if ms.equals(mKey, ascii: "postTokens") {
                        return ms.readOptionalInt64(&postTokens, depth: 2)
                    }
                    return ms.skipValue(depth: 2)
                }
            }
            return s.skipValue(depth: 1)
        }
        guard ok, scanner.isAtEndAfterWhitespace() else { return .invalid }
        guard isSystem, isCompactBoundary, let id = uuid, let at = timestamp else { return .wrongType }
        let pre = preTokens ?? 0
        let post = postTokens ?? pre
        let (diff, overflow) = pre.subtractingReportingOverflow(post)
        let dropped: Int64 = overflow ? (pre > post ? Int64.max : 0) : max(diff, 0)
        return .matched(ParsedCompaction(id: id, at: at, droppedTokens: dropped))
    }

    // MARK: Activity

    /// A tool call issued by an assistant message, deduplicated by its block id.
    public struct ToolUse: Sendable, Equatable {
        public var id: String
        public var name: String
    }

    /// What one transcript line adds beyond tokens. `model` is the normalized model the event
    /// belongs to: the one that answered a prompt, made an edit, or had its context compacted.
    public enum Event: Sendable, Equatable {
        /// An assistant line: its usage plus the tool calls and timing it carries.
        case message(Message)
        /// A prompt the user typed (not a tool result, injected context or notification), reported
        /// with the response that answers it.
        case prompt(id: String, at: Date, model: String)
        /// A file edit's result, keyed by the tool call's id.
        case edit(id: String, at: Date, model: String, added: Int64, removed: Int64)
        case compaction(id: String, at: Date, model: String, droppedTokens: Int64)
    }

    public struct Message: Sendable, Equatable {
        public var entry: Entry
        public var tools: [ToolUse]
        public var at: Date
        /// When the request for this response was sent (the last user line before it).
        public var request: Date?
        /// When the agent's step that ends with this response began: the prompt for a turn's first
        /// response, otherwise the previous response (so tool execution counts as agent time).
        public var stepStart: Date?
    }

    /// Per-file reading state, Codable so ingestion can resume at a byte offset. Timing needs the
    /// lines before a response, which may have been read in an earlier ingest.
    public struct Session: Sendable, Codable, Equatable {
        var lastUser: Date?
        var lastUserWasPrompt = false
        var lastAssistant: Date?
        var current: String?
        var currentRequest: Date?
        var currentStepStart: Date?
        /// Subagent transcripts live in their own files under `subagents/`. Older Claude Code
        /// versions interleaved subagent lines into the main transcript, where they can't be timed.
        var subagentFile = false
        /// The model of the latest response.
        var model: String?
        /// The prompt waiting for its answer. It counts under the model that answers it; one that
        /// gets none before the next prompt (a local command like /model, a retried message) doesn't
        /// count.
        var unanswered: Prompt?
        /// Edit tool calls whose results haven't arrived, by call id → model.
        var pendingEdits: [String: String]?

        struct Prompt: Sendable, Codable, Equatable {
            var id: String
            var at: Date
        }

        public init(subagentFile: Bool = false) {
            self.subagentFile = subagentFile
        }

        private static let userMarker: StaticString = #""type":"user""#
        private static let userLiteral: StaticString = #""user""#
        private static let compactMarker: StaticString = #""compact_boundary""#

        public mutating func consume(line: UnsafeRawBufferPointer) -> [Event] {
            guard let base = line.baseAddress, line.count > 0 else { return [] }
            @inline(__always)
            func has(_ marker: StaticString, limit: Int = line.count) -> Bool {
                ClaudeLogParser.hasMarker(marker, in: base, count: limit)
            }

            // Fast prefix check: Claude Code places "type" near the start of each line,
            // avoiding full-line memmem scans on large user/tool_result payloads.
            let prefix = min(line.count, 512)
            var triedAssistant = false
            var triedUser = false
            var triedCompaction = false
            if has(ClaudeLogParser.assistantMarker, limit: prefix) {
                triedAssistant = true
                switch ClaudeLogParser.parseAssistant(line: line, collectTools: true) {
                case let .matched(parsed): return assistant(parsed)
                case .invalid: return []
                case .wrongType: break
                }
            } else if has(Self.userMarker, limit: prefix) {
                triedUser = true
                switch ClaudeLogParser.parseUser(line: line) {
                case let .matched(parsed): return user(parsed)
                case .invalid: return []
                case .wrongType: break
                }
            } else if has(Self.compactMarker, limit: prefix) {
                triedCompaction = true
                switch ClaudeLogParser.parseCompaction(line: line) {
                case let .matched(c):
                    return [.compaction(id: c.id, at: c.at, model: model ?? "unknown", droppedTokens: c.droppedTokens)]
                case .invalid: return []
                case .wrongType: break
                }
            }

            // Full-line fallback (for reordered keys past byte 512 or a nested false-positive marker).
            if !triedAssistant, has(ClaudeLogParser.assistantMarker) {
                triedAssistant = true
                switch ClaudeLogParser.parseAssistant(line: line, collectTools: true) {
                case let .matched(parsed): return assistant(parsed)
                case .invalid: return []
                case .wrongType: break
                }
            }
            if !triedUser, has(Self.userMarker) {
                triedUser = true
                switch ClaudeLogParser.parseUser(line: line) {
                case let .matched(parsed): return user(parsed)
                case .invalid: return []
                case .wrongType: break
                }
            }
            if !triedCompaction, has(Self.compactMarker) {
                triedCompaction = true
                switch ClaudeLogParser.parseCompaction(line: line) {
                case let .matched(c):
                    return [.compaction(id: c.id, at: c.at, model: model ?? "unknown", droppedTokens: c.droppedTokens)]
                case .invalid: return []
                case .wrongType: break
                }
            }

            // Fallback for non-compact JSON with whitespace around ':'.
            if ClaudeLogParser.hasSpacedType(in: base, count: line.count) {
                if !triedAssistant, has(ClaudeLogParser.assistantLiteral) {
                    switch ClaudeLogParser.parseAssistant(line: line, collectTools: true) {
                    case let .matched(parsed): return assistant(parsed)
                    case .invalid: return []
                    case .wrongType: break
                    }
                }
                if !triedUser, has(Self.userLiteral) {
                    if case let .matched(parsed) = ClaudeLogParser.parseUser(line: line) {
                        return user(parsed)
                    }
                }
            }
            return []
        }

        private mutating func assistant(_ parsed: ParsedAssistant) -> [Event] {
            guard let entry = parsed.entry else { return [] }
            let at = entry.record.timestamp
            let tools = parsed.tools
            var request: Date?
            var stepStart: Date?
            if subagentFile || !parsed.isSidechain {
                if entry.messageID != current {
                    let userIsLatest = lastUser.map { u in lastAssistant.map { u >= $0 } ?? true } ?? false
                    current = entry.messageID
                    currentRequest = userIsLatest ? lastUser : nil
                    currentStepStart = userIsLatest && lastUserWasPrompt ? lastUser : lastAssistant
                }
                request = currentRequest
                stepStart = currentStepStart
                lastAssistant = max(lastAssistant ?? at, at)
            }
            let name = ModelName.normalize(entry.record.model)
            model = name
            var edits = pendingEdits ?? [:]
            for t in tools where ToolCategory(tool: t.name) == .edit {
                // Results arrive right after their calls; this only bounds calls that never got one.
                if edits.count >= 256 { edits.removeAll() }
                edits[t.id] = name
            }
            pendingEdits = edits.isEmpty ? nil : edits
            var events: [Event] = []
            if !parsed.isSidechain, let p = unanswered {
                events.append(.prompt(id: p.id, at: p.at, model: name))
                unanswered = nil
            }
            events.append(.message(Message(entry: entry, tools: tools, at: at, request: request, stepStart: stepStart)))
            return events
        }

        private mutating func user(_ parsed: ParsedUser) -> [Event] {
            guard let at = parsed.timestamp else { return [] }
            // Injected context (skill bodies, caveats) arrives with the prompt; it starts nothing.
            if parsed.isMeta || parsed.isCompactSummary { return [] }
            let timed = subagentFile || !parsed.isSidechain

            if timed, parsed.hasToolResult {
                lastUser = at
                lastUserWasPrompt = false
            }
            if parsed.hasToolResult {
                guard let id = parsed.toolResultID else { return [] }
                let by = pendingEdits?.removeValue(forKey: id) ?? model ?? "unknown"
                if pendingEdits?.isEmpty == true { pendingEdits = nil }
                guard !parsed.toolResultIsError else { return [] }
                if let (added, removed) = parsed.patch {
                    return [.edit(id: id, at: at, model: by, added: added, removed: removed)]
                }
                if let lines = parsed.createLines {
                    return [.edit(id: id, at: at, model: by, added: lines, removed: 0)]
                }
                return []
            }

            guard !parsed.isSidechain, let id = parsed.uuid else { return [] }
            if parsed.originIsObject {
                guard parsed.originIsHuman else { return [] }
            } else if parsed.textIsNotTyped {
                return []
            }
            if timed {
                lastUser = at
                lastUserWasPrompt = true
            }
            unanswered = Prompt(id: id, at: at)
            return []
        }
    }
}
