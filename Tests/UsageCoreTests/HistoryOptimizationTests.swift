import Foundation
import SQLite3
@testable import UsageCore
import Testing

// MARK: Reference Foundation parser for differential testing

/// Independent Foundation `JSONSerialization` reference implementation matching the original
/// `ClaudeLogParser` semantics, used to verify 100% behavioral equivalence of the streaming parser.
private enum ReferenceClaudeParser {
    static func parseEntry(_ data: Data) -> ClaudeLogParser.Entry? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["type"] as? String == "assistant",
              let message = obj["message"] as? [String: Any],
              let id = message["id"] as? String,
              let usage = message["usage"] as? [String: Any],
              let ts = (obj["timestamp"] as? String).flatMap(parseISODate)
        else { return nil }

        let model = message["model"] as? String ?? "unknown"
        guard model != "<synthetic>" else { return nil }

        let tokens = tokens(from: usage)
        var advisors: [ClaudeLogParser.AdvisorUsage] = []
        if let iterations = usage["iterations"] as? [[String: Any]] {
            for (index, item) in iterations.enumerated() where item["type"] as? String == "advisor_message" {
                let advisorModel = item["model"] as? String ?? "unknown"
                guard advisorModel != "<synthetic>" else { continue }
                let advisorTokens = self.tokens(from: item)
                guard !advisorTokens.isZero else { continue }
                advisors.append(.init(position: index, model: advisorModel, tokens: advisorTokens))
            }
        }
        return ClaudeLogParser.Entry(
            messageID: id,
            record: UsageRecord(timestamp: ts, model: model, tokens: tokens),
            advisors: advisors)
    }

    private static func jsonNumberInt64(_ raw: Any?) -> Int64? {
        guard let num = raw as? NSNumber else { return nil }
        // Exclude CFBoolean (JSON true/false).
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
        return num.int64Value
    }

    private static func jsonBool(_ raw: Any?) -> Bool? {
        guard let num = raw as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else { return nil }
        return num.boolValue
    }

    private static func tokens(from usage: [String: Any]) -> TokenCounts {
        func int(_ key: String, in dict: [String: Any]) -> Int64 {
            max(jsonNumberInt64(dict[key]) ?? 0, 0)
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

    struct Session {
        var lastUser: Date?
        var lastUserWasPrompt = false
        var lastAssistant: Date?
        var current: String?
        var currentRequest: Date?
        var currentStepStart: Date?
        var subagentFile = false
        var model: String?
        var unanswered: (id: String, at: Date)?
        var pendingEdits: [String: String] = [:]

        private static let notTyped = ["<task-notification>", "<local-command", "[Request interrupted", "<system-reminder>"]

        mutating func consume(_ data: Data) -> [ClaudeLogParser.Event] {
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String
            else { return [] }

            if type == "assistant" {
                guard let entry = ReferenceClaudeParser.parseEntry(data) else { return [] }
                let at = entry.record.timestamp
                let message = obj["message"] as? [String: Any]
                let blocks = (message?["content"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "tool_use" }
                let tools: [ClaudeLogParser.ToolUse] = blocks.compactMap { block in
                    guard let id = block["id"] as? String else { return nil }
                    return ClaudeLogParser.ToolUse(id: id, name: ToolName.normalize(block["name"] as? String ?? ""))
                }
                let isSidechain = ReferenceClaudeParser.jsonBool(obj["isSidechain"]) == true
                var request: Date?
                var stepStart: Date?
                if subagentFile || !isSidechain {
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
                for t in tools where ToolCategory(tool: t.name) == .edit {
                    if pendingEdits.count >= 256 { pendingEdits.removeAll() }
                    pendingEdits[t.id] = name
                }
                var events: [ClaudeLogParser.Event] = []
                if !isSidechain, let p = unanswered {
                    events.append(.prompt(id: p.id, at: p.at, model: name))
                    unanswered = nil
                }
                events.append(.message(.init(entry: entry, tools: tools, at: at, request: request, stepStart: stepStart)))
                return events
            }

            if type == "user" {
                guard let at = (obj["timestamp"] as? String).flatMap(parseISODate) else { return [] }
                if ReferenceClaudeParser.jsonBool(obj["isMeta"]) == true
                    || ReferenceClaudeParser.jsonBool(obj["isCompactSummary"]) == true
                { return [] }
                let isSidechain = ReferenceClaudeParser.jsonBool(obj["isSidechain"]) == true
                let timed = subagentFile || !isSidechain
                let content = (obj["message"] as? [String: Any])?["content"]
                let blocks = content as? [[String: Any]] ?? []
                let result = blocks.first { $0["type"] as? String == "tool_result" }
                if timed, result != nil {
                    lastUser = at
                    lastUserWasPrompt = false
                }
                if let result {
                    guard let id = result["tool_use_id"] as? String else { return [] }
                    let by = pendingEdits.removeValue(forKey: id) ?? model ?? "unknown"
                    guard ReferenceClaudeParser.jsonBool(result["is_error"]) != true,
                          let edit = obj["toolUseResult"] as? [String: Any]
                    else { return [] }
                    if let hunks = edit["structuredPatch"] as? [[String: Any]], !hunks.isEmpty {
                        let (added, removed) = LineCount.hunks(hunks)
                        return [.edit(id: id, at: at, model: by, added: added, removed: removed)]
                    }
                    if edit["type"] as? String == "create", let text = edit["content"] as? String {
                        return [.edit(id: id, at: at, model: by, added: LineCount.lines(in: text), removed: 0)]
                    }
                    return []
                }
                guard !isSidechain, let id = obj["uuid"] as? String else { return [] }
                if let origin = obj["origin"] as? [String: Any] {
                    guard origin["kind"] as? String == "human" else { return [] }
                } else {
                    let text = content as? String
                        ?? blocks.first { $0["type"] as? String == "text" }?["text"] as? String ?? ""
                    if Self.notTyped.contains(where: text.hasPrefix) { return [] }
                }
                if timed {
                    lastUser = at
                    lastUserWasPrompt = true
                }
                unanswered = (id, at)
                return []
            }

            if type == "system", obj["subtype"] as? String == "compact_boundary",
               let id = obj["uuid"] as? String,
               let at = (obj["timestamp"] as? String).flatMap(parseISODate)
            {
                let meta = obj["compactMetadata"] as? [String: Any] ?? [:]
                let pre = ReferenceClaudeParser.jsonNumberInt64(meta["preTokens"]) ?? 0
                let post = ReferenceClaudeParser.jsonNumberInt64(meta["postTokens"]) ?? pre
                return [.compaction(id: id, at: at, model: model ?? "unknown", droppedTokens: max(pre - post, 0))]
            }

            return []
        }
    }
}

// MARK: Differential JSON parser tests

@Test func streamingParserMatchesFoundationOnComplexAndEdgeCases() {
    let hugeThinking = String(repeating: "thought with \\\"quotes\\\" and \\n newlines ", count: 500)
    let lines: [String] = [
        // Reordered keys: type at the very end, usage before id
        #"{"message":{"usage":{"cache_creation":{"ephemeral_1h_input_tokens":75},"cache_creation_input_tokens":100,"output_tokens":40,"input_tokens":10,"cache_read_input_tokens":200},"model":"claude-opus-4-6","id":"m-reorder"},"timestamp":"2026-09-25T10:00:00.123Z","type":"assistant"}"#,
        // Non-compact JSON with spaces and tabs
        "{ \"type\" : \"assistant\" , \"timestamp\" : \"2026-09-25T10:00:05+02:00\" , \"message\" : { \"id\" : \"m-spaced\" , \"model\" : \"claude-sonnet-4-6\" , \"usage\" : { \"input_tokens\" : 12.0 , \"output_tokens\" : 34.9 , \"cache_creation_input_tokens\" : 1e2 , \"cache_read_input_tokens\" : -50 } , \"content\" : [ { \"type\" : \"tool_use\" , \"id\" : \"tu-1\" , \"name\" : \"Edit\" , \"input\" : { \"big\" : [ 1 , 2 , true , null ] } } ] } }",
        // Escaped strings, Unicode escapes, UTF-16 surrogate pairs (🚀 = \uD83D\uDE80)
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:10Z","message":{"id":"id-\"esc\"-\\-\/-\b\f\n\r\t-\u0041-\uD83D\uDE80","model":"claude-\u006fpus-4","content":[{"type":"thinking","thinking":"\#(hugeThinking)","signature":"sig-abc"},{"type":"tool_use","id":"tool-\uD83D\uDE80","name":"mcp__srv__fn","input":{"nested":{"a":"b"}}}],"usage":{"input_tokens":5,"output_tokens":15,"cache_creation_input_tokens":20,"cache_creation":{"ephemeral_1h_input_tokens":999}}}}"#,
        // Advisor iterations with mixed types, synthetic, zero-token, and 1h cache
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:20Z","message":{"id":"m-adv","model":"claude-sonnet-4-6","usage":{"input_tokens":10,"output_tokens":20,"iterations":[{"type":"message","model":"claude-sonnet-4-6","input_tokens":10},{"type":"advisor_message","model":"<synthetic>","input_tokens":50},{"type":"advisor_message","model":"claude-opus-4-6","input_tokens":0,"output_tokens":0},{"type":"advisor_message","model":"claude-opus-4-6","input_tokens":300,"output_tokens":100,"cache_creation_input_tokens":200,"cache_creation":{"ephemeral_1h_input_tokens":150},"cache_read_input_tokens":400},{"type":"advisor_message","output_tokens":5}]}}}"#,
        // Iterations array containing a non-object (Swift `as? [[String: Any]]` fails -> no advisors)
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:25Z","message":{"id":"m-bad-iter","model":"claude-sonnet-4-6","usage":{"input_tokens":10,"output_tokens":20,"iterations":[{"type":"advisor_message","model":"claude-opus-4-6","input_tokens":50},null]}}}"#,
        // Missing model defaults to "unknown"; synthetic rejected
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:30Z","message":{"id":"m-nomodel","usage":{"input_tokens":1}}}"#,
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:31Z","message":{"id":"m-syn","model":"<synthetic>","usage":{"input_tokens":1}}}"#,
        // Booleans in number slots are NOT numbers
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:32Z","message":{"id":"m-bool","model":"claude-test","usage":{"input_tokens":true,"output_tokens":false,"cache_read_input_tokens":42}}}"#,
        // Huge integers and Int64 bounds
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:33Z","message":{"id":"m-big","model":"claude-test","usage":{"input_tokens":9223372036854775807,"output_tokens":-9223372036854775808,"cache_read_input_tokens":1e6}}}"#,
        // Content array containing a non-object (Swift `as? [[String: Any]]` fails -> empty tools)
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:34Z","message":{"id":"m-bad-content","model":"claude-test","content":[{"type":"tool_use","id":"t1","name":"Read"},"not-an-object"],"usage":{"input_tokens":1}}}"#,
        // Tool use with missing name normalizes to "Other"
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:35Z","message":{"id":"m-noname","model":"claude-test","content":[{"type":"tool_use","id":"t2"},{"type":"tool_use","name":"Read"}],"usage":{"input_tokens":1}}}"#,
    ]

    for line in lines {
        let data = Data(line.utf8)
        let fast = data.withUnsafeBytes { ClaudeLogParser.parse(line: $0) }
        let ref = ReferenceClaudeParser.parseEntry(data)
        #expect(fast == ref, "Mismatch on line: \(line)")
    }
}

@Test func streamingParserUsesLastKeyWinsOnDuplicateKeys() throws {
    let dupLine = #"{"type":"user","type":"assistant","timestamp":"bad","timestamp":"2026-09-25T10:00:15Z","message":{"id":"old","id":"new","model":"claude-opus","model":null,"usage":{"input_tokens":999,"input_tokens":7,"output_tokens":3,"output_tokens":"bad","cache_creation":{"ephemeral_1h_input_tokens":50},"cache_creation":{"ephemeral_5m_input_tokens":10},"cache_creation_input_tokens":60}}}"#
    let entry = try #require(Data(dupLine.utf8).withUnsafeBytes { ClaudeLogParser.parse(line: $0) })
    #expect(entry.messageID == "new")
    #expect(entry.record.model == "unknown")
    #expect(entry.record.timestamp == parseISODate("2026-09-25T10:00:15Z"))
    #expect(entry.record.tokens == TokenCounts(input: 7, output: 0, cacheWrite: 60, cacheWrite1h: 0, cacheRead: 0))

    // Overwriting type:"assistant" with type:"user" rejects assistant entry
    let overwrittenType = #"{"type":"assistant","type":"user","timestamp":"2026-09-25T10:00:15Z","message":{"id":"m","usage":{"input_tokens":1}}}"#
    #expect(Data(overwrittenType.utf8).withUnsafeBytes { ClaudeLogParser.parse(line: $0) } == nil)
}

@Test func differentialFuzzStreamingParserAgainstFoundation() {
    // Deterministic PRNG for reproducible fuzzing of key orders, spacing, numbers, escapes, and payloads.
    struct RNG {
        var state: UInt64 = 0x9E3779B97F4A7C15
        mutating func next() -> UInt64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return state
        }
        mutating func int(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
        mutating func bool() -> Bool { (next() & 1) == 1 }
        mutating func shuffled<T>(_ array: [T]) -> [T] {
            var a = array
            for i in stride(from: a.count - 1, through: 1, by: -1) {
                a.swapAt(i, int(i + 1))
            }
            return a
        }
    }

    var rng = RNG()
    var fastSession = ClaudeLogParser.Session()
    var refSession = ReferenceClaudeParser.Session()

    let models = ["claude-opus-4-6", "claude-sonnet-4-6", "claude-haiku-4-5-20251001", "anthropic/Claude-Opus-4", "<synthetic>"]
    let tools = ["Bash", "Edit", "Write", "Read", "mcp__alpha__beta", ""]
    let offsets = ["Z", ".123Z", "+00:00", "-08:00", "+05:30"]

    for step in 0..<120 {
        let sep = rng.bool() ? "" : " "
        let sec = String(format: "%02d", step % 60)
        let min = String(format: "%02d", (step / 60) % 60)
        let ts = "2026-09-25T10:\(min):\(sec)\(offsets[rng.int(offsets.count)])"

        let line: String
        let kind = rng.int(10)
        if kind < 5 {
            // Assistant line with random key order, random usage, random advisors, random tools
            let input = rng.int(5000) - 50
            let output = rng.int(2000)
            let cw = rng.int(1000)
            let cw1h = rng.int(1200)
            let cr = rng.int(10_000)
            let model = models[rng.int(models.count)]
            var usageFields = [
                #""input_tokens":\#(sep)\#(input)"#,
                #""output_tokens":\#(sep)\#(output)"#,
                #""cache_creation_input_tokens":\#(sep)\#(cw)"#,
                #""cache_read_input_tokens":\#(sep)\#(cr)"#,
            ]
            if rng.bool() {
                usageFields.append(#""cache_creation":\#(sep){"ephemeral_1h_input_tokens":\#(sep)\#(cw1h)}"#)
            }
            if rng.bool() {
                let adv = #"{"type":"advisor_message","model":"claude-opus-4-6","input_tokens":\#(rng.int(500)),"output_tokens":\#(rng.int(200))}"#
                usageFields.append(#""iterations":\#(sep)[{"type":"message","input_tokens":1},\#(adv)]"#)
            }
            let usageJSON = "{\(rng.shuffled(usageFields).joined(separator: ",\(sep)"))}"

            var contentBlocks: [String] = []
            if rng.bool() {
                contentBlocks.append(#"{"type":"thinking","thinking":"escaped \"quote\" \\ slash \uD83D\uDE80"}"#)
            }
            for t in 0..<rng.int(3) {
                let tname = tools[rng.int(tools.count)]
                contentBlocks.append(#"{"type":"tool_use","id":"t-\#(step)-\#(t)","name":"\#(tname)","input":{"k":[1,2,3]}}"#)
            }
            let msgFields = rng.shuffled([
                #""id":\#(sep)"msg-\#(step / 2)""#,
                #""model":\#(sep)"\#(model)""#,
                #""usage":\#(sep)\#(usageJSON)"#,
                #""content":\#(sep)[\#(contentBlocks.joined(separator: ","))]"#,
            ])
            var topFields = [
                #""type":\#(sep)"assistant""#,
                #""timestamp":\#(sep)"\#(ts)""#,
                #""message":\#(sep){\#(msgFields.joined(separator: ",\(sep)"))}"#,
            ]
            if rng.bool() { topFields.append(#""isSidechain":\#(sep)\#(rng.bool() ? "true" : "false")"#) }
            line = "{\(rng.shuffled(topFields).joined(separator: ",\(sep)"))}"
        } else if kind < 8 {
            // User prompt or edit result
            if rng.bool() {
                let isHuman = rng.bool()
                let topFields = rng.shuffled([
                    #""type":\#(sep)"user""#,
                    #""uuid":\#(sep)"u-\#(step)""#,
                    #""timestamp":\#(sep)"\#(ts)""#,
                    #""origin":\#(sep){"kind":"\#(isHuman ? "human" : "task-notification")"}"#,
                    #""message":\#(sep){"content":"prompt \#(step) with \"quotes\""}"#,
                ])
                line = "{\(topFields.joined(separator: ",\(sep)"))}"
            } else {
                let isCreate = rng.bool()
                let resultObj = isCreate
                    ? #"{"type":"create","content":"a\nb\nc\n"}"#
                    : #"{"structuredPatch":[{"lines":["+1","+2","-3"," ctx"]}]}"#
                let topFields = rng.shuffled([
                    #""type":\#(sep)"user""#,
                    #""timestamp":\#(sep)"\#(ts)""#,
                    #""message":\#(sep){"content":[{"type":"tool_result","tool_use_id":"t-\#(max(0, step - 1))-0","is_error":\#(rng.bool() ? "true" : "false")}]}"#,
                    #""toolUseResult":\#(sep)\#(resultObj)"#,
                ])
                line = "{\(topFields.joined(separator: ",\(sep)"))}"
            }
        } else {
            // Compaction boundary
            let pre = rng.int(200_000)
            let post = rng.int(100_000)
            let topFields = rng.shuffled([
                #""type":\#(sep)"system""#,
                #""subtype":\#(sep)"compact_boundary""#,
                #""uuid":\#(sep)"c-\#(step)""#,
                #""timestamp":\#(sep)"\#(ts)""#,
                #""compactMetadata":\#(sep){"preTokens":\#(pre),"postTokens":\#(post)}"#,
            ])
            line = "{\(topFields.joined(separator: ",\(sep)"))}"
        }

        let data = Data(line.utf8)
        let fastEntry = data.withUnsafeBytes { ClaudeLogParser.parse(line: $0) }
        let refEntry = ReferenceClaudeParser.parseEntry(data)
        #expect(fastEntry == refEntry, "parse() mismatch at step \(step): \(line)")

        let fastEvents = data.withUnsafeBytes { fastSession.consume(line: $0) }
        let refEvents = refSession.consume(data)
        #expect(fastEvents == refEvents, "consume() mismatch at step \(step): \(line)")
    }
}

@Test func streamingSessionMatchesFoundationAcrossFullTranscript() {
    let lines: [String] = [
        // Human prompt (string content)
        #"{"type":"user","uuid":"u1","timestamp":"2026-09-25T10:00:00Z","origin":{"kind":"human"},"message":{"role":"user","content":"Fix the parser"}}"#,
        // Prompt with escaped notTyped prefix and no origin -> skipped
        #"{"type":"user","uuid":"u-skip1","timestamp":"2026-09-25T10:00:01Z","message":{"role":"user","content":"\u003ctask-notification\u003edone"}}"#,
        // Prompt with array content whose first text block is notTyped -> skipped
        #"{"type":"user","uuid":"u-skip2","timestamp":"2026-09-25T10:00:02Z","message":{"role":"user","content":[{"type":"image"},{"type":"text","text":"<system-reminder>hi"},{"type":"text","text":"real"}]}}"#,
        // Prompt with array content whose first text block has no text field -> accepted!
        #"{"type":"user","uuid":"u2","timestamp":"2026-09-25T10:00:03Z","message":{"role":"user","content":[{"type":"text"},{"type":"text","text":"<system-reminder>ignored"}]}}"#,
        // Assistant calling Edit and Write
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:10Z","message":{"id":"m1","model":"claude-opus-4-6","content":[{"type":"tool_use","id":"e1","name":"Edit","input":{"huge":"payload"}},{"type":"tool_use","id":"w1","name":"Write","input":{}},{"type":"tool_use","id":"e2","name":"Edit","input":{}}],"usage":{"input_tokens":100,"output_tokens":250}}}"#,
        // StructuredPatch edit with escaped '+' and '-' and multiple hunks, toolUseResult before message
        #"{"toolUseResult":{"structuredPatch":[{"lines":["\u002badded1","\u002dremoved1"," context"]},{"lines":["+added2","-removed2","-removed3"]}]},"type":"user","timestamp":"2026-09-25T10:00:12Z","message":{"content":[{"type":"tool_result","tool_use_id":"e1","content":"ok"}]}}"#,
        // Create edit with \n, \u000a, \\n, surrogate pair, and content before type:"create", plus empty structuredPatch
        #"{"type":"user","timestamp":"2026-09-25T10:00:14Z","message":{"content":[{"type":"tool_result","tool_use_id":"w1","content":"created"}]},"toolUseResult":{"structuredPatch":[],"content":"line1\nline2\\nstill2\u000aline3\uD83D\uDE80","type":"create"}}"#,
        // Create edit ending with \u000A (trailing newline)
        #"{"type":"user","timestamp":"2026-09-25T10:00:15Z","message":{"content":[{"type":"tool_result","tool_use_id":"w2","content":"created"}]},"toolUseResult":{"type":"create","content":"a\nb\u000A"}}"#,
        // Create edit with empty content -> 0 lines
        #"{"type":"user","timestamp":"2026-09-25T10:00:16Z","message":{"content":[{"type":"tool_result","tool_use_id":"w3","content":"created"}]},"toolUseResult":{"type":"create","content":""}}"#,
        // Errored edit tool_result -> no edit event
        #"{"type":"user","timestamp":"2026-09-25T10:00:17Z","message":{"content":[{"type":"tool_result","tool_use_id":"e2","is_error":true,"content":"failed"}]},"toolUseResult":{"structuredPatch":[{"lines":["+should-not-count"]}]}}"#,
        // Non-edit tool_result (hits fast raw timestamp path!)
        #"{"type":"user","timestamp":"2026-09-25T10:00:20Z","message":{"content":[{"type":"tool_result","tool_use_id":"r1","content":"very large output without patch or create"}]}}"#,
        // Sidechain assistant (should not consume unanswered prompt or touch timing)
        #"{"type":"user","uuid":"u3","timestamp":"2026-09-25T10:00:25Z","origin":{"kind":"human"},"message":{"content":"Next question"}}"#,
        #"{"type":"assistant","isSidechain":true,"timestamp":"2026-09-25T10:00:26Z","message":{"id":"m-side","model":"claude-haiku-4-5","usage":{"input_tokens":5,"output_tokens":5}}}"#,
        // Non-compact spaced assistant answering u3
        "{ \"type\" : \"assistant\" , \"timestamp\" : \"2026-09-25T10:00:30Z\" , \"message\" : { \"id\" : \"m2\" , \"model\" : \"claude-sonnet-4-6\" , \"usage\" : { \"input_tokens\" : 50 , \"output_tokens\" : 60 } } }",
        // Compaction boundary (with postTokens)
        #"{"type":"system","subtype":"compact_boundary","uuid":"c1","timestamp":"2026-09-25T10:00:40Z","compactMetadata":{"preTokens":120000,"postTokens":15000}}"#,
        // Compaction boundary (missing postTokens -> 0 dropped)
        #"{"type":"system","subtype":"compact_boundary","uuid":"c2","timestamp":"2026-09-25T10:00:41Z","compactMetadata":{"preTokens":80000}}"#,
        // Non-compact spaced compaction boundary
        "{ \"type\" : \"system\" , \"subtype\" : \"compact_boundary\" , \"uuid\" : \"c3\" , \"timestamp\" : \"2026-09-25T10:00:42Z\" , \"compactMetadata\" : { \"preTokens\" : 50000 , \"postTokens\" : 10000 } }",
        // Progress line containing "assistant" in nested payload -> ignored
        #"{"type":"progress","timestamp":"2026-09-25T10:00:45Z","data":{"role":"assistant","text":"hello: world"}}"#,
        // User line quoting "type":"assistant" in prompt text
        #"{"type":"user","uuid":"u4","timestamp":"2026-09-25T10:00:50Z","origin":{"kind":"human"},"message":{"content":"look at {\"type\":\"assistant\"}"}}"#,
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:55Z","message":{"id":"m3","model":"claude-sonnet-4-6","usage":{"input_tokens":10,"output_tokens":10}}}"#,
    ]

    var fastSession = ClaudeLogParser.Session()
    var refSession = ReferenceClaudeParser.Session()
    for (idx, line) in lines.enumerated() {
        let data = Data(line.utf8)
        let fastEvents = data.withUnsafeBytes { fastSession.consume(line: $0) }
        let refEvents = refSession.consume(data)
        #expect(fastEvents == refEvents, "Event mismatch at line \(idx): \(line)")
    }
}

@Test func streamingParserRejectsMalformedAndAdversarialJSON() {
    let deepOpen = String(repeating: "[", count: 600)
    let deepClose = String(repeating: "]", count: 600)
    let badLines: [String] = [
        "",
        "{",
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:00Z","message":{"id":"m","usage":{"input_tokens":1}}"#, // truncated
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:00Z","message":{"id":"m","usage":{"input_tokens":1},}}"#, // trailing comma
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:00Z","message":{"id":"m","usage":{"input_tokens":01}}}"#, // leading zero
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:00Z","message":{"id":"m","usage":{"input_tokens":1.}}}"#, // trailing dot
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:00Z","message":{"id":"m","usage":{"input_tokens":1e}}}"#, // missing exp digits
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:00Z","message":{"id":"m","usage":{"input_tokens":1e400}}}"#, // double overflow
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:00Z","message":{"id":"m\x20","usage":{"input_tokens":1}}}"#, // invalid escape
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:00Z","message":{"id":"m\uD83D","usage":{"input_tokens":1}}}"#, // unpaired high surrogate
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:00Z","message":{"id":"m\uDE80","usage":{"input_tokens":1}}}"#, // unpaired low surrogate
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:00Z","message":{"id":"m\uD83D\u0041","usage":{"input_tokens":1}}}"#, // bad surrogate pair
        "{\"type\":\"assistant\",\"timestamp\":\"2026-09-25T10:00:00Z\",\"message\":{\"id\":\"m\n\",\"usage\":{\"input_tokens\":1}}}", // unescaped control char
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:00Z","message":{"id":"m","usage":{"input_tokens":1}}} trailing"#, // trailing garbage
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:00Z","message":{"id":"m","usage":{"input_tokens":1},"extra":"# + deepOpen + deepClose + "}}", // depth > 512
    ]

    var session = ClaudeLogParser.Session()
    for bad in badLines {
        let data = Data(bad.utf8)
        #expect(data.withUnsafeBytes { ClaudeLogParser.parse(line: $0) } == nil, "Should reject: \(bad.prefix(80))")
        #expect(data.withUnsafeBytes { session.consume(line: $0) }.isEmpty, "Session should reject: \(bad.prefix(80))")
    }

    // Invalid raw UTF-8 byte (0xFF) inside a JSON string
    var badUTF8 = Data(#"{"type":"assistant","timestamp":"2026-09-25T10:00:00Z","message":{"id":""#.utf8)
    badUTF8.append(0xFF)
    badUTF8.append(Data(#"","usage":{"input_tokens":1}}}"#.utf8))
    #expect(badUTF8.withUnsafeBytes { ClaudeLogParser.parse(line: $0) } == nil)
}

@Test func stringFieldHandlesEscapesUnicodeAndInvalidInputs() {
    #expect(ClaudeLogParser.stringField("a", in: Data(#"{"a":"hello\n\"world\"\\\u0041\uD83D\uDE80"}"#.utf8)) == "hello\n\"world\"\\A🚀")
    #expect(ClaudeLogParser.stringField("missing", in: Data(#"{"a":"b"}"#.utf8)) == nil)
    #expect(ClaudeLogParser.stringField("a", in: Data(#"{"a":"unterminated"#.utf8)) == nil)
    #expect(ClaudeLogParser.stringField("a", in: Data(#"{"a":"\uD83D"}"#.utf8)) == nil)
}

// MARK: ISO-8601 timestamp parsing

@Test func parseISODateHandlesOffsetsFractionsAndRejectsInvalid() {
    let withFrac = ISO8601DateFormatter()
    withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let plain = ISO8601DateFormatter()
    plain.formatOptions = [.withInternetDateTime]

    let validSamples = [
        "2026-10-15T07:52:26Z",
        "2026-10-15T07:52:26.5Z",
        "2026-10-15T07:52:26.877Z",
        "2026-10-15T07:52:26+00:00",
        "2026-10-15T07:52:26-00:00",
        "2026-10-15T07:52:26-08:00",
        "2026-10-15T07:52:26+05:30",
        "2026-10-15T07:52:26.250-08:00",
        "2024-02-29T23:59:59+23:59",
        "2000-02-29T00:00:00-23:59",
    ]
    for s in validSamples {
        let expected = withFrac.date(from: s) ?? plain.date(from: s)
        let actual = parseISODate(s)
        #expect(actual != nil, "Expected valid date for \(s)")
        if let expected, let actual {
            #expect(abs(actual.timeIntervalSince1970 - expected.timeIntervalSince1970) < 1e-6, "Mismatch for \(s)")
        }
    }

    // Sub-millisecond and arbitrary-length fractional seconds preserve full Double precision
    let baseSec = parseISODate("2026-10-15T07:52:26Z")!.timeIntervalSince1970
    let nanoDate = parseISODate("2026-10-15T07:52:26.123456789Z")
    let longFracDate = parseISODate("2026-10-15T07:52:26.12345678901234567890Z")
    #expect(nanoDate != nil && abs(nanoDate!.timeIntervalSince1970 - (baseSec + 0.123456789)) < 1e-6)
    #expect(longFracDate != nil && abs(longFracDate!.timeIntervalSince1970 - (baseSec + 0.123456789)) < 1e-6)

    // Compact offsets without colon (+0530, -0800)
    #expect(parseISODate("2026-10-15T13:22:26+0530") == parseISODate("2026-10-15T07:52:26Z"))
    #expect(parseISODate("2026-10-15T00:00:00-0800") == parseISODate("2026-10-15T08:00:00Z"))
    #expect(parseISODate("2026-10-15T00:00:00.500-0800") == parseISODate("2026-10-15T08:00:00.5Z"))
    // Leap second accepted (s < 61)
    #expect(parseISODate("2026-12-31T23:59:60Z") != nil)
    // parseUTCTimestamp rejects offsets
    #expect(parseUTCTimestamp("2026-10-15T07:52:26+00:00") == nil)
    #expect(parseUTCTimestamp("2026-10-15T07:52:26+0530") == nil)

    let invalidSamples = [
        "",
        "2026-10-15T07:52:26",
        "2026-10-15T07:52:26z",
        "2026-10-15T07:52:26.Z",
        "2026-10-15T07:52:26.",
        "2026-02-29T00:00:00Z",
        "2100-02-29T00:00:00Z",
        "2026-04-31T00:00:00Z",
        "2026-13-01T00:00:00Z",
        "2026-00-10T00:00:00Z",
        "2026-01-00T00:00:00Z",
        "2026-01-01T24:00:00Z",
        "2026-01-01T00:60:00Z",
        "2026-01-01T00:00:61Z",
        "2026-01-01T00:00:00+24:00",
        "2026-01-01T00:00:00-24:00",
        "2026-01-01T00:00:00+01:60",
        "2026-01-01T00:00:00+01:0",
        "2026-01-01T00:00:00+01",
        "2026-01-01T00:00:00+01:00x",
        "2026-01-01T00:00:00Z ",
        "2026-01-01T00:00:00Z\n",
        "2026-01-01 00:00:00Z",
    ]
    for s in invalidSamples {
        #expect(parseISODate(s) == nil, "Expected nil for \(s)")
        #expect(parseUTCTimestamp(s) == nil, "Expected nil UTC for \(s)")
    }
}

// MARK: ModelName, StatKey, DayKey, JSONLReader

@Test func modelNameNormalizeAndUndatedEdgeCases() {
    #expect(ModelName.normalize("claude-sonnet-4-6") == "claude-sonnet-4-6")
    #expect(ModelName.normalize("  Anthropic/Claude-Opus-4-6 \t") == "claude-opus-4-6")
    #expect(ModelName.normalize("a/b/Gemini-4-Neon") == "gemini-4-neon")
    #expect(ModelName.normalize("anthropic/") == "unknown")
    #expect(ModelName.normalize("   ") == "unknown")
    #expect(ModelName.normalize("") == "unknown")

    #expect(ModelName.undated("claude-sonnet-4-20250514") == "claude-sonnet-4")
    #expect(ModelName.undated("claude-sonnet-4-2025-04-15") == "claude-sonnet-4")
    #expect(ModelName.undated("claude-sonnet-4-5") == "claude-sonnet-4-5")
    #expect(ModelName.undated("claude-sonnet-4-") == "claude-sonnet-4-")
    #expect(ModelName.undated("claude-sonnet-4-2025051") == "claude-sonnet-4-2025051")
    #expect(ModelName.undated("claude-sonnet-4-202505140") == "claude-sonnet-4-202505140")
    #expect(ModelName.undated("-20260101") == "")
    #expect(ModelName.undated("-2026-01-01") == "")
    #expect(ModelName.undated("café-20260101") == "café")
    #expect(ModelName.undated("café-2026-01-01") == "café")
    #expect(ModelName.undated("") == "")
}

@Test func statKeyHourTablesMatchFormatting() {
    for h in 0..<24 {
        #expect(StatKey.hour(h) == "hour." + String(format: "%02d", h))
        #expect(StatKey.hourTokens(h) == "tokens.hour." + String(format: "%02d", h))
    }
    #expect(StatKey.hour(24) == "hour.24")
    #expect(StatKey.hourTokens(24) == "tokens.hour.24")
}

@Test func dayKeyMatchesCalendarAcrossDSTAndCustomTimeZones() {
    let cases: [(zone: String, startISO: String, hours: Int)] = [
        // US Pacific spring-forward (2026-03-08) and fall-back (2026-11-01)
        ("America/Los_Angeles", "2026-03-07T20:00:00Z", 30),
        ("America/Los_Angeles", "2026-10-31T20:00:00Z", 30),
        // Midnight DST transitions in Santiago
        ("America/Santiago", "2026-04-04T20:00:00Z", 30),
        ("America/Santiago", "2026-09-05T20:00:00Z", 30),
        // 30-minute DST transition in Lord Howe Island
        ("Australia/Lord_Howe", "2026-04-04T12:00:00Z", 24),
        ("Australia/Lord_Howe", "2026-10-03T12:00:00Z", 24),
        // Half-hour and 45-minute UTC offsets
        ("Asia/Kolkata", "2026-06-15T17:00:00Z", 24),
        ("Asia/Kathmandu", "2026-06-15T17:00:00Z", 24),
    ]

    for (zoneID, startISO, hours) in cases {
        guard let tz = TimeZone(identifier: zoneID), let start = parseISODate(startISO) else {
            Issue.record("Missing timezone \(zoneID)")
            continue
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        for step in 0..<(hours * 4) {
            let date = start.addingTimeInterval(Double(step) * 900) // every 15 minutes
            let c = cal.dateComponents([.year, .month, .day, .hour], from: date)
            let expectedDay = String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
            #expect(DayKey.string(for: date, calendar: cal) == expectedDay, "Day mismatch for \(zoneID) at \(date)")
            #expect(DayKey.hour(for: date, calendar: cal) == c.hour!, "Hour mismatch for \(zoneID) at \(date)")
        }
    }

    // Non-Gregorian calendar check
    var buddhist = Calendar(identifier: .buddhist)
    buddhist.timeZone = TimeZone(secondsFromGMT: 0)!
    let sample = parseISODate("2026-09-25T12:00:00Z")!
    let bc = buddhist.dateComponents([.year, .month, .day], from: sample)
    #expect(DayKey.string(for: sample, calendar: buddhist) == String(format: "%04d-%02d-%02d", bc.year!, bc.month!, bc.day!))
}

@Test func jsonlReaderReusesBufferAndHandlesOffsetsAndUntil() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jsonl-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let f1 = dir.appendingPathComponent("a.jsonl")
    let f2 = dir.appendingPathComponent("b.jsonl")
    try "line1\nline2\npartial".write(to: f1, atomically: true, encoding: .utf8)
    try "x1\nx2\nx3\n".write(to: f2, atomically: true, encoding: .utf8)

    let buf = JSONLReader.Buffer()
    var lines1: [String] = []
    let off1 = try JSONLReader.forEachLine(url: f1, from: 0, buffer: buf) {
        lines1.append(String(decoding: $0, as: UTF8.self))
    }
    #expect(lines1 == ["line1", "line2"])
    #expect(off1 == 12)

    // Append newline to finish partial line and read incrementally from off1
    let fh = try FileHandle(forWritingTo: f1)
    try fh.seekToEnd()
    try fh.write(contentsOf: Data("-done\n".utf8))
    try fh.close()
    var lines1Inc: [String] = []
    let off1After = try JSONLReader.forEachLine(url: f1, from: off1, buffer: buf) {
        lines1Inc.append(String(decoding: $0, as: UTF8.self))
    }
    #expect(lines1Inc == ["partial-done"])
    #expect(off1After == 25)

    // Reuse same buffer on f2 with `until`
    var lines2: [String] = []
    let off2 = try JSONLReader.forEachLine(url: f2, from: 0, until: 6, buffer: buf) {
        lines2.append(String(decoding: $0, as: UTF8.self))
    }
    #expect(lines2 == ["x1", "x2"])
    #expect(off2 == 6)
}

// MARK: AntigravityHistory & Proto tests

private enum TestPB {
    static func varint(_ value: UInt64) -> [UInt8] {
        var value = value, out: [UInt8] = []
        repeat {
            out.append(UInt8(value & 0x7F) | (value >= 0x80 ? 0x80 : 0))
            value >>= 7
        } while value > 0
        return out
    }
    static func int(_ number: Int, _ value: UInt64) -> [UInt8] { varint(UInt64(number << 3)) + varint(value) }
    static func fixed64(_ number: Int, _ value: UInt64) -> [UInt8] {
        var v = value.littleEndian
        return varint(UInt64(number << 3 | 1)) + withUnsafeBytes(of: &v) { Array($0) }
    }
    static func fixed32(_ number: Int, _ value: UInt32) -> [UInt8] {
        var v = value.littleEndian
        return varint(UInt64(number << 3 | 5)) + withUnsafeBytes(of: &v) { Array($0) }
    }
    static func bytes(_ number: Int, _ value: [UInt8]) -> [UInt8] { varint(UInt64(number << 3 | 2)) + varint(UInt64(value.count)) + value }
    static func string(_ number: Int, _ value: String) -> [UInt8] { bytes(number, Array(value.utf8)) }
}

@Test func protoSkipsLargeFieldsAndHandlesFixedWireTypesAndRawBuffers() {
    let huge = [UInt8](repeating: 0x41, count: 3_000_000)
    let inner = TestPB.bytes(1, huge) + TestPB.fixed64(2, 42) + TestPB.fixed32(3, 7) + TestPB.string(19, "gemini-4-neon")
    let outer = TestPB.bytes(2, TestPB.varint(99)) + TestPB.bytes(1, inner)

    var bytesRead = 0
    let proto = Proto(count: outer.count) { offset, count in
        bytesRead += count
        return Array(outer[offset..<offset + count])
    }
    #expect(proto != nil)
    #expect(proto?.firstVarint(in: 2) == 99)
    #expect(proto?.message(1)?.string(19) == "gemini-4-neon")
    // Must skip the 3 MB field without reading it.
    #expect(bytesRead < 1024)

    // Zero-copy UnsafeRawBufferPointer path
    let rawOk = outer.withUnsafeBytes { raw -> (UInt64?, String?) in
        let p = Proto(raw)
        return (p?.firstVarint(in: 2), p?.message(1)?.string(19))
    }
    #expect(rawOk.0 == 99)
    #expect(rawOk.1 == "gemini-4-neon")

    // Truncated fixed64 / fixed32 rejected
    #expect(Proto(TestPB.varint(UInt64(1 << 3 | 1)) + [1, 2, 3]) == nil)
    #expect(Proto(TestPB.varint(UInt64(1 << 3 | 5)) + [1, 2]) == nil)
}

@Test func antigravityReadsManyGenerationsWithCachedStatementAndBlobBuffer() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ag-multi-\(UUID())")
    let root = dir.appendingPathComponent("conversations")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let dbURL = root.appendingPathComponent("many.db")
    var handle: OpaquePointer?
    #expect(sqlite3_open(dbURL.path, &handle) == SQLITE_OK)
    defer { sqlite3_close(handle) }
    #expect(sqlite3_exec(handle, """
    CREATE TABLE steps (idx integer, step_type integer NOT NULL DEFAULT 0, metadata blob, step_payload blob, PRIMARY KEY (idx));
    CREATE TABLE gen_metadata (idx integer, data blob, size integer NOT NULL DEFAULT 0, PRIMARY KEY (idx));
    """, nil, nil, nil) == SQLITE_OK)

    func insertBlob(_ sql: String, _ idx: Int64, _ data: [UInt8]) {
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, idx)
        _ = data.withUnsafeBytes { buf in
            sqlite3_bind_blob(stmt, 2, buf.baseAddress, Int32(buf.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        #expect(sqlite3_step(stmt) == SQLITE_DONE)
    }

    let baseTime: Int64 = 1_796_298_626
    let count = 25
    for i in 0..<count {
        let input = UInt64((i + 1) * 100)
        let output = UInt64((i + 1) * 10)
        let cached = UInt64((i + 1) * 50)
        let usage = TestPB.int(2, input) + TestPB.int(3, output) + TestPB.int(5, cached) + TestPB.string(7, "resp-\(i)")
        // Include a 20 KB skipped payload on every 5th generation to exercise blob window skipping.
        let payload = (i % 5 == 0) ? TestPB.bytes(1, [UInt8](repeating: 0x55, count: 20_000)) : []
        let gen = payload + TestPB.bytes(4, usage) + TestPB.string(19, i % 2 == 0 ? "gemini-4-neon" : "claude-opus-4-6")
        let genData = TestPB.bytes(2, TestPB.varint(UInt64(i + 1))) + TestPB.bytes(1, gen)
        insertBlob("INSERT INTO gen_metadata (idx, data) VALUES (?, ?)", Int64(i), genData)

        let stepMeta = TestPB.bytes(7, TestPB.int(1, UInt64(baseTime + Int64(i)))) + TestPB.bytes(9, usage)
        insertBlob("INSERT INTO steps (idx, metadata) VALUES (?, ?)", Int64(i + 1), stepMeta)
    }

    let store = try UsageStore(path: dir.appendingPathComponent("usage.sqlite"))
    let res = try await store.ingestAntigravity(roots: [root])
    #expect(res.recordsAdded == count)

    let totalTokens = try await store.daily(since: "0000", provider: .antigravity).reduce(Int64(0)) { $0 + $1.tokens.total }
    let expectedSum = Int64((1...count).reduce(0) { $0 + $1 * 160 })
    #expect(totalTokens == expectedSum)
}

@Test func reviewFixesCompactionFallthroughOverflowAndSkipNumber() {
    var session = ClaudeLogParser.Session()
    // 1. Spaced user line mentioning "compact_boundary" must NOT be dropped by compaction branch.
    let spacedUser = #"{ "type" : "user", "uuid" : "u-cb", "timestamp" : "2026-09-25T10:00:00Z", "origin" : {"kind":"human"}, "message" : {"content":"mentioning \"compact_boundary\" here"} }"#
    _ = Data(spacedUser.utf8).withUnsafeBytes { session.consume(line: $0) }
    // 2. Compact assistant line with "compact_boundary" in first 512 bytes and "type":"assistant" past byte 512.
    let pad = String(repeating: "a", count: 600)
    let reorderedAssistant = #"{"note":"compact_boundary","pad":"\#(pad)","type":"assistant","timestamp":"2026-09-25T10:00:05Z","message":{"id":"m-cb","model":"claude-opus-5-5","usage":{"input_tokens":10,"output_tokens":5}}}"#
    let events = Data(reorderedAssistant.utf8).withUnsafeBytes { session.consume(line: $0) }
    #expect(events.count == 2) // prompt + assistant message
    if case let .prompt(id, _, _) = events.first {
        #expect(id == "u-cb")
    } else {
        Issue.record("expected prompt from spaced user line mentioning compact_boundary")
    }

    // 3. Compaction with huge preTokens and negative postTokens must not trap on Int64 overflow.
    let hugeCompact = #"{"type":"system","subtype":"compact_boundary","uuid":"c-ovf","timestamp":"2026-09-25T10:00:40Z","compactMetadata":{"preTokens":1e30,"postTokens":-1}}"#
    let cEvents = Data(hugeCompact.utf8).withUnsafeBytes { session.consume(line: $0) }
    #expect(cEvents.count == 1)
    if case let .compaction(id, _, _, dropped) = cEvents[0] {
        #expect(id == "c-ovf")
        #expect(dropped == Int64.max)
    } else {
        Issue.record("expected compaction event")
    }

    // 4. Overflowing skipped numbers like 2e308 must be rejected just like JSONSerialization.
    let badOverflow = #"{"type":"assistant","timestamp":"2026-09-25T10:00:10Z","extra":2e308,"message":{"id":"m-bad","model":"claude-opus-5-5","usage":{"input_tokens":1,"output_tokens":1}}}"#
    #expect(Data(badOverflow.utf8).withUnsafeBytes { ClaudeLogParser.parse(line: $0) } == nil)
}
