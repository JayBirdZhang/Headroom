import Foundation

/// Grok CLI session updates: `$GROK_HOME/sessions/<encoded cwd>/<session>/updates.jsonl`. Each
/// finished turn logs its tokens by model and its cost in `costUsdTicks`.
enum GrokHistory {
    static let fileName = "updates.jsonl"
    static let ticksPerDollar = 10_000_000_000.0

    /// The session folder holding `updates.jsonl`, if the path is a session log under `root`.
    static func session(of path: String, under root: URL) -> String? {
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard path.hasPrefix(prefix) else { return nil }
        let parts = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, !parts[1].isEmpty, parts[2] == fileName else { return nil }
        return String(parts[1])
    }

    /// Tokens and the reported cost of one model's share of a turn.
    struct Spend: Equatable {
        var tokens: TokenCounts
        var ticks: Int64?

        mutating func add(_ other: Spend) {
            tokens += other.tokens
            if let ticks, let more = other.ticks { self.ticks = ticks + more } else { ticks = nil }
        }

        /// Another copy of the same turn: the larger of each count, as a partial copy may lag.
        func merging(_ other: Spend) -> Spend {
            let merged = TokenCounts(
                input: max(tokens.input, other.tokens.input), output: max(tokens.output, other.tokens.output),
                cacheWrite: max(tokens.cacheWrite, other.tokens.cacheWrite), cacheRead: max(tokens.cacheRead, other.tokens.cacheRead))
            return Spend(tokens: merged, ticks: other.ticks.map { max($0, ticks ?? 0) } ?? ticks)
        }

        /// What's left of a parent turn once a folded child's usage is taken out of it.
        func subtracting(_ child: Spend?) -> Spend {
            guard let child else { return self }
            let net = TokenCounts(
                input: max(0, tokens.input - child.tokens.input),
                output: max(0, tokens.output - child.tokens.output),
                cacheWrite: max(0, tokens.cacheWrite - child.tokens.cacheWrite),
                cacheRead: max(0, tokens.cacheRead - child.tokens.cacheRead))
            return Spend(tokens: net, ticks: ticks.map { max(0, $0 - (child.ticks ?? 0)) })
        }
    }

    struct Turn {
        let prompt: String
        let millis: Int64?
        /// The session that first logged it, when a fork copied it.
        let origin: String?
        let models: [String: Spend]
    }

    enum Event {
        case spawned(child: String, prompt: String)
        case finished(child: String, millis: Int64?)
        case turn(Turn)
    }

    private static let watchedUpdates = ["turn_completed", "subagent_spawned", "subagent_finished"]
        .map { Data("\"\($0)\"".utf8) }

    /// Grok's input includes its cached tokens, and its output its reasoning.
    private static func spend(from dict: [String: Any]) -> Spend? {
        func count(_ key: String) -> Int64? {
            guard let raw = dict[key], !(raw is NSNull) else { return 0 }
            guard let v = JSON.int64(raw), v >= 0, v <= Int64(UInt32.max) else { return nil }
            return v
        }
        guard let input = count("inputTokens"), let output = count("outputTokens"),
              let read = count("cachedReadTokens"), let write = count("cacheCreationTokens")
        else { return nil }
        var ticks: Int64?
        if let rawTicks = dict["costUsdTicks"], !(rawTicks is NSNull) {
            guard let v = JSON.int64(rawTicks) else { return nil }
            ticks = v > 0 ? v : nil
        }
        return Spend(
            tokens: TokenCounts(input: max(0, input - read - write), output: output, cacheWrite: write, cacheRead: read),
            ticks: ticks)
    }

