import Foundation

/// Incremental streaming parser for one Codex rollout file (`~/.codex/sessions/**/rollout-*.jsonl`).
/// Adapted from Tinybar (MIT) to Headroom's `JSONScanner` streaming engine.
///
/// Codex logs an `event_msg`/`token_count` line after every model response, carrying the
/// cumulative session total and that response's own usage (`last_token_usage`). We count
/// `last_token_usage`, skipping three kinds of lines that are not new usage:
/// - repeats: the same cumulative total logged twice;
/// - fork replay: a forked session copies the parent's history stamped at the fork instant, so
///   every line whose timestamp is not after the fork's `session_meta` timestamp belongs to the parent;
/// - rewrite replay: when a file is rewritten in place, lines up to `replayThrough` are replayed
///   only to rebuild model/total context without counting tokens or activity again.
public struct CodexLogParser: Sendable, Codable, Equatable {
    public private(set) var model: String?
    private var forkInstant: Date?
    private var lastTotal: [Int64]?
    private var sawMeta = false
    private var lastTimestamp: Date?
    private var replayThrough: Date?
    private var replayTotal: [Int64]?
    /// The cumulative total already counted when `replayThrough` was set.
    private var replaySeenTotal: [Int64]?
    /// When the request for the next response was sent (tool output or turn start).
    private var requestAt: Date?
    /// A subagent's session; its "prompts" come from the parent agent, not the user.
    private var subagent: Bool?

    public init() {}

    /// Rebuild context from a rewritten file without counting its already-seen prefix again.
    init(replaying previous: CodexLogParser) {
        if let pending = previous.replayTotal {
            replayTotal = pending
        } else {
            replayThrough = previous.lastTimestamp ?? previous.replayThrough
            lastTimestamp = replayThrough
            if replayThrough == nil {
                replayTotal = previous.lastTotal
            } else if let seen = previous.replaySeenTotal, let last = previous.lastTotal, seen.count == 3, last.count == 3 {
                // A shorter copy read since then must not lower the watermark.
                replaySeenTotal = [max(seen[0], last[0]), max(seen[1], last[1]), max(seen[2], last[2])]
            } else {
                replaySeenTotal = previous.replaySeenTotal ?? previous.lastTotal
            }
        }
    }

    public mutating func consume(line: Data, stats: (StatEvent) -> Void = { _ in }) -> UsageRecord? {
        line.withUnsafeBytes { consume(line: $0, stats: stats) }
    }

    /// Feeds one JSONL line (without the trailing newline). Returns a record for new usage and
    /// reports activity (tool calls, edits, timing) to `stats`.
    public mutating func consume(line: UnsafeRawBufferPointer, stats: (StatEvent) -> Void = { _ in }) -> UsageRecord? {
        guard !line.isEmpty else { return nil }
        let tsHead = UnsafeRawBufferPointer(rebasing: line.prefix(200))
        let timestamp = Self.parseTimestampField(in: tsHead)
        if let timestamp {
            if let last = lastTimestamp {
                if timestamp > last { lastTimestamp = timestamp }
            } else {
                lastTimestamp = timestamp
            }
        }
        let replay = timestamp.map { at in replayThrough.map { at <= $0 } ?? false } ?? false
        let suppressActivity = replay || replayTotal != nil
        let emit: (StatEvent) -> Void = { event in if !suppressActivity { stats(event) } }

        // Cheap type sniffing on the line head; the envelope's type lives in the first ~160 bytes.
        let head = UnsafeRawBufferPointer(rebasing: line.prefix(160))
        if Self.contains(head, Self.tokenCountMarker) {
            let record = consumeTokenCount(line, fallbackTimestamp: timestamp)
            // A line at the last instant already read may still be new: its cumulative total says so.
            if replay, timestamp == replayThrough, let seen = replaySeenTotal, let now = lastTotal,
               seen.count == 3, now.count == 3, now != seen,
               now[0] >= seen[0] && now[1] >= seen[1] && now[2] >= seen[2]
            {
                return record
            }
            return replay ? nil : record
        }
        if Self.hasActivityMarker(in: head) {
            if let light = Self.light(line) {
                consumeLight(light, line, timestamp: timestamp, stats: emit)
            } else {
                consumeActivity(line, fallbackTimestamp: timestamp, stats: emit)
            }
            return nil
        }
        if Self.contains(head, Self.turnContextMarker) {
            // turn_context can embed large instructions; model sits near the start.
            let prefix = UnsafeRawBufferPointer(rebasing: line.prefix(16 * 1024))
            if let m = Self.stringField("model", in: prefix) { model = m }
            return nil
        }
        if !sawMeta, Self.contains(head, Self.sessionMetaMarker) {
            sawMeta = true
            let prefix = UnsafeRawBufferPointer(rebasing: line.prefix(4 * 1024))
            let meta = UnsafeRawBufferPointer(rebasing: line.prefix(64 * 1024))
            subagent = Self.hasStringField("parent_thread_id", in: meta) || Self.hasStringField("agent_path", in: meta)
            if Self.hasStringField("forked_from_id", in: prefix), let ts = timestamp ?? Self.parseTimestampField(in: prefix) {
                forkInstant = ts
            }
        }
        return nil
    }

