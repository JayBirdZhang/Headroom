import Foundation

/// Antigravity limits via the Antigravity CLI (`agy`).
///
/// Source: a short-lived `agy -p /usage --output-format json`. It runs the CLI's built-in usage
/// command (no model turn, no tokens spent), uses the CLI's own login, and exits.
public struct AntigravityProvider: UsageProvider {
    public let id = ProviderID.antigravity

    public init() {}

    public func isConfigured() -> Bool {
        AntigravityCLI.locate() != nil
            && FileManager.default.fileExists(atPath: AntigravityCLI.stateDir.path)
    }

    public func fetch() async throws -> ProviderSnapshot {
        guard let executable = AntigravityCLI.locate() else { throw ProviderError.notConfigured }
        let output = try await Task.detached(priority: .utility) {
            try AntigravityCLI.runUsage(executable: executable)
        }.value
        return try AntigravityCLI.snapshot(fromUsageReport: output)
    }
}

enum AntigravityCLI {
    static var stateDir: URL { Paths.home.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true) }

    static func locate() -> String? {
        Paths.locateCLI("agy")
    }

    // MARK: Report

    struct Report: Decodable {
        var status: String?
        var response: String?
        var command: Command?

        struct Command: Decodable {
            var name: String?
            var data: DataBlock?
        }

        struct DataBlock: Decodable {
            var groups: [Group]?
        }

        struct Group: Decodable {
            var name: String
            var buckets: [Bucket]?
        }

        struct Bucket: Decodable {
            var id: String?
            var name: String?
            var window: String?
            var remainingFraction: Double?
            var resetTime: String?

            enum CodingKeys: String, CodingKey {
                case id, name, window
                case remainingFraction = "remaining_fraction"
                case resetTime = "reset_time"
            }
        }
    }

    private static func decodeReport(_ data: Data) -> Report? {
        data.withUnsafeBytes { buf in
            guard var scanner = JSONScanner(buf) else { return nil }
            scanner.skipUTF8BOM()
            var status: String?
            var response: String?
            var command: Report.Command?
            var valid = true

            @inline(__always)
            func readStrictOptionalString(_ s: inout JSONScanner, into out: inout String?, depth: Int) -> Bool {
                if s.peek() == 0x6E { out = nil; return s.scanNull() }
                if s.peek() == 0x22 {
                    guard let raw = s.scanString() else { return false }
                    out = s.decodeString(raw)
                    return true
                }
                valid = false
                return s.skipValue(depth: depth)
            }

            let ok = scanner.scanObject(depth: 0) { key, s in
                if s.equals(key, ascii: "status") {
                    return readStrictOptionalString(&s, into: &status, depth: 1)
                }
                if s.equals(key, ascii: "response") {
                    return readStrictOptionalString(&s, into: &response, depth: 1)
                }
                if s.equals(key, ascii: "command") {
                    if s.peek() == 0x6E { command = nil; return s.scanNull() }
                    guard s.peek() == 0x7B else { valid = false; return s.skipValue(depth: 1) }
                    var cmdName: String?
                    var cmdData: Report.DataBlock?
                    let cOk = s.scanObject(depth: 1) { ck, cs in
                        if cs.equals(ck, ascii: "name") {
                            return readStrictOptionalString(&cs, into: &cmdName, depth: 2)
                        }
                        if cs.equals(ck, ascii: "data") {
                            if cs.peek() == 0x6E { cmdData = nil; return cs.scanNull() }
                            guard cs.peek() == 0x7B else { valid = false; return cs.skipValue(depth: 2) }
                            var groups: [Report.Group]?
                            let dOk = cs.scanObject(depth: 2) { dk, ds in
                                if ds.equals(dk, ascii: "groups") {
                                    if ds.peek() == 0x6E { groups = nil; return ds.scanNull() }
                                    guard ds.peek() == 0x5B else { valid = false; return ds.skipValue(depth: 3) }
                                    var parsedGroups: [Report.Group] = []
                                    let gArrOk = ds.scanArray(depth: 3) { _, gs in
                                        guard gs.peek() == 0x7B else { valid = false; return gs.skipValue(depth: 4) }
                                        var groupName: String?
                                        var buckets: [Report.Bucket]?
                                        let gOk = gs.scanObject(depth: 4) { gk, gsc in
                                            if gsc.equals(gk, ascii: "name") {
                                                if gsc.peek() == 0x22 {
                                                    guard let raw = gsc.scanString() else { return false }
                                                    groupName = gsc.decodeString(raw)
                                                    return true
                                                }
                                                valid = false
                                                return gsc.skipValue(depth: 5)
                                            }
                                            if gsc.equals(gk, ascii: "buckets") {
                                                if gsc.peek() == 0x6E { buckets = nil; return gsc.scanNull() }
                                                guard gsc.peek() == 0x5B else { valid = false; return gsc.skipValue(depth: 5) }
                                                var parsedBuckets: [Report.Bucket] = []
                                                let bArrOk = gsc.scanArray(depth: 5) { _, bs in
                                                    guard bs.peek() == 0x7B else { valid = false; return bs.skipValue(depth: 6) }
                                                    var id: String?
                                                    var name: String?
                                                    var window: String?
                                                    var remainingFraction: Double?
                                                    var resetTime: String?
                                                    let bOk = bs.scanObject(depth: 6) { bk, bsc in
                                                        if bsc.equals(bk, ascii: "id") {
                                                            return readStrictOptionalString(&bsc, into: &id, depth: 7)
                                                        }
                                                        if bsc.equals(bk, ascii: "name") {
                                                            return readStrictOptionalString(&bsc, into: &name, depth: 7)
                                                        }
                                                        if bsc.equals(bk, ascii: "window") {
                                                            return readStrictOptionalString(&bsc, into: &window, depth: 7)
                                                        }
                                                        if bsc.equals(bk, ascii: "remaining_fraction") {
                                                            if bsc.peek() == 0x6E { remainingFraction = nil; return bsc.scanNull() }
                                                            if let p = bsc.peek(), p == 0x2D || (p >= 0x30 && p <= 0x39) {
                                                                var v: Double = 0
                                                                guard bsc.scanDouble(&v) else { return false }
                                                                remainingFraction = v
                                                                return true
                                                            }
                                                            valid = false
                                                            return bsc.skipValue(depth: 7)
                                                        }
                                                        if bsc.equals(bk, ascii: "reset_time") {
                                                            return readStrictOptionalString(&bsc, into: &resetTime, depth: 7)
                                                        }
                                                        return bsc.skipValue(depth: 7)
                                                    }
                                                    guard bOk else { return false }
                                                    parsedBuckets.append(Report.Bucket(
                                                        id: id, name: name, window: window,
                                                        remainingFraction: remainingFraction, resetTime: resetTime))
                                                    return true
                                                }
                                                guard bArrOk else { return false }
                                                buckets = parsedBuckets
                                                return true
                                            }
                                            return gsc.skipValue(depth: 5)
                                        }
                                        guard gOk else { return false }
                                        guard let groupName else { valid = false; return true }
                                        parsedGroups.append(Report.Group(name: groupName, buckets: buckets))
                                        return true
                                    }
                                    guard gArrOk else { return false }
                                    groups = parsedGroups
                                    return true
                                }
                                return ds.skipValue(depth: 3)
                            }
                            guard dOk else { return false }
                            cmdData = Report.DataBlock(groups: groups)
                            return true
                        }
                        return cs.skipValue(depth: 2)
                    }
                    guard cOk else { return false }
                    command = Report.Command(name: cmdName, data: cmdData)
                    return true
                }
                return s.skipValue(depth: 1)
            }
            guard ok, valid, scanner.isAtEndAfterWhitespace() else { return nil }
            return Report(status: status, response: response, command: command)
        }
    }

    /// Groups as Antigravity reports them: "Gemini Models" is the Gemini quota; "Claude and GPT
    /// models" is Antigravity's separate allowance for third-party models, shown as model-specific.
    static func snapshot(fromUsageReport data: Data, now: Date = Date()) throws -> ProviderSnapshot {
        guard let report = decodeReport(data) else {
            throw ProviderError.unexpected("agy returned no usage report (update Antigravity CLI)")
        }
        guard report.status == "SUCCESS", report.command?.name == "usage",
              let groups = report.command?.data?.groups, !groups.isEmpty
        else {
            let text = (report.response ?? "").lowercased()
            if ["sign in", "log in", "login", "auth", "credential"].contains(where: text.contains) {
                throw ProviderError.loginExpired
            }
            throw ProviderError.unexpected("agy usage report failed")
        }

        var windows: [LimitWindow] = []
        for group in groups {
            let isGemini = group.name.lowercased().hasPrefix("gemini")
            let prefix = isGemini ? nil : "third-party"
            let label = isGemini ? nil : "Claude & GPT"
            for bucket in group.buckets ?? [] {
                guard let fraction = bucket.remainingFraction else { continue }
                let seconds: Int? = switch bucket.window {
                case "5h": 5 * 3600
                case "weekly": 7 * 86400
                default: nil
                }
                let kind = WindowKind(durationSeconds: seconds)
                let base = kind.idComponent ?? bucket.id ?? bucket.window ?? "limit"
                let title = WindowKind.title(durationSeconds: seconds)
                windows.append(LimitWindow(
                    id: prefix.map { "\($0)-\(base)" } ?? base,
                    title: label.map { "\($0) \(title)" } ?? title,
                    usedPercent: min(max((1 - fraction) * 100, 0), 100),
                    resetsAt: bucket.resetTime.flatMap(parseISODate),
                    durationSeconds: seconds,
                    isModelSpecific: !isGemini))
            }
        }
        // Gemini first, 5-hour before weekly, like the other cards.
        windows.sort { a, b in
            if a.isModelSpecific != b.isModelSpecific { return !a.isModelSpecific }
            return (a.durationSeconds ?? .max) < (b.durationSeconds ?? .max)
        }
        return ProviderSnapshot(provider: .antigravity, plan: nil, windows: windows, source: .cliProcess, fetchedAt: now)
    }

    // MARK: Process

    static let maxOutput = 1 << 20

    /// Runs the usage command in a private empty directory (so no project context is loaded),
    /// with logging off and stdin closed, and kills it if it hangs.
    static func runUsage(executable: String, timeout: TimeInterval = 45) throws -> Data {
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinybar-agy-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-p", "/usage", "--output-format", "json", "--log-file", "/dev/null"]
        process.currentDirectoryURL = workDir
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = Paths.cliPATH(inherited: env["PATH"])
        process.environment = env
        let stdout = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice

        do { try process.run() } catch { throw ProviderError.unexpected("Could not launch agy: \(error.localizedDescription)") }
        let pid = process.processIdentifier
        let target = getpgid(pid) == pid ? -pid : pid
        // Kill the whole CLI group, including descendants that inherited stdout.
        let watchdog = DispatchWorkItem { kill(target, SIGKILL) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)
        defer {
            watchdog.cancel()
            kill(target, SIGKILL)
            process.waitUntilExit()
        }

        var output = Data()
        let handle = stdout.fileHandleForReading
        while output.count <= maxOutput {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            output.append(chunk)
        }
        guard output.count <= maxOutput else { throw ProviderError.unexpected("agy usage report is too large") }
        process.waitUntilExit()
        guard process.terminationReason == .exit, !output.isEmpty else {
            throw ProviderError.unexpected("agy exited without a usage report")
        }
        return output
    }
}
