import Foundation

/// Counters derived from Claude Code logs beyond token counts: what the agent did (tool calls,
/// lines changed, compactions) and how long it took (Agent Time, Output Speed).
/// Stored per (day, Provider, model, key) as plain sums or maxima, so a new stat needs no schema
/// change (ADR 0006).
public enum StatKey {
    /// Model responses.
    public static let responses = "responses"
    /// Prompts the user typed, under the model that answered them.
    public static let prompts = "prompts"
    /// `tool.<name>`: tool calls by normalized tool name.
    public static let toolPrefix = "tool."
    public static let linesAdded = "lines.added"
    public static let linesRemoved = "lines.removed"
    public static let compactions = "compactions"
    /// Tokens a Claude compaction summarized away (context before minus after).
    public static let compactedTokens = "compacted.tokens"
    /// Largest context one response read (input plus cache). Stored as a maximum.
    public static let contextMax = "context.max"
    /// Output Speed samples: output tokens, milliseconds and sample count.
    public static let speedTokens = "speed.tokens"
    public static let speedMillis = "speed.ms"
    public static let speedSamples = "speed.n"
    /// Agent Time in milliseconds.
    public static let agentMillis = "agent.ms"
    /// `hour.<HH>`: responses started in that local hour.
    public static let hourPrefix = "hour."
    /// `tokens.hour.<HH>`: the tokens of those responses.
    public static let hourTokensPrefix = "tokens.hour."
    /// Responses that ran several tool calls in parallel.
    public static let parallel = "parallel"

    private static let hourKeys: [String] = (0..<24).map { hourPrefix + ($0 < 10 ? "0\($0)" : "\($0)") }
    private static let hourTokenKeys: [String] = (0..<24).map { hourTokensPrefix + ($0 < 10 ? "0\($0)" : "\($0)") }

    public static func tool(_ name: String) -> String { toolPrefix + name }
    public static func hour(_ h: Int) -> String {
        (0..<24).contains(h) ? hourKeys[h] : hourPrefix + String(format: "%02d", h)
    }
    public static func hourTokens(_ h: Int) -> String {
        (0..<24).contains(h) ? hourTokenKeys[h] : hourTokensPrefix + String(format: "%02d", h)
    }

    /// Keys stored as maxima rather than sums.
    public static func isMaximum(_ key: String) -> Bool { key == contextMax }
}

/// Output Speed sampling rules. Short responses are dominated by the wait for the first token,
/// so they would measure latency rather than speed.
public enum SpeedSample {
    public static let minimumOutputTokens: Int64 = 200
    public static let durationRange: ClosedRange<Int64> = 1_000...600_000

    public static func accepts(outputTokens: Int64, millis: Int64) -> Bool {
        outputTokens >= minimumOutputTokens && durationRange.contains(millis)
    }
}

/// Agent Time rules: a pause longer than this between two steps of a turn is someone waiting
/// (on a permission prompt, a sleeping laptop), not the agent working.
public enum AgentTime {
    public static let maximumStepMillis: Int64 = 30 * 60 * 1000
}

/// One counted fact from a log line, before it is attributed to a day.
public struct StatEvent: Sendable, Equatable {
    public var timestamp: Date
    public var values: [String: Int64]

    public init(timestamp: Date, values: [String: Int64]) {
        self.timestamp = timestamp
        self.values = values
    }
}

/// What a tool call did, for display. Raw tool names stay in the database so the grouping can
/// change without re-reading logs.
public enum ToolCategory: String, CaseIterable, Sendable {
    case shell, edit, read, search, web, subagent, mcp, other

    public var label: String {
        switch self {
        case .shell: "Shell commands"
        case .edit: "File edits"
        case .read: "File reads"
        case .search: "Code searches"
        case .web: "Web lookups"
        case .subagent: "Subagents"
        case .mcp: "MCP tools"
        case .other: "Other"
        }
    }

    public init(tool name: String) {
        switch name {
        case "Bash", "BashOutput", "KillShell", "Shell": self = .shell
        case "Edit", "MultiEdit", "Write", "NotebookEdit": self = .edit
        case "Read", "NotebookRead": self = .read
        case "Grep", "Glob", "LS", "ToolSearch": self = .search
        case "WebSearch", "WebFetch", "Web": self = .web
        case "Agent", "Task": self = .subagent
        case "MCP": self = .mcp
        default: self = .other
        }
    }
}

public enum ToolName {
    /// MCP tools carry a server id in their name (`mcp__<server>__<tool>`); they are stored as "MCP"
    /// so nothing identifying a server lands on disk.
    public static func normalize(_ raw: String) -> String {
        if raw.hasPrefix("mcp__") || raw.contains("__") { return "MCP" }
        return raw.isEmpty ? "Other" : raw
    }
}

public enum LineCount {
    /// Lines in a file's content, counting a last line without a trailing newline.
    public static func lines(in text: String) -> Int64 {
        guard !text.isEmpty else { return 0 }
        var n: Int64 = 0
        for b in text.utf8 where b == 0x0A { n += 1 }
        return text.utf8.last == 0x0A ? n : n + 1
    }

    /// Lines in Claude Code's `structuredPatch` hunks (`[{"lines": ["+a", "-b", " c"]}]`).
    public static func hunks(_ hunks: [[String: Any]]) -> (added: Int64, removed: Int64) {
        var added: Int64 = 0, removed: Int64 = 0
        for hunk in hunks {
            for line in hunk["lines"] as? [String] ?? [] {
                if line.hasPrefix("+") { added += 1 } else if line.hasPrefix("-") { removed += 1 }
            }
        }
        return (added, removed)
    }

    /// Added and removed lines in a Codex `apply_patch` or unified diff payload.
    /// Adapted from Tinybar (MIT).
    public static func patch(_ patch: String) -> (added: Int64, removed: Int64) {
        var added: Int64 = 0
        var removed: Int64 = 0
        var inHunk = false
        var remaining: Int?
        for line in patch.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("diff --git ") { inHunk = false; remaining = nil; continue }
            if line.hasPrefix("*** "), line.contains(" File: ") { inHunk = true; remaining = nil; continue }
            if line.hasPrefix("*** ") { continue }
            if line.hasPrefix("@@") {
                inHunk = true
                let ranges = line.split(separator: " ").dropFirst().prefix(2)
                let counts = ranges.compactMap { range -> Int? in
                    guard range.first == "-" || range.first == "+" else { return nil }
                    let parts = range.dropFirst().split(separator: ",")
                    guard let first = parts.first, Int(first) != nil else { return nil }
                    return parts.count == 2 ? Int(parts[1]) : 1
                }
                remaining = nil
                if counts.count == 2 {
                    let sum = counts[0].addingReportingOverflow(counts[1])
                    if !sum.overflow, sum.partialValue >= 0 { remaining = sum.partialValue }
                }
                continue
            }
            if !inHunk, line.hasPrefix("---") || line.hasPrefix("+++") { continue }
            if line.hasPrefix("+") { added += 1 } else if line.hasPrefix("-") { removed += 1 }
            if let n = remaining {
                let consumed = line.hasPrefix(" ") ? 2 : (line.hasPrefix("+") || line.hasPrefix("-")) ? 1 : 0
                remaining = n - consumed
                if n <= consumed { inHunk = false }
            }
        }
        return (added, removed)
    }
}

extension Date {
    var millis: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }
}