    // MARK: Token counts (streaming JSONScanner)

    private struct RawUsage {
        var input: Int64 = 0
        var cached: Int64 = 0
        var cacheWrite: Int64 = 0
        var output: Int64 = 0
        var present = false
    }

    private static func scanUsageObject(_ scanner: inout JSONScanner, depth: Int) -> (ok: Bool, usage: RawUsage) {
        guard scanner.peek() == 0x7B else { return (scanner.skipValue(depth: depth), RawUsage()) }
        var u = RawUsage(present: true)
        let ok = scanner.scanObject(depth: depth) { key, s in
            if s.equals(key, ascii: "input_tokens") {
                return s.readInt64Value(&u.input, depth: depth + 1)
            }
            if s.equals(key, ascii: "cached_input_tokens") {
                return s.readInt64Value(&u.cached, depth: depth + 1)
            }
            if s.equals(key, ascii: "cache_write_input_tokens") {
                return s.readInt64Value(&u.cacheWrite, depth: depth + 1)
            }
            if s.equals(key, ascii: "output_tokens") {
                return s.readInt64Value(&u.output, depth: depth + 1)
            }
            return s.skipValue(depth: depth + 1)
        }
        return (ok, u)
    }

    private mutating func consumeTokenCount(_ line: UnsafeRawBufferPointer, fallbackTimestamp: Date?) -> UsageRecord? {
        guard var scanner = JSONScanner(line) else { return nil }
        var ts: Date? = fallbackTimestamp
        var last = RawUsage()
        var total = RawUsage()

        let ok = scanner.scanObject(depth: 0) { key, s in
            if s.equals(key, ascii: "timestamp") {
                if ts == nil {
                    return s.readOptionalISODate(&ts, depth: 1)
                }
                return s.skipValue(depth: 1)
            }
            if s.equals(key, ascii: "payload") {
                guard s.peek() == 0x7B else { return s.skipValue(depth: 1) }
                return s.scanObject(depth: 1) { pk, ps in
                    if ps.equals(pk, ascii: "info") {
                        guard ps.peek() == 0x7B else { return ps.skipValue(depth: 2) }
                        return ps.scanObject(depth: 2) { ik, iscan in
                            if iscan.equals(ik, ascii: "last_token_usage") {
                                let (uOk, u) = Self.scanUsageObject(&iscan, depth: 3)
                                last = u
                                return uOk
                            }
                            if iscan.equals(ik, ascii: "total_token_usage") {
                                let (uOk, u) = Self.scanUsageObject(&iscan, depth: 3)
                                total = u
                                return uOk
                            }
                            return iscan.skipValue(depth: 3)
                        }
                    }
                    return ps.skipValue(depth: 2)
                }
            }
            return s.skipValue(depth: 1)
        }
        guard ok, last.present, let ts else { return nil }

        if total.present {
            let key = [total.input, total.cached, total.output]
            if key == lastTotal { return nil }
            lastTotal = key
            if let replayTotal, replayTotal.count == 3 {
                if key == replayTotal { self.replayTotal = nil; return nil }
                if key[0] <= replayTotal[0] && key[1] <= replayTotal[1] && key[2] <= replayTotal[2] { return nil }
                self.replayTotal = nil
            }
        }
        if let forkInstant, ts <= forkInstant {
            return nil
        }

        let cached = min(last.cached, last.input)
        let tokens = TokenCounts(
            input: max(last.input - cached - last.cacheWrite, 0),
            output: last.output,
            cacheWrite: last.cacheWrite,
            cacheRead: cached)
        guard !tokens.isZero else { return nil }
        return UsageRecord(timestamp: ts, model: model ?? "unknown", tokens: tokens)
    }

