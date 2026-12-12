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

    private static let assistantMarker = Data(#""type":"assistant""#.utf8)

    public static func parse(line: UnsafeRawBufferPointer) -> Entry? {
        // Cheap filter first: only assistant lines carry usage.
        guard let base = line.baseAddress,
              assistantMarker.withUnsafeBytes({ memmem(base, line.count, $0.baseAddress!, $0.count) }) != nil
        else { return nil }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { return nil }
        return entry(obj)
    }

    static func entry(_ obj: [String: Any]) -> Entry? {
        guard obj["type"] as? String == "assistant",
              let message = obj["message"] as? [String: Any],
              let id = message["id"] as? String,
              let usage = message["usage"] as? [String: Any],
              let ts = (obj["timestamp"] as? String).flatMap(parseISODate)
        else { return nil }

        let model = message["model"] as? String ?? "unknown"
        // Placeholder responses Claude Code synthesizes locally (errors, interrupts).
        guard model != "<synthetic>" else { return nil }

        let tokens = tokens(from: usage)
        var advisors: [AdvisorUsage] = []
        if let iterations = usage["iterations"] as? [[String: Any]] {
            for (index, item) in iterations.enumerated() where item["type"] as? String == "advisor_message" {
                let advisorModel = item["model"] as? String ?? "unknown"
                guard advisorModel != "<synthetic>" else { continue }
                let advisorTokens = self.tokens(from: item)
                guard !advisorTokens.isZero else { continue }
                advisors.append(AdvisorUsage(position: index, model: advisorModel, tokens: advisorTokens))
            }
        }
        return Entry(
            messageID: id,
            record: UsageRecord(timestamp: ts, model: model, tokens: tokens),
            advisors: advisors)
    }

    private static func tokens(from usage: [String: Any]) -> TokenCounts {
        func int(_ key: String, in dict: [String: Any]) -> Int64 {
            max((dict[key] as? NSNumber)?.int64Value ?? 0, 0)
        }
        let totalWrite = int("cache_creation_input_tokens", in: usage)
        let creation = usage["cache_creation"] as? [String: Any]
        let write1h = min(creation.map { int("ephemeral_1h_input_tokens", in: $0) } ?? 0, totalWrite)
        return TokenCounts(
            input: int("input_tokens", in: usage),
            output: int("output_tokens", in: usage),
            cacheWrite: totalWrite - write1h,
            cacheWrite1h: write1h,
            cacheRead: int("cache_read_input_tokens", in: usage))
    }

    /// Finds the first `"name":"value"` in compact JSON and returns the unescaped value.
    static func stringField(_ name: String, in data: Data) -> String? {
        let key = Data("\"\(name)\":\"".utf8)
        guard let r = data.range(of: key) else { return nil }
        var i = r.upperBound
        var escaped = false
        while i < data.endIndex {
            let b = data[i]
            if escaped { escaped = false } else if b == 0x5C { escaped = true } else if b == 0x22 { break }
            i += 1
        }
        guard i < data.endIndex else { return nil }
        let raw = Data([0x22]) + data[r.upperBound..<i] + Data([0x22])
        return (try? JSONSerialization.jsonObject(with: raw, options: .fragmentsAllowed)) as? String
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

        private static let userMarker = Data(#""type":"user""#.utf8)
        private static let compactMarker = Data(#""compact_boundary""#.utf8)
        private static let toolResultMarker = Data(#""type":"tool_result""#.utf8)
        private static let patchMarker = Data(#""structuredPatch""#.utf8)
        private static let createMarker = Data(#""type":"create""#.utf8)
        private static let sidechainMarker = Data(#""isSidechain":true"#.utf8)

        public mutating func consume(line: UnsafeRawBufferPointer) -> [Event] {
            guard let base = line.baseAddress else { return [] }
            func has(_ marker: Data) -> Bool {
                marker.withUnsafeBytes { memmem(base, line.count, $0.baseAddress!, $0.count) } != nil
            }
            if has(ClaudeLogParser.assistantMarker) {
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      obj["type"] as? String == "assistant"
                else { return [] }
                return assistant(obj)
            }
            if has(Self.userMarker) {
                if has(Self.toolResultMarker), !has(Self.patchMarker), !has(Self.createMarker) {
                    // A tool result that isn't an edit: only its time matters, and its output can be
                    // large. The first `"timestamp"` is the line's own (results come after it).
                    guard let at = ClaudeLogParser.stringField("timestamp", in: Data(line)).flatMap(parseISODate) else { return [] }
                    if subagentFile || !has(Self.sidechainMarker) {
                        lastUser = at
                        lastUserWasPrompt = false
                    }
                    return []
                }
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      obj["type"] as? String == "user"
                else { return [] }
                return user(obj)
            }
            if has(Self.compactMarker) {
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      obj["type"] as? String == "system", obj["subtype"] as? String == "compact_boundary",
                      let id = obj["uuid"] as? String,
                      let at = (obj["timestamp"] as? String).flatMap(parseISODate)
                else { return [] }
                let meta = obj["compactMetadata"] as? [String: Any] ?? [:]
                let pre = (meta["preTokens"] as? NSNumber)?.int64Value ?? 0
                let post = (meta["postTokens"] as? NSNumber)?.int64Value ?? pre
                return [.compaction(id: id, at: at, model: model ?? "unknown", droppedTokens: max(pre - post, 0))]
            }
            return []
        }

        private func timed(_ obj: [String: Any]) -> Bool {
            subagentFile || obj["isSidechain"] as? Bool != true
        }

        private mutating func assistant(_ obj: [String: Any]) -> [Event] {
            guard let entry = ClaudeLogParser.entry(obj) else { return [] }
            let at = entry.record.timestamp
            let message = obj["message"] as? [String: Any]
            let blocks = (message?["content"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "tool_use" }
            let tools: [ToolUse] = blocks.compactMap { block in
                guard let id = block["id"] as? String else { return nil }
                return ToolUse(id: id, name: ToolName.normalize(block["name"] as? String ?? ""))
            }
            var request: Date?
            var stepStart: Date?
            if timed(obj) {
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
            if obj["isSidechain"] as? Bool != true, let p = unanswered {
                events.append(.prompt(id: p.id, at: p.at, model: name))
                unanswered = nil
            }
            events.append(.message(Message(entry: entry, tools: tools, at: at, request: request, stepStart: stepStart)))
            return events
        }

        private mutating func user(_ obj: [String: Any]) -> [Event] {
            guard let at = (obj["timestamp"] as? String).flatMap(parseISODate) else { return [] }
            // Injected context (skill bodies, caveats) arrives with the prompt; it starts nothing.
            if obj["isMeta"] as? Bool == true || obj["isCompactSummary"] as? Bool == true { return [] }
            let content = (obj["message"] as? [String: Any])?["content"]
            let blocks = content as? [[String: Any]] ?? []
            let result = blocks.first { $0["type"] as? String == "tool_result" }

            if timed(obj), result != nil {
                lastUser = at
                lastUserWasPrompt = false
            }
            if let result {
                guard let id = result["tool_use_id"] as? String else { return [] }
                let by = pendingEdits?.removeValue(forKey: id) ?? model ?? "unknown"
                if pendingEdits?.isEmpty == true { pendingEdits = nil }
                guard result["is_error"] as? Bool != true, let edit = obj["toolUseResult"] as? [String: Any] else { return [] }
                if let hunks = edit["structuredPatch"] as? [[String: Any]], !hunks.isEmpty {
                    let (added, removed) = LineCount.hunks(hunks)
                    return [.edit(id: id, at: at, model: by, added: added, removed: removed)]
                }
                if edit["type"] as? String == "create", let text = edit["content"] as? String {
                    return [.edit(id: id, at: at, model: by, added: LineCount.lines(in: text), removed: 0)]
                }
                return []
            }

            guard obj["isSidechain"] as? Bool != true, let id = obj["uuid"] as? String else { return [] }
            if let origin = obj["origin"] as? [String: Any] {
                guard origin["kind"] as? String == "human" else { return [] }
            } else {
                let text = content as? String
                    ?? blocks.first { $0["type"] as? String == "text" }?["text"] as? String ?? ""
                if Self.notTyped.contains(where: text.hasPrefix) { return [] }
            }
            if timed(obj) {
                lastUser = at
                lastUserWasPrompt = true
            }
            unanswered = Prompt(id: id, at: at)
            return []
        }

        /// User lines older Claude Code versions write without an `origin` that nobody typed.
        private static let notTyped = ["<task-notification>", "<local-command", "[Request interrupted", "<system-reminder>"]
    }
}
