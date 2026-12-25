import Darwin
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
        guard let executable = AntigravityCLI.locate() else { throw ProviderError.notInstalled }
        let output = try await Task.detached(priority: .utility) {
            try AntigravityCLI.runUsage(executable: executable)
        }.value
        return try AntigravityCLI.snapshot(fromUsageReport: output)
    }

    /// Runs `agy login` on the user's request. `onURL` receives the validated Google sign-in URL
    /// so the app can open it and offer "Copy link" while waiting. Returns whether sign-in worked.
    public static func signIn(onURL: @escaping @Sendable (URL) -> Void = { _ in }) async -> Bool {
        await AntigravityCLI.signIn(onURL: onURL)
    }
}

enum AntigravityCLI {
    static var stateDir: URL { Paths.home.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true) }

    static func locate() -> String? {
        Paths.locateCLI("agy")
    }

    // MARK: Report

    struct Report {
        var status: String?
        var response: String?
        var error: String?
        var message: String?
        var command: Command?

        struct Command {
            var name: String?
            var data: DataBlock?
        }

        struct DataBlock {
            var groups: [Group]?
        }

        struct Group {
            var name: String
            var buckets: [Bucket]?
        }

        struct Bucket {
            var id: String?
            var name: String?
            var window: String?
            var remainingFraction: Double?
            var resetTime: String?
            /// False when a field had the wrong type.
            var isReadable = true
        }
    }

    private static func decodeReport(_ data: Data) -> Report? {
        data.withUnsafeBytes { buf in
            guard var scanner = JSONScanner(buf) else { return nil }
            scanner.skipUTF8BOM()
            var status: String?
            var response: String?
            var error: String?
            var message: String?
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
                if s.equals(key, ascii: "message") {
                    if s.peek() == 0x22, let raw = s.scanString() {
                        message = s.decodeString(raw)
                        return true
                    }
                    return s.skipValue(depth: 1)
                }
                if s.equals(key, ascii: "error") {
                    if s.peek() == 0x22, let raw = s.scanString() {
                        error = s.decodeString(raw)
                        return true
                    }
                    if s.peek() == 0x7B {
                        var errMsg: String?
                        var errType: String?
                        let eOk = s.scanObject(depth: 1) { ek, es in
                            if es.equals(ek, ascii: "message"), es.peek() == 0x22, let raw = es.scanString() {
                                errMsg = es.decodeString(raw)
                                return true
                            }
                            if es.equals(ek, ascii: "type"), es.peek() == 0x22, let raw = es.scanString() {
                                errType = es.decodeString(raw)
                                return true
                            }
                            return es.skipValue(depth: 2)
                        }
                        if eOk { error = errMsg ?? errType }
                        return eOk
                    }
                    return s.skipValue(depth: 1)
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
                                                    // A bad bucket is judged by its group, whose name may come later.
                                                    let wasValid = valid
                                                    valid = true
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
                                                        remainingFraction: remainingFraction, resetTime: resetTime, isReadable: valid))
                                                    valid = wasValid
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
            return Report(status: status, response: response, error: error, message: message, command: command)
        }
    }

    private static func isAuthMessage(_ text: String) -> Bool {
        let lower = text.lowercased()
        return ["sign in", "log in", "login", "auth", "credential"].contains(where: lower.contains)
    }

    /// Groups as Antigravity reports them: "Gemini Models" is the Gemini quota; "Claude and GPT
    /// models" is Antigravity's separate allowance for third-party models, shown as model-specific.
    static func snapshot(fromUsageReport data: Data, now: Date = Date()) throws -> ProviderSnapshot {
        guard let report = decodeReport(data) else {
            if isAuthMessage(String(decoding: data, as: UTF8.self)) {
                throw ProviderError.loginExpired
            }
            throw ProviderError.unexpectedFormat("invalid JSON")
        }
        guard report.status == "SUCCESS", report.command?.name == "usage",
              let groups = report.command?.data?.groups, !groups.isEmpty
        else {
            if [report.response, report.error, report.message].compactMap({ $0 }).contains(where: isAuthMessage) {
                throw ProviderError.loginExpired
            }
            if report.status != "SUCCESS" {
                throw ProviderError.unexpectedFormat("status not SUCCESS")
            }
            if report.command?.name != "usage" {
                throw ProviderError.unexpectedFormat("missing usage command")
            }
            throw ProviderError.unexpectedFormat("missing usage groups")
        }

        var windows: [LimitWindow] = []
        for group in groups {
            let isGemini = group.name.lowercased().hasPrefix("gemini")
            let prefix = isGemini ? nil : "third-party"
            let label = isGemini ? nil : "Claude & GPT"
            for bucket in group.buckets ?? [] {
                // Only an extra limit can go missing without a word.
                if isGemini, !bucket.isReadable { throw ProviderError.unexpectedFormat("missing usage limits") }
                guard bucket.isReadable, let fraction = bucket.remainingFraction else { continue }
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
        guard !windows.isEmpty else { throw ProviderError.unexpectedFormat("missing usage limits") }
        // Gemini first, 5-hour before weekly, like the other cards.
        windows = windows.inOrder { a, b in
            if a.isModelSpecific != b.isModelSpecific { return !a.isModelSpecific }
            return (a.durationSeconds ?? .max) < (b.durationSeconds ?? .max)
        }
        return ProviderSnapshot(provider: .antigravity, plan: nil, windows: windows, source: .cliProcess, fetchedAt: now)
    }

    // MARK: Process

    static let maxOutput = 1 << 20
    private static let maxStatusOutput = 4096
    private static let maxSignInURLBytes = 8192

    /// Holds a child process group leader so watchdogs and cancellation never signal a recycled PID.
    private final class ProcessGuard: @unchecked Sendable {
        private let lock = NSLock()
        private var pid: pid_t?
        private var killed = false

        var wasKilled: Bool { lock.withLock { killed } }

        func register(_ pid: pid_t) {
            lock.withLock {
                if killed {
                    _ = kill(-pid, SIGKILL)
                } else {
                    self.pid = pid
                }
            }
        }

        func killGroup() {
            lock.withLock {
                killed = true
                if let pid { _ = kill(-pid, SIGKILL) }
            }
        }

        func finish() {
            lock.withLock {
                if let pid { _ = kill(-pid, SIGKILL) }
                pid = nil
            }
        }
    }

    private struct RunResult {
        var exited: Bool
        var status: Int32
        var output: Data
        var truncated: Bool
    }

    /// Runs `agy login --status` first (guarded so it can never open a browser) to fail fast when
    /// signed out, then runs `/usage` in a private empty directory with the same fake `open` first
    /// in PATH, logging off, stdin closed, and a process-group watchdog.
    static func runUsage(executable: String, timeout: TimeInterval = 45) throws -> Data {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("headroom-agy-\(UUID().uuidString)", isDirectory: true)
        let workDir = root.appendingPathComponent("work", isDirectory: true)
        let guardDir = root.appendingPathComponent("bin", isDirectory: true)
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: workDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: guardDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // Putting a fake `open` first in PATH guarantees a reading never launches a browser.
            try fm.createSymbolicLink(
                atPath: guardDir.appendingPathComponent("open").path,
                withDestinationPath: "/usr/bin/false")
        } catch {
            try? fm.removeItem(at: root)
            throw ProviderError.cliFailed("agy workdir failed")
        }
        defer { try? fm.removeItem(at: root) }

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = guardDir.path + ":" + Paths.cliPATH(inherited: env["PATH"])

        let deadline = Date().addingTimeInterval(timeout)

        // Check login status first so signed-out accounts fail in ~0.4 s without starting /usage.
        let statusTimeout = min(5, max(0.2, timeout / 2))
        if let statusResult = try? runProcess(
            executable: executable,
            arguments: ["login", "--status"],
            environment: env,
            cwd: workDir,
            timeout: statusTimeout,
            maxBytes: maxStatusOutput,
            mergeStderr: true,
            drainPastLimit: true)
        {
            if statusResult.exited, statusResult.status == 1, !isUnsupportedStatusOutput(statusResult.output) {
                throw ProviderError.loginExpired
            }
        }

        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else {
            throw ProviderError.cliFailed("agy timed out")
        }

        let usageResult = try runProcess(
            executable: executable,
            arguments: ["-p", "/usage", "--output-format", "json", "--log-file", "/dev/null"],
            environment: env,
            cwd: workDir,
            timeout: remaining,
            maxBytes: maxOutput,
            mergeStderr: false,
            drainPastLimit: false)
        guard !usageResult.truncated else { throw ProviderError.unexpectedFormat("agy output too large") }
        guard usageResult.exited else { throw ProviderError.cliFailed("agy timed out") }
        guard !usageResult.output.isEmpty else {
            throw ProviderError.cliFailed(usageResult.status == 0 ? "agy empty output" : "agy exit \(usageResult.status)")
        }
        return usageResult.output
    }

    /// Older `agy` releases that don't know `login --status` print an option/command error and may
    /// exit 1; fall through to `/usage` (which is still browser-guarded) instead of assuming signed out.
    private static func isUnsupportedStatusOutput(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        let text = String(decoding: data, as: UTF8.self).lowercased()
        let hints = ["unknown option", "unknown flag", "unknown command", "unrecognized", "unexpected argument", "invalid option", "usage:"]
        return hints.contains(where: text.contains)
    }

    /// Accepts only `https://accounts.google.com/...` with no userinfo, port or control bytes.
    static func validatedSignInURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n"))
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxSignInURLBytes else { return nil }
        guard trimmed.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value != 0x7F }) else { return nil }
        guard let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "accounts.google.com",
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.path.hasPrefix("/"),
              let url = components.url
        else { return nil }
        return url
    }

    /// Runs `agy login` with stdin closed, output discarded, a 3 minute limit, and a private fake
    /// `open` that hands the Google sign-in URL back via an in-memory FIFO instead of opening a
    /// browser itself. Kills its process group when done.
    static func signIn(
        executable: String? = nil,
        timeout: TimeInterval = 180,
        onURL: @escaping @Sendable (URL) -> Void = { _ in }
    ) async -> Bool {
        guard let executable = executable ?? locate() else { return false }
        let procGuard = ProcessGuard()
        return await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                runSignIn(executable: executable, timeout: timeout, procGuard: procGuard, onURL: onURL)
            }.value
        } onCancel: {
            procGuard.killGroup()
        }
    }

    private static func runSignIn(
        executable: String,
        timeout: TimeInterval,
        procGuard: ProcessGuard,
        onURL: @escaping @Sendable (URL) -> Void
    ) -> Bool {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("headroom-agy-\(UUID().uuidString)", isDirectory: true)
        let workDir = root.appendingPathComponent("work", isDirectory: true)
        let guardDir = root.appendingPathComponent("bin", isDirectory: true)
        let fifoURL = root.appendingPathComponent("open.fifo")
        let openScript = guardDir.appendingPathComponent("open")

        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: workDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: guardDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard mkfifo(fifoURL.path, 0o600) == 0 else {
                try? fm.removeItem(at: root)
                return false
            }
            let escapedFIFO = fifoURL.path.replacingOccurrences(of: "'", with: "'\\''")
            let script = """
            #!/bin/sh
            for arg in "$@"; do
              case "$arg" in
                https://accounts.google.com/*)
                  printf '%s\\n' "$arg" > '\(escapedFIFO)'
                  exit 0
                  ;;
              esac
            done
            exit 0
            """
            try script.write(to: openScript, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: openScript.path)
        } catch {
            try? fm.removeItem(at: root)
            return false
        }
        defer { try? fm.removeItem(at: root) }

        // Keep both ends open in the parent so the reader blocks at 0% CPU until `open` writes,
        // and gets clean EOF once the child group ends and we close keepAliveWriteFD.
        let readFD = open(fifoURL.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard readFD >= 0 else { return false }
        let keepAliveWriteFD = open(fifoURL.path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
        guard keepAliveWriteFD >= 0 else {
            _ = close(readFD)
            return false
        }
        let flags = fcntl(readFD, F_GETFL)
        if flags >= 0 { _ = fcntl(readFD, F_SETFL, flags & ~O_NONBLOCK) }

        let readerDone = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            defer { readerDone.signal() }
            var buf = [UInt8](repeating: 0, count: 4096)
            var line: [UInt8] = []
            func emit() {
                defer { line.removeAll(keepingCapacity: true) }
                guard !line.isEmpty, line.count <= maxSignInURLBytes, !procGuard.wasKilled else { return }
                let raw = String(decoding: line, as: UTF8.self)
                if let url = validatedSignInURL(raw) { onURL(url) }
            }
            while true {
                let n = read(readFD, &buf, buf.count)
                if n > 0 {
                    for i in 0..<n {
                        let b = buf[i]
                        if b == 0x0A {
                            emit()
                        } else if line.count <= maxSignInURLBytes {
                            line.append(b)
                        }
                    }
                } else if n == 0 {
                    emit()
                    break
                } else if errno != EINTR {
                    break
                }
            }
        }

        var writeFDClosed = false
        func finishFIFO() {
            if !writeFDClosed {
                writeFDClosed = true
                _ = close(keepAliveWriteFD)
            }
            readerDone.wait()
            _ = close(readFD)
        }

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = guardDir.path + ":" + Paths.cliPATH(inherited: env["PATH"])

        guard let pid = spawnInOwnGroup(
            executable: executable,
            arguments: ["login"],
            environment: env,
            cwd: workDir,
            stdoutFD: nil,
            stderrFD: nil)
        else {
            finishFIFO()
            return false
        }
        procGuard.register(pid)

        let watchdog = DispatchWorkItem { procGuard.killGroup() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)

        let status = waitForExit(pid)
        watchdog.cancel()
        procGuard.finish()
        finishFIFO()

        let exitedNormally = (status & 0x7F) == 0
        let exitCode = (status >> 8) & 0xFF
        return exitedNormally && exitCode == 0 && !procGuard.wasKilled
    }

    private static func runProcess(
        executable: String,
        arguments: [String],
        environment: [String: String],
        cwd: URL,
        timeout: TimeInterval,
        maxBytes: Int,
        mergeStderr: Bool,
        drainPastLimit: Bool
    ) throws -> RunResult {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { throw ProviderError.cliFailed("agy pipe failed") }
        _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(fds[1], F_SETFD, FD_CLOEXEC)

        guard let pid = spawnInOwnGroup(
            executable: executable,
            arguments: arguments,
            environment: environment,
            cwd: cwd,
            stdoutFD: fds[1],
            stderrFD: mergeStderr ? fds[1] : nil)
        else {
            _ = close(fds[0])
            _ = close(fds[1])
            throw ProviderError.cliFailed("agy launch failed")
        }
        _ = close(fds[1])

        let procGuard = ProcessGuard()
        procGuard.register(pid)
        let watchdog = DispatchWorkItem { procGuard.killGroup() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)

        var output = Data()
        var truncated = false
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = read(fds[0], &buf, buf.count)
            if n > 0 {
                if output.count <= maxBytes {
                    let take = min(n, maxBytes + 1 - output.count)
                    output.append(buf, count: take)
                    if output.count > maxBytes {
                        truncated = true
                        if !drainPastLimit {
                            procGuard.killGroup()
                            break
                        }
                    }
                }
            } else if n == 0 {
                break
            } else if errno != EINTR {
                break
            }
        }
        _ = close(fds[0])

        let status = waitForExit(pid)
        watchdog.cancel()
        procGuard.finish()

        let exitedNormally = (status & 0x7F) == 0
        let exitCode = (status >> 8) & 0xFF
        return RunResult(exited: exitedNormally, status: exitCode, output: output, truncated: truncated)
    }

    private static func spawnInOwnGroup(
        executable: String,
        arguments: [String],
        environment: [String: String],
        cwd: URL,
        stdoutFD: Int32?,
        stderrFD: Int32?
    ) -> pid_t? {
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }

        guard posix_spawn_file_actions_addchdir_np(&actions, cwd.path) == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0
        else { return nil }

        if let stdoutFD {
            guard posix_spawn_file_actions_adddup2(&actions, stdoutFD, STDOUT_FILENO) == 0 else { return nil }
        } else {
            guard posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0 else { return nil }
        }

        if let stderrFD {
            guard posix_spawn_file_actions_adddup2(&actions, stderrFD, STDERR_FILENO) == 0 else { return nil }
        } else {
            guard posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0 else { return nil }
        }

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attr) }
        // Own process group so watchdogs and cleanup kill every descendant too.
        guard posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawnattr_setpgroup(&attr, 0) == 0
        else { return nil }

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        defer { for p in argv { free(p) } }
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for p in envp { free(p) } }

        var pid: pid_t = 0
        guard posix_spawn(&pid, executable, &actions, &attr, argv, envp) == 0 else { return nil }
        return pid
    }

    private static func waitForExit(_ pid: pid_t) -> Int32 {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            if errno != EINTR { return -1 }
        }
        return status
    }
}