    // MARK: Activity (streaming light & JSONScanner)

    private enum Light {
        case request
        case prompt(setsRequest: Bool)
        case ignore
        case stat(String)
        case edit(added: Int64, removed: Int64)
    }

    private static func light(_ line: UnsafeRawBufferPointer) -> Light? {
        let head = UnsafeRawBufferPointer(rebasing: line.prefix(400))
        if contains(head, itemCompletedMarker) {
            if contains(head, cmdExecMarker) { return .stat(StatKey.tool("Shell")) }
            if contains(head, webSearchItemMarker) { return .stat(StatKey.tool("Web")) }
            if contains(head, mcpItemMarker) { return .stat(StatKey.tool("MCP")) }
            if contains(head, compactionItemMarker) { return .stat(StatKey.compactions) }
            if contains(head, userMessageItemMarker) { return .prompt(setsRequest: false) }
            if contains(head, extensionItemMarker) {
                return contains(line, webKindMarker) ? .stat(StatKey.tool("Web")) : .ignore
            }
            if contains(head, fileChangeItemMarker) {
                let (added, removed) = fileChangeLines(line)
                return .edit(added: added, removed: removed)
            }
            return .ignore
        }
        if contains(head, funcOutputMarker) || contains(head, customOutputMarker) || contains(head, taskStartedMarker) {
            return .request
        }
        if contains(head, userMessageMarker) { return .prompt(setsRequest: true) }
        if contains(head, localShellMarker) { return .stat(StatKey.tool("Shell")) }
        if contains(head, webSearchCallMarker) { return .stat(StatKey.tool("Web")) }
        if contains(head, customToolCallMarker) || contains(head, funcCallMarker) {
            if contains(line, execNameMarker) || contains(line, jsNameMarker) {
                return contains(line, promiseAllMarker) ? .stat(StatKey.parallel) : .ignore
            }
        }
        return nil
    }

    private mutating func consumeLight(_ light: Light, _ line: UnsafeRawBufferPointer, timestamp: Date?, stats: (StatEvent) -> Void) {
        if case .ignore = light { return }
        guard let at = timestamp else { return }
        if let forkInstant, at <= forkInstant { return }
        switch light {
        case .request:
            requestAt = at
        case let .prompt(setsRequest):
            if setsRequest { requestAt = at }
            if subagent != true { stats(StatEvent(timestamp: at, values: [StatKey.prompts: 1])) }
        case let .stat(key):
            stats(StatEvent(timestamp: at, values: [key: 1]))
        case let .edit(added, removed):
            var values: [String: Int64] = [StatKey.tool("Edit"): 1]
            if added > 0 { values[StatKey.linesAdded] = added }
            if removed > 0 { values[StatKey.linesRemoved] = removed }
            stats(StatEvent(timestamp: at, values: values))
        case .ignore:
            break
        }
    }

