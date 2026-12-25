import Foundation
@testable import UsageCore
import Testing

// MARK: Antigravity (agy /usage report)

private let agyReport = #"""
{"conversation_id":"","status":"SUCCESS","response":"…","command":{"name":"usage","data":{"groups":[
 {"name":"Gemini Models","buckets":[
  {"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.8,"reset_time":"2026-10-07T11:50:26Z"},
  {"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.25,"reset_time":"2026-09-30T16:50:26Z"}]},
 {"name":"Claude and GPT models","buckets":[
  {"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1,"reset_time":"2026-10-07T11:50:26Z"},
  {"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.5}]}]}}}
"""#

@Test func mapsAntigravityUsageReport() throws {
    let s = try AntigravityCLI.snapshot(fromUsageReport: Data(agyReport.utf8))
    #expect(s.provider == .antigravity)
    #expect(s.source == .cliProcess)
    #expect(s.windows.map(\.id) == ["session", "weekly", "third-party-session", "third-party-weekly"])
    #expect(s.windows[0].kind == .session && !s.windows[0].isModelSpecific)
    #expect(s.windows[0].remainingPercent == 25)
    #expect(s.windows[1].remainingPercent == 80)
    #expect(s.windows[2].title == "Claude & GPT 5-hour" && s.windows[2].isModelSpecific)
    #expect(s.windows[2].resetsAt == nil)
    #expect(s.windows[1].resetsAt == parseISODate("2026-10-07T11:50:26Z"))
}

@Test func antigravityFailureIsNotASnapshot() {
    let signedOut = #"{"status":"ERROR","response":"Please sign in to continue"}"#
    #expect(throws: ProviderError.loginExpired) { try AntigravityCLI.snapshot(fromUsageReport: Data(signedOut.utf8)) }
    #expect(throws: ProviderError.self) { try AntigravityCLI.snapshot(fromUsageReport: Data("not json".utf8)) }
}

@Test func aChangedAntigravityFormatIsNotABlankReading() throws {
    func windows(_ groups: String) throws -> [String] {
        let json = #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":["# + groups + "]}}}"
        return try AntigravityCLI.snapshot(fromUsageReport: Data(json.utf8)).windows.map(\.id)
    }
    let good = #"{"window":"5h","remaining_fraction":0.8}"#
    let changed = [
        #"{"name":"Gemini Models","buckets":[{"window":"5h","remaining":0.8},{"window":"weekly","remaining_fraction":null}]}"#,
        #"{"name":"Gemini Models","buckets":[]},{"name":"Claude and GPT models"}"#,
        #"{"name":"Gemini Models","buckets":[{"window":"5h","remaining_fraction":"80%"}]}"#,
        #"{"name":"Claude and GPT models","buckets":[{"window":"5h","remaining_fraction":"80%"}]}"#,
        // A main limit is missing.
        #"{"name":"Gemini Models","buckets":[{"window":"weekly","remaining_fraction":"80%"},"# + good + "]}",
    ]
    for groups in changed {
        #expect(throws: ProviderError.unexpectedFormat("missing usage limits"), "\(groups)") { try windows(groups) }
    }

    // One that can't be read doesn't hide the rest.
    #expect(try windows(#"{"name":"Gemini Models","buckets":[{"window":"weekly"},"# + good + "]}") == ["session"])
    #expect(try windows(#"{"buckets":[{"window":"5h","remaining_fraction":"80%"},{"window":7}],"name":"Claude and GPT models"},{"name":"Gemini Models","buckets":["# + good + "]}") == ["session"])
}

@Test func safeStorageSeparatesKeysByServiceAndAccount() {
    let cache = SafeStorage.Cache()
    let password = Data("password".utf8)
    var reads: [String] = []
    func key(_ service: String, _ account: String) -> Data? {
        SafeStorage.key(service: service, account: account, readPassword: { _, account in
            reads.append(account)
            return account == "Denied" ? nil : password
        }, cache: cache)
    }
    for _ in 0..<2 {
        #expect(key("Browser Safe Storage", "Denied") == nil)
        #expect(key("Chrome Safe Storage", "Chrome") != nil)
        #expect(key("Browser Safe Storage", "Other") != nil)
    }
    #expect(reads == ["Denied", "Chrome", "Other"])
}

private func withFakeAgy(_ body: String, test: (String, URL) async throws -> Void) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("headroom-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let script = root.appendingPathComponent("agy")
    try "#!/bin/sh\n\(body)\n".write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    try await test(script.path, root)
}

@Test func antigravityUsageBlocksBrowserWithFakeOpen() async throws {
    try await withFakeAgy("""
    log="$0.log"
    open_path="$(command -v open)"
    open_target="$(readlink "$open_path" || true)"
    open https://accounts.google.com/should-not-open
    open_rc=$?
    echo "$1|$open_path|$open_target|$open_rc" >> "$log"
    if [ "$1" = "login" ]; then exit 0; fi
    printf '%s' '\(agyReport.replacingOccurrences(of: "\n", with: ""))'
    """) { executable, root in
        let data = try AntigravityCLI.runUsage(executable: executable, timeout: 5)
        let snap = try AntigravityCLI.snapshot(fromUsageReport: data)
        #expect(snap.windows.count == 4)

        let lines = try String(contentsOf: root.appendingPathComponent("agy.log"), encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        #expect(lines.count == 2)
        for line in lines {
            let parts = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            #expect(parts.count == 4)
            #expect(parts[1].contains("headroom-agy-"))
            #expect(parts[1] != "/usr/bin/open")
            #expect(parts[2] == "/usr/bin/false")
            #expect(parts[3] == "1")
            // The private temp dir must be cleaned up after the run.
            #expect(!FileManager.default.fileExists(atPath: parts[1]))
        }
    }
}

@Test func antigravityLoginStatusSignedOutSkipsUsage() async throws {
    try await withFakeAgy("""
    echo "$*" >> "$0.log"
    if [ "$1" = "login" ] && [ "$2" = "--status" ]; then
      exit 1
    fi
    echo "USAGE_SHOULD_NOT_RUN"
    exit 0
    """) { executable, root in
        #expect(throws: ProviderError.loginExpired) {
            _ = try AntigravityCLI.runUsage(executable: executable, timeout: 5)
        }
        let log = try String(contentsOf: root.appendingPathComponent("agy.log"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(log == "login --status")
    }
}

@Test func antigravityOldCLIWithoutStatusFallsThroughToUsage() async throws {
    // Case 1: old CLI exits 2 for unknown --status flag.
    try await withFakeAgy("""
    if [ "$1" = "login" ] && [ "$2" = "--status" ]; then
      echo "unknown flag --status" >&2
      exit 2
    fi
    open_path="$(command -v open)"
    echo "$open_path" > "$0.open"
    printf '%s' '\(agyReport.replacingOccurrences(of: "\n", with: ""))'
    """) { executable, root in
        let data = try AntigravityCLI.runUsage(executable: executable, timeout: 5)
        let snap = try AntigravityCLI.snapshot(fromUsageReport: data)
        #expect(snap.windows.count == 4)
        let openPath = try String(contentsOf: root.appendingPathComponent("agy.open"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(openPath.contains("headroom-agy-") && openPath != "/usr/bin/open")
    }

    // Case 2: old CLI exits 1 with an unknown-option message.
    try await withFakeAgy("""
    if [ "$1" = "login" ] && [ "$2" = "--status" ]; then
      echo "error: unknown option '--status'" >&2
      exit 1
    fi
    printf '%s' '\(agyReport.replacingOccurrences(of: "\n", with: ""))'
    """) { executable, _ in
        let data = try AntigravityCLI.runUsage(executable: executable, timeout: 5)
        let snap = try AntigravityCLI.snapshot(fromUsageReport: data)
        #expect(snap.windows.count == 4)
    }
}

@Test func antigravityAuthErrorReportsMapToLoginExpired() {
    let authPayloads = [
        #"{"status":"ERROR","response":"authentication failed or timed out"}"#,
        #"{"status":"ERROR","response":"Authentication required"}"#,
        #"{"status":"ERROR","error":"authentication failed or timed out"}"#,
        #"{"status":"ERROR","error":{"type":"AUTH","message":"Authentication required"}}"#,
        #"{"status":"ERROR","message":"Authentication required"}"#,
        "Authentication required\n",
    ]
    for payload in authPayloads {
        #expect(throws: ProviderError.loginExpired) {
            try AntigravityCLI.snapshot(fromUsageReport: Data(payload.utf8))
        }
    }
    let otherError = #"{"status":"ERROR","response":"internal server error"}"#
    #expect(throws: ProviderError.unexpectedFormat("status not SUCCESS")) {
        try AntigravityCLI.snapshot(fromUsageReport: Data(otherError.utf8))
    }
}

@Test func antigravityValidatedSignInURLAcceptsOnlyGoogleAccountsHTTPS() {
    let valid = "https://accounts.google.com/o/oauth2/v2/auth?client_id=test&redirect_uri=http%3A%2F%2F127.0.0.1%3A9999"
    #expect(AntigravityCLI.validatedSignInURL(valid)?.absoluteString == valid)
    #expect(AntigravityCLI.validatedSignInURL("  \(valid)\r\n")?.absoluteString == valid)

    let rejected = [
        "",
        "http://accounts.google.com/o/oauth2/auth",
        "https://accounts.google.com.evil.example/o/oauth2/auth",
        "https://evil.example/https://accounts.google.com/o/oauth2/auth",
        "https://accounts.google.com@evil.example/o/oauth2/auth",
        "https://accounts.google.com:8443/o/oauth2/auth",
        "https://accounts.google.com?only=query",
        "file:///etc/passwd",
        "https://accounts.google.com/auth\ninjected",
    ]
    for raw in rejected {
        #expect(AntigravityCLI.validatedSignInURL(raw) == nil)
    }
}

@Test func antigravitySignInCapturesGoogleURLAndHandlesFailureAndTimeout() async throws {
    let googleURL = "https://accounts.google.com/o/oauth2/v2/auth?state=synthetic"

    // Success: fake open intercepts the URL, rejects non-Google URLs, never runs /usr/bin/open.
    try await withFakeAgy("""
    open_path="$(command -v open)"
    echo "$1|$open_path" > "$0.log"
    open "https://evil.example/not-google"
    open "\(googleURL)"
    exit 0
    """) { executable, root in
        final class URLCollector: @unchecked Sendable {
            let lock = NSLock()
            var urls: [URL] = []
            func append(_ u: URL) { lock.withLock { urls.append(u) } }
            func all() -> [URL] { lock.withLock { urls } }
        }
        let collector = URLCollector()
        let ok = await AntigravityCLI.signIn(executable: executable, timeout: 5) { collector.append($0) }
        #expect(ok)
        #expect(collector.all().map(\.absoluteString) == [googleURL])
        let parts = try String(contentsOf: root.appendingPathComponent("agy.log"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "|")
            .map(String.init)
        #expect(parts == ["login", parts[1]])
        #expect(parts[1].contains("headroom-agy-") && parts[1] != "/usr/bin/open")
        #expect(!FileManager.default.fileExists(atPath: parts[1]))
    }

    // Failure: non-zero exit returns false.
    try await withFakeAgy("exit 1") { executable, _ in
        let ok = await AntigravityCLI.signIn(executable: executable, timeout: 5)
        #expect(!ok)
    }

    // Timeout: kills the entire process group including a background child, returns false promptly.
    try await withFakeAgy("""
    trap '' TERM
    echo $$ > "$0.pid"
    /bin/sleep 4 &
    echo $! > "$0.childpid"
    wait
    """) { executable, root in
        let start = Date()
        let ok = await AntigravityCLI.signIn(executable: executable, timeout: 2)
        #expect(!ok)
        #expect(Date().timeIntervalSince(start) < 3)
        let pid = try #require(Int32(String(contentsOf: root.appendingPathComponent("agy.pid"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        let childPID = try #require(Int32(String(contentsOf: root.appendingPathComponent("agy.childpid"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(pid, 0) == -1)
        #expect(kill(childPID, 0) == -1)
    }
}