    /// By normalized model name. Two spellings of one model are one share.
    private static func spends(from usage: [String: Any]) -> [String: Spend]? {
        guard let total = spend(from: usage) else { return nil }
        var named: [(String, Spend)] = []
        if let rawModels = usage["modelUsage"], !(rawModels is NSNull) {
            guard let models = JSON.dict(rawModels) else { return nil }
            for (key, value) in models where !key.isEmpty {
                guard let dict = JSON.dict(value), let s = spend(from: dict) else { return nil }
                named.append((key, s))
            }
        }
        if named.isEmpty { named = [("grok", total)] }
        var out: [String: Spend] = [:]
        for (rawName, s) in named where !s.tokens.isZero {
            let name = ModelName.normalize(rawName)
            if var existing = out[name] {
                existing.add(s)
                out[name] = existing
            } else {
                out[name] = s
            }
        }
        return out
    }

    // A fork preserves metadata from the original session. Its event ID ends in
    // "-<sequence>", which finds a child's usage even if only its fork survived.
    private static func origin(from eventId: String?) -> String? {
        guard let eventId, let end = eventId.lastIndex(of: "-"),
              Int(eventId[eventId.index(after: end)...]) != nil else { return nil }
        let prefix = String(eventId[..<end])
        return UUID(uuidString: prefix) == nil ? nil : prefix
    }

    private static func millis(
        agentTimestampMs: Int64?, timestampUs: Int64?, timestamp: Double?, endOfSecond: Bool = false
    ) -> Int64? {
        let upperBound: Int64 = 253_402_300_800_000
        if let v = agentTimestampMs, v > 0, v < upperBound { return v }
        if let v = timestampUs.map({ $0 / 1000 }), v > 0, v < upperBound { return v }

        // The CLI logs seconds, but older copies may carry milliseconds in this field.
        guard let timestamp, timestamp > 0, timestamp < Double(upperBound) else { return nil }
        let inSeconds = timestamp < 1e12
        var value = Int64(inSeconds ? timestamp * 1000 : timestamp)
        if inSeconds, endOfSecond, timestamp == timestamp.rounded(.down) {
            // A whole-second finish can follow a child turn any time within that second.
            value += 999
        }
        return value > 0 && value < upperBound ? value : nil
    }

    static func event(_ line: UnsafeRawBufferPointer) -> Event? {
        let data = Data(line)
        // Skip streamed text and tool output before parsing the envelope.
        guard watchedUpdates.contains(where: { data.range(of: $0) != nil }),
              let root = JSON.object(data),
              let params = JSON.dict(root["params"]),
              let update = JSON.dict(params["update"]),
              let sessionUpdate = JSON.string(update["sessionUpdate"])
        else { return nil }
        let meta = JSON.dict(params["_meta"])
        let agentMs = JSON.int64(meta?["agentTimestampMs"])
        let timestampUs = JSON.int64(root["timestamp_us"])
        let timestamp = JSON.double(root["timestamp"])
        switch sessionUpdate {
        case "turn_completed":
            guard let prompt = JSON.string(update["prompt_id"]), !prompt.isEmpty else { return nil }
            let models: [String: Spend]
            if let rawUsage = update["usage"], !(rawUsage is NSNull) {
                guard let usageDict = JSON.dict(rawUsage), let parsed = spends(from: usageDict) else { return nil }
                models = parsed
            } else {
                models = [:]
            }
            return .turn(Turn(
                prompt: prompt,
                millis: millis(agentTimestampMs: agentMs, timestampUs: timestampUs, timestamp: timestamp),
                origin: origin(from: JSON.string(meta?["eventId"])),
                models: models))
        case "subagent_spawned":
            guard let child = JSON.string(update["child_session_id"]),
                  let prompt = JSON.string(update["parent_prompt_id"])
            else { return nil }
            return .spawned(child: child, prompt: prompt)
        case "subagent_finished":
            guard let child = JSON.string(update["child_session_id"]) else { return nil }
            return .finished(
                child: child,
                millis: millis(agentTimestampMs: agentMs, timestampUs: timestampUs, timestamp: timestamp, endOfSecond: true))
        default:
            return nil
        }
    }
}