    /// Parses the few remaining activity events (`token_usage_record`, `task_complete`, legacy tool calls)
    /// using `JSONScanner` without Foundation JSON allocations.
    private mutating func consumeActivity(_ line: UnsafeRawBufferPointer, fallbackTimestamp: Date?, stats: (StatEvent) -> Void) {
        guard var scanner = JSONScanner(line) else { return }
        var ts: Date? = fallbackTimestamp
        var envelope: String?
        var payloadType: String?
        var outputTokens: Int64 = 0
        var durationMs: Int64 = 0
        var toolName: String?
        var patchInput: String?
        var toolArgs: String?

        let ok = scanner.scanObject(depth: 0) { key, s in
            if s.equals(key, ascii: "timestamp") {
                if ts == nil { return s.readOptionalISODate(&ts, depth: 1) }
                return s.skipValue(depth: 1)
            }
            if s.equals(key, ascii: "type") {
                if s.peek() == 0x22, let raw = s.scanString() {
                    envelope = s.decodeString(raw)
                    return true
                }
                return s.skipValue(depth: 1)
            }
            if s.equals(key, ascii: "payload") {
                guard s.peek() == 0x7B else { return s.skipValue(depth: 1) }
                return s.scanObject(depth: 1) { pk, ps in
                    if ps.equals(pk, ascii: "type") {
                        if ps.peek() == 0x22, let raw = ps.scanString() {
                            payloadType = ps.decodeString(raw)
                            return true
                        }
                        return ps.skipValue(depth: 2)
                    }
                    if ps.equals(pk, ascii: "duration_ms") {
                        return ps.readInt64Value(&durationMs, depth: 2)
                    }
                    if ps.equals(pk, ascii: "name") {
                        if ps.peek() == 0x22, let raw = ps.scanString() {
                            toolName = ps.decodeString(raw)
                            return true
                        }
                        return ps.skipValue(depth: 2)
                    }
                    if ps.equals(pk, ascii: "input") {
                        if ps.peek() == 0x22, let raw = ps.scanString() {
                            patchInput = ps.decodeString(raw)
                            return true
                        }
                        return ps.skipValue(depth: 2)
                    }
                    if ps.equals(pk, ascii: "arguments") {
                        if ps.peek() == 0x22, let raw = ps.scanString() {
                            toolArgs = ps.decodeString(raw)
                            return true
                        }
                        return ps.skipValue(depth: 2)
                    }
                    if ps.equals(pk, ascii: "usage") {
                        guard ps.peek() == 0x7B else { return ps.skipValue(depth: 2) }
                        return ps.scanObject(depth: 2) { uk, us in
                            if us.equals(uk, ascii: "output_tokens") {
                                return us.readInt64Value(&outputTokens, depth: 3)
                            }
                            return us.skipValue(depth: 3)
                        }
                    }
                    return ps.skipValue(depth: 2)
                }
            }
            return s.skipValue(depth: 1)
        }
        guard ok, let at = ts else { return }
        if let forkInstant, at <= forkInstant { return }

        switch (envelope, payloadType) {
        case ("token_usage_record", _):
            if let requestAt {
                let ms = at.millis - requestAt.millis
                if SpeedSample.accepts(outputTokens: outputTokens, millis: ms) {
                    stats(StatEvent(timestamp: at, values: [
                        StatKey.speedTokens: outputTokens,
                        StatKey.speedMillis: ms,
                        StatKey.speedSamples: 1,
                    ]))
                }
            }
            requestAt = nil
        case ("event_msg", "task_complete"):
            if durationMs > 0 {
                stats(StatEvent(timestamp: at, values: [StatKey.agentMillis: durationMs]))
            }
        case ("response_item", "function_call"), ("response_item", "custom_tool_call"):
            let name = toolName ?? ""
            switch name {
            case "shell", "container.exec", "exec_command", "local_shell":
                stats(StatEvent(timestamp: at, values: [StatKey.tool("Shell"): 1]))
            case "apply_patch":
                var patch = patchInput ?? ""
                if patch.isEmpty, let args = toolArgs {
                    patch = Self.extractInputFromJSON(args) ?? ""
                }
                let (added, removed) = LineCount.patch(patch)
                var values: [String: Int64] = [StatKey.tool("Edit"): 1]
                if added > 0 { values[StatKey.linesAdded] = added }
                if removed > 0 { values[StatKey.linesRemoved] = removed }
                stats(StatEvent(timestamp: at, values: values))
            default:
                if ToolName.normalize(name) == "MCP" {
                    stats(StatEvent(timestamp: at, values: [StatKey.tool("MCP"): 1]))
                }
            }
        default:
            break
        }
    }

