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
    struct Spend: Codable, Equatable {
        var tokens: TokenCounts
        var ticks: Int64?

        private struct Usage: Decodable {
            let inputTokens: UInt32?
            let outputTokens: UInt32?
            let cachedReadTokens: UInt32?
            let cacheCreationTokens: UInt32?
            let costUsdTicks: Int64?

            /// Grok's input includes its cached tokens, and its output its reasoning.
            var spend: Spend {
                let read = Int64(cachedReadTokens ?? 0), write = Int64(cacheCreationTokens ?? 0)
                return Spend(
                    tokens: TokenCounts(
                        input: max(0, Int64(inputTokens ?? 0) - read - write),
                        output: Int64(outputTokens ?? 0), cacheWrite: write, cacheRead: read),
                    ticks: costUsdTicks.flatMap { $0 > 0 ? $0 : nil })
            }
        }

        fileprivate struct Models: Decodable {
            private let total: Usage
            private let modelUsage: [String: Usage]?

            private enum CodingKeys: String, CodingKey { case modelUsage }

            init(from decoder: any Decoder) throws {
                total = try Usage(from: decoder)
                modelUsage = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent([String: Usage].self, forKey: .modelUsage)
            }

            /// By normalized model name. Two spellings of one model are one share.
            var spends: [String: Spend] {
                let models = modelUsage?.filter { !$0.key.isEmpty } ?? [:]
                let named = models.isEmpty ? [("grok", total)] : models.map { ($0.key, $0.value) }
                let spends = named.map { (ModelName.normalize($0.0), $0.1.spend) }.filter { !$0.1.tokens.isZero }
                return Dictionary(spends) { a, b in
                    var sum = a
                    sum.add(b)
                    return sum
                }
            }
        }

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

    private struct Envelope: Decodable {
        let timestamp: Double?
        let timestamp_us: Int64?
        let params: Params

        struct Params: Decodable {
            let update: Update
            let _meta: Meta?

            struct Meta: Decodable {
                let agentTimestampMs: Int64?
                let eventId: String?

                // A fork preserves metadata from the original session. Its event ID ends in
                // "-<sequence>", which finds a child's usage even if only its fork survived.
                var origin: String? {
                    guard let eventId, let end = eventId.lastIndex(of: "-"),
                          Int(eventId[eventId.index(after: end)...]) != nil else { return nil }
                    let prefix = String(eventId[..<end])
                    return UUID(uuidString: prefix) == nil ? nil : prefix
                }
            }

            struct Update: Decodable {
                let sessionUpdate: String
                let child_session_id: String?
                let parent_prompt_id: String?
                let prompt_id: String?
                let usage: Spend.Models?
            }
        }

        func millis(endOfSecond: Bool = false) -> Int64? {
            let upperBound: Int64 = 253_402_300_800_000
            let precise = [params._meta?.agentTimestampMs, timestamp_us.map { $0 / 1000 }]
                .compactMap { $0 }.first { $0 > 0 && $0 < upperBound }
            if let precise { return precise }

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
    }

    static func event(_ line: UnsafeRawBufferPointer) -> Event? {
        let data = Data(line)
        // Skip streamed text and tool output before decoding the envelope.
        guard watchedUpdates.contains(where: { data.range(of: $0) != nil }),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data)
        else { return nil }
        let update = envelope.params.update
        switch update.sessionUpdate {
        case "turn_completed":
            guard let prompt = update.prompt_id, !prompt.isEmpty else { return nil }
            return .turn(Turn(
                prompt: prompt, millis: envelope.millis(), origin: envelope.params._meta?.origin,
                models: update.usage?.spends ?? [:]))
        case "subagent_spawned":
            guard let child = update.child_session_id, let prompt = update.parent_prompt_id else { return nil }
            return .spawned(child: child, prompt: prompt)
        case "subagent_finished":
            guard let child = update.child_session_id else { return nil }
            return .finished(child: child, millis: envelope.millis(endOfSecond: true))
        default:
            return nil
        }
    }
}