    private static func extractInputFromJSON(_ json: String) -> String? {
        var copy = json
        return copy.withUTF8 { buf in
            let raw = UnsafeRawBufferPointer(buf)
            guard var scanner = JSONScanner(raw) else { return nil }
            var input: String?
            let ok = scanner.scanObject(depth: 0) { key, s in
                if s.equals(key, ascii: "input"), s.peek() == 0x22, let str = s.scanString() {
                    input = s.decodeString(str)
                    return true
                }
                return s.skipValue(depth: 1)
            }
            return ok ? input : nil
        }
    }

    /// Added and removed lines of a FileChange item, counted directly on the raw JSON bytes
    /// without decoding megabyte file contents into Foundation objects. Adapted from Tinybar (MIT).
    static func fileChangeLines(_ line: UnsafeRawBufferPointer) -> (added: Int64, removed: Int64) {
        let bytes = line.bindMemory(to: UInt8.self)
        let n = bytes.count
        guard let base = line.baseAddress, n > 0 else { return (0, 0) }
        func find(_ needle: [UInt8], from: Int) -> Int? {
            guard from < n, n - from >= needle.count else { return nil }
            return needle.withUnsafeBytes { nb -> Int? in
                guard let hit = memmem(base + from, n - from, nb.baseAddress!, nb.count) else { return nil }
                return base.distance(to: hit) + nb.count
            }
        }
        var totalAdded: Int64 = 0
        var totalRemoved: Int64 = 0
        guard var i = find(Self.changesOpenBytes, from: 0) else { return (0, 0) }
        while let t = find(Self.typeFieldBytes, from: i) {
            var j = t
            while j < n, bytes[j] != 0x22 { j += 1 }
            let kindLen = j - t
            i = j
            let isAdd = kindLen == 3 && bytes[t] == 0x61 && bytes[t + 1] == 0x64 && bytes[t + 2] == 0x64
            let isUpdate = kindLen == 6 && bytes[t] == 0x75 && bytes[t + 1] == 0x70 && bytes[t + 2] == 0x64
                && bytes[t + 3] == 0x61 && bytes[t + 4] == 0x74 && bytes[t + 5] == 0x65
            let isDelete = kindLen == 6 && bytes[t] == 0x64 && bytes[t + 1] == 0x65 && bytes[t + 2] == 0x6C
                && bytes[t + 3] == 0x65 && bytes[t + 4] == 0x74 && bytes[t + 5] == 0x65
            guard isAdd || isUpdate || isDelete else { continue }
            guard let start = find(isUpdate ? Self.unifiedDiffBytes : Self.contentFieldBytes, from: i) else { break }

            var b0: UInt8 = 0, b1: UInt8 = 0, b2: UInt8 = 0
            var headCount = 0
            var lineHasBytes = false
            var inHunk = false
            var k = start

            @inline(__always)
            func endLine() {
                defer { headCount = 0; lineHasBytes = false }
                if !isUpdate {
                    if isAdd { totalAdded += 1 } else { totalRemoved += 1 }
                    return
                }
                if headCount >= 2 && b0 == 0x40 && b1 == 0x40 { inHunk = true; return } // "@@"
                if !inHunk, headCount >= 3,
                   (b0 == 0x2B && b1 == 0x2B && b2 == 0x2B) || (b0 == 0x2D && b1 == 0x2D && b2 == 0x2D)
                { return }
                if headCount >= 1 {
                    if b0 == 0x2B { totalAdded += 1 } else if b0 == 0x2D { totalRemoved += 1 }
                }
            }

            while k < n {
                let b = bytes[k]
                if b == 0x22 { break }
                if b == 0x5C, k + 1 < n {
                    if bytes[k + 1] == 0x6E { // \n
                        endLine()
                    } else {
                        lineHasBytes = true
                        if headCount == 0 { b0 = 0; headCount = 1 }
                        else if headCount == 1 { b1 = 0; headCount = 2 }
                        else if headCount == 2 { b2 = 0; headCount = 3 }
                    }
                    k += 2
                    continue
                }
                lineHasBytes = true
                if headCount == 0 { b0 = b; headCount = 1 }
                else if headCount == 1 { b1 = b; headCount = 2 }
                else if headCount == 2 { b2 = b; headCount = 3 }
                k += 1
            }
            if lineHasBytes { endLine() }
            i = k
        }
        return (totalAdded, totalRemoved)
    }

    // MARK: Fast cursor encoding/decoding

    func encodeState() -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(160)
        out.append(0x7B)
        out.append(contentsOf: #""sawMeta":"#.utf8)
        JSONBytes.appendBool(sawMeta, to: &out)
        if let model {
            out.append(contentsOf: #","model":"#.utf8)
            JSONBytes.appendQuoted(model, to: &out)
        }
        if let forkInstant {
            out.append(contentsOf: #","forkInstant":"#.utf8)
            JSONBytes.appendDate(forkInstant, to: &out)
        }
        if let lastTotal {
            out.append(contentsOf: #","lastTotal":["#.utf8)
            appendIntArray(lastTotal, to: &out)
            out.append(0x5D)
        }
        if let lastTimestamp {
            out.append(contentsOf: #","lastTimestamp":"#.utf8)
            JSONBytes.appendDate(lastTimestamp, to: &out)
        }
        if let replayThrough {
            out.append(contentsOf: #","replayThrough":"#.utf8)
            JSONBytes.appendDate(replayThrough, to: &out)
        }
        if let replayTotal {
            out.append(contentsOf: #","replayTotal":["#.utf8)
            appendIntArray(replayTotal, to: &out)
            out.append(0x5D)
        }
        if let replaySeenTotal {
            out.append(contentsOf: #","replaySeenTotal":["#.utf8)
            appendIntArray(replaySeenTotal, to: &out)
            out.append(0x5D)
        }
        if let requestAt {
            out.append(contentsOf: #","requestAt":"#.utf8)
            JSONBytes.appendDate(requestAt, to: &out)
        }
        if let subagent {
            out.append(contentsOf: #","subagent":"#.utf8)
            JSONBytes.appendBool(subagent, to: &out)
        }
        out.append(0x7D)
        return out
    }

    private func appendIntArray(_ values: [Int64], to out: inout [UInt8]) {
        for (i, v) in values.enumerated() {
            if i > 0 { out.append(0x2C) }
            JSONBytes.appendInt64(v, to: &out)
        }
    }

    static func decodeState(_ bytes: UnsafeRawBufferPointer) -> CodexLogParser? {
        guard var scanner = JSONScanner(bytes) else { return nil }
        var parser = CodexLogParser()
        var valid = true

        func readOptDate(_ s: inout JSONScanner, into out: inout Date?) -> Bool {
            if s.peek() == 0x6E { out = nil; return s.scanNull() }
            if let p = s.peek(), p == 0x2D || (p >= 0x30 && p <= 0x39) {
                var v: Double = 0
                guard s.scanDouble(&v) else { return false }
                out = Date(timeIntervalSinceReferenceDate: v)
                return true
            }
            valid = false
            return s.skipValue(depth: 1)
        }

        func readOptIntArray(_ s: inout JSONScanner, into out: inout [Int64]?) -> Bool {
            if s.peek() == 0x6E { out = nil; return s.scanNull() }
            guard s.peek() == 0x5B else { valid = false; return s.skipValue(depth: 1) }
            var arr: [Int64] = []
            let aOk = s.scanArray(depth: 1) { _, elem in
                var v: Int64 = 0
                guard elem.readInt64Value(&v, depth: 2) else { return false }
                arr.append(v)
                return true
            }
            guard aOk else { return false }
            out = arr
            return true
        }

        let ok = scanner.scanObject(depth: 0) { key, s in
            if s.equals(key, ascii: "sawMeta") {
                var b = false
                guard s.peek() == 0x74 || s.peek() == 0x66 else { valid = false; return s.skipValue(depth: 1) }
                guard s.scanBool(&b) else { return false }
                parser.sawMeta = b
                return true
            }
            if s.equals(key, ascii: "model") {
                if s.peek() == 0x6E { parser.model = nil; return s.scanNull() }
                guard s.peek() == 0x22, let raw = s.scanString() else { valid = false; return s.skipValue(depth: 1) }
                parser.model = s.decodeString(raw)
                return true
            }
            if s.equals(key, ascii: "forkInstant") { return readOptDate(&s, into: &parser.forkInstant) }
            if s.equals(key, ascii: "lastTotal") { return readOptIntArray(&s, into: &parser.lastTotal) }
            if s.equals(key, ascii: "lastTimestamp") { return readOptDate(&s, into: &parser.lastTimestamp) }
            if s.equals(key, ascii: "replayThrough") { return readOptDate(&s, into: &parser.replayThrough) }
            if s.equals(key, ascii: "replayTotal") { return readOptIntArray(&s, into: &parser.replayTotal) }
            if s.equals(key, ascii: "replaySeenTotal") { return readOptIntArray(&s, into: &parser.replaySeenTotal) }
            if s.equals(key, ascii: "requestAt") { return readOptDate(&s, into: &parser.requestAt) }
            if s.equals(key, ascii: "subagent") {
                if s.peek() == 0x6E { parser.subagent = nil; return s.scanNull() }
                var b = false
                guard s.peek() == 0x74 || s.peek() == 0x66 else { valid = false; return s.skipValue(depth: 1) }
                guard s.scanBool(&b) else { return false }
                parser.subagent = b
                return true
            }
            return s.skipValue(depth: 1)
        }
        return ok && valid && scanner.isAtEndAfterWhitespace() ? parser : nil
    }

    // MARK: Byte-level helpers

    private static func contains(_ haystack: UnsafeRawBufferPointer, _ needle: [UInt8]) -> Bool {
        guard let base = haystack.baseAddress, haystack.count >= needle.count else { return false }
        return needle.withUnsafeBytes { memmem(base, haystack.count, $0.baseAddress!, needle.count) != nil }
    }

    private static func parseTimestampField(in buf: UnsafeRawBufferPointer) -> Date? {
        guard let base = buf.baseAddress, buf.count >= timestampFieldBytes.count + 20 else { return nil }
        guard let hit = timestampFieldBytes.withUnsafeBytes({ memmem(base, buf.count, $0.baseAddress!, $0.count) }) else { return nil }
        let start = base.distance(to: hit) + timestampFieldBytes.count
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var end = start
        while end < buf.count, bytes[end] != 0x22, end - start < 40 { end += 1 }
        guard end < buf.count, bytes[end] == 0x22 else { return nil }
        return parseISODateBytes(UnsafeBufferPointer(start: bytes + start, count: end - start), allowOffset: true)
    }

    private static func hasStringField(_ name: String, in buf: UnsafeRawBufferPointer) -> Bool {
        guard let base = buf.baseAddress else { return false }
        let key = Array("\"\(name)\":\"".utf8)
        guard buf.count >= key.count else { return false }
        return key.withUnsafeBytes { memmem(base, buf.count, $0.baseAddress!, key.count) != nil }
    }

    /// Finds the first `"name":"value"` in compact JSON and returns the unescaped value.
    static func stringField(_ name: String, in buf: UnsafeRawBufferPointer) -> String? {
        guard let base = buf.baseAddress else { return nil }
        let key = Array("\"\(name)\":\"".utf8)
        guard buf.count >= key.count else { return nil }
        guard let hit = key.withUnsafeBytes({ memmem(base, buf.count, $0.baseAddress!, key.count) }) else { return nil }
        let quoteStart = base.distance(to: hit) + key.count - 1
        var scanner = JSONScanner(base: base.assumingMemoryBound(to: UInt8.self), count: buf.count, pos: quoteStart)
        guard let raw = scanner.scanString() else { return nil }
        return scanner.decodeString(raw)
    }

    private static func hasActivityMarker(in head: UnsafeRawBufferPointer) -> Bool {
        for marker in activityMarkers {
            if contains(head, marker) { return true }
        }
        return false
    }

    private static let timestampFieldBytes = Array(#""timestamp":""#.utf8)
    private static let tokenCountMarker = Array(#""type":"token_count""#.utf8)
    private static let turnContextMarker = Array(#""type":"turn_context""#.utf8)
    private static let sessionMetaMarker = Array(#""type":"session_meta""#.utf8)
    private static let itemCompletedMarker = Array(#""type":"item_completed""#.utf8)
    private static let cmdExecMarker = Array(#""item":{"type":"CommandExecution""#.utf8)
    private static let webSearchItemMarker = Array(#""item":{"type":"WebSearch""#.utf8)
    private static let mcpItemMarker = Array(#""item":{"type":"McpToolCall""#.utf8)
    private static let compactionItemMarker = Array(#""item":{"type":"ContextCompaction""#.utf8)
    private static let userMessageItemMarker = Array(#""item":{"type":"UserMessage""#.utf8)
    private static let extensionItemMarker = Array(#""item":{"type":"Extension""#.utf8)
    private static let fileChangeItemMarker = Array(#""item":{"type":"FileChange""#.utf8)
    private static let webKindMarker = Array(#""kind":"web."#.utf8)
    private static let funcOutputMarker = Array(#""type":"function_call_output""#.utf8)
    private static let customOutputMarker = Array(#""type":"custom_tool_call_output""#.utf8)
    private static let taskStartedMarker = Array(#""type":"task_started""#.utf8)
    private static let userMessageMarker = Array(#""type":"user_message""#.utf8)
    private static let localShellMarker = Array(#""type":"local_shell_call""#.utf8)
    private static let webSearchCallMarker = Array(#""type":"web_search_call""#.utf8)
    private static let customToolCallMarker = Array(#""type":"custom_tool_call""#.utf8)
    private static let funcCallMarker = Array(#""type":"function_call""#.utf8)
    private static let execNameMarker = Array(#""name":"exec""#.utf8)
    private static let jsNameMarker = Array(#""name":"js""#.utf8)
    private static let promiseAllMarker = Array("Promise.all".utf8)
    private static let changesOpenBytes = Array(#""changes":{"#.utf8)
    private static let typeFieldBytes = Array(#""type":""#.utf8)
    private static let unifiedDiffBytes = Array(#""unified_diff":""#.utf8)
    private static let contentFieldBytes = Array(#""content":""#.utf8)

    private static let activityMarkers: [[UInt8]] = [
        Array(#""type":"token_usage_record""#.utf8),
        itemCompletedMarker,
        taskStartedMarker,
        Array(#""type":"task_complete""#.utf8),
        userMessageMarker,
        funcCallMarker,
        customToolCallMarker,
        funcOutputMarker,
        customOutputMarker,
        localShellMarker,
        webSearchCallMarker,
    ]
}

private extension JSONScanner {
    @inline(__always)
    mutating func readInt64Value(_ out: inout Int64, depth: Int) -> Bool {
        if let p = peek(), p == 0x2D || (p >= 0x30 && p <= 0x39) {
            switch scanExactInt64() {
            case let .exact(v):
                out = v
                return true
            case .notExact:
                return true
            case .syntaxError:
                return false
            }
        }
        return skipValue(depth: depth)
    }
}
