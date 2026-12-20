import Foundation
import os
import Testing
@testable import UsageCore

// The fixtures have real shapes. `liveEnded` is what api.github.com answers for an ended
// subscription. The others are what users of CodexBar posted from live accounts (#2593, #1258,
// #690), or follow the Copilot SDK's types and VS Code's `parseQuotas`.

private let liveEnded = #"""
{"id":1,"login":"someone","access_type_sku":"subscription_ended","assigned_date":null,"can_signup_for_limited":true,
 "chat_enabled":false,"cli_enabled":false,"copilot_plan":"individual","organization_list":[],
 "endpoints":{"api":"https://api.individual.githubcopilot.com"},"can_upgrade_plan":false,"te":false}
"""#

/// CodexBar #2593: a Business seat billed by tokens.
private let businessCredits = #"""
{"copilot_plan":"business","access_type_sku":"copilot_for_business_seat_quota","token_based_billing":true,
 "quota_reset_date":"2026-09-01","quota_snapshots":{
 "premium_interactions":{"unlimited":true,"entitlement":0,"remaining":0,"percent_remaining":100.0,"quota_remaining":0.0,
   "credits_used":31,"token_based_billing":true,"overage_permitted":true},
 "chat":{"unlimited":true,"entitlement":0,"credits_used":0},"completions":{"unlimited":true,"entitlement":0,"credits_used":0}}}
"""#

/// CodexBar #1258: the same seat before `unlimited` and `credits_used` were sent.
private let businessBlank = #"""
{"copilot_plan":"business","access_type_sku":"copilot_for_business_seat_quota","token_based_billing":true,
 "quota_snapshots":{"chat":{"entitlement":0,"remaining":0,"percent_remaining":100},
 "completions":{"entitlement":0,"remaining":0,"percent_remaining":100},
 "premium_interactions":{"entitlement":0,"remaining":0,"percent_remaining":100}}}
"""#

/// CodexBar #690: live numbers from a Pro+ account.
private let proPlus = #"""
{"copilot_plan":"individual_pro","access_type_sku":"monthly_subscriber_quota","assigned_date":"2026-03-22T16:03:34-07:00",
 "quota_reset_date":"2026-05-01","quota_reset_date_utc":"2026-05-01T00:00:00.000Z","quota_snapshots":{
 "chat":{"entitlement":0,"percent_remaining":100.0,"remaining":0,"unlimited":true,"quota_id":"chat"},
 "completions":{"entitlement":0,"percent_remaining":100.0,"remaining":0,"unlimited":true,"quota_id":"completions"},
 "premium_interactions":{"entitlement":1500,"remaining":1139,"percent_remaining":75.9,"unlimited":false,"overage_permitted":true,
   "credits_used":0,"quota_id":"premium_interactions"}}}
"""#

private let legacyFree = #"""
{"copilot_plan":"individual","access_type_sku":"free_limited_copilot","limited_user_reset_date":"2026-12-01",
 "monthly_quotas":{"chat":500,"completions":4000},"limited_user_quotas":{"chat":125,"completions":3000}}
"""#

/// The shape Copilot CLI 1.x writes.
private let cliConfig = #"""
// User settings belong in settings.json.
// This file is managed automatically.
{
  "firstLaunchAt": "2026-11-02T08:35:18.630Z",
  "loggedInUsers": [
    {
      "host": "https://github.com",
      "login": "cli-user",
      "kind": "proxima"
    }
  ],
  "lastLoggedInUser": {
    "host": "https://github.com",
    "login": "cli-user"
  }
}
"""#

/// The shape Copilot CLI 0.0.x wrote.
private let olderCLIConfig = #"""
{"banner":"never","last_logged_in_user":{"host":"https://github.com","login":"cli-user"},
 "logged_in_users":[{"host":"https://github.com","login":"cli-user"}]}
"""#

/// The shape of `gh`'s file.
private let ghHosts = """
github.com:
    git_protocol: https
    users:
        gh-active:
            oauth_token: gho_secret
        Cli-User:
    user: gh-active
    oauth_token: gho_secret
acme.ghe.com:
    users:
        other:
    user: other
"""

private final class CopilotCalls: Sendable {
    private let calls = OSAllocatedUnfairLock(initialState: [String]())
    func add(_ call: String) { calls.withLock { $0.append(call) } }
    var all: [String] { calls.withLock { $0 } }
}

private final class CopilotAnswers: Sendable {
    private let answers: OSAllocatedUnfairLock<[String?]>
    init(_ answers: [String?]) { self.answers = OSAllocatedUnfairLock(initialState: answers) }
    func next() -> String? { answers.withLock { $0.removeFirst() } }
}

/// Folders of its own for all three sources. Its logins never run a program.
private struct CopilotFixture {
    let dir: URL
    var cli: URL { dir.appendingPathComponent("copilot") }
    var editor: URL { dir.appendingPathComponent("editor") }
    var gh: URL { dir.appendingPathComponent("gh") }

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("headroom-copilot-\(UUID().uuidString)")
        for folder in [cli, editor, gh] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    }

    func remove() { try? FileManager.default.removeItem(at: dir) }

    func write(_ text: String, _ folder: URL, _ name: String) throws {
        try text.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    func logins(
        gh: @escaping @Sendable (String, String?) -> String? = { _, _ in nil },
        keychain: @escaping @Sendable (String) -> String? = { _ in nil }) -> CopilotLogins
    {
        CopilotLogins(cliHome: cli, editorConfig: editor, ghConfig: self.gh, gh: gh, keychain: keychain)
    }
}

private final class CopilotServer: URLProtocol, @unchecked Sendable {
    static let hosts = OSAllocatedUnfairLock(initialState: Set<String>())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    /// The token picks the answer. A request that isn't what GitHub's clients send is a 400.
    override func startLoading() {
        let url = request.url!
        let host = url.host ?? ""
        Self.hosts.withLock { _ = $0.insert(host) }
        let token = request.value(forHTTPHeaderField: "Authorization") ?? ""
        let valid = request.httpMethod == "GET" && url.path == "/copilot_internal/user" && url.query == nil
            && token.hasPrefix("Bearer ") && request.value(forHTTPHeaderField: "User-Agent") == "Headroom"
            && request.value(forHTTPHeaderField: "Cookie") == nil
        var status = 200
        var headers: [String: String] = [:]
        var body = proPlus
        switch String(token.dropFirst(7)) {
        case _ where !valid: status = 400; body = ""
        case "bad": status = 401; body = #"{"message":"Bad credentials","status":"401"}"#
        case "limited": status = 403; body = #"{"message":"API rate limit exceeded for user ID 1."}"#
        case "secondary":
            status = 403
            headers["Retry-After"] = "60"
            body = #"{"message":"You have exceeded a secondary Rate Limit."}"#
        case "sso": status = 403; body = #"{"message":"Resource protected by organization SAML enforcement."}"#
        case "none": status = 404; body = #"{"message":"Not Found"}"#
        case "busy": status = 429; headers["Retry-After"] = "120"; body = ""
        case "down": status = 500; body = "oops"
        case "html": body = "<html></html>"
        default: break
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite struct CopilotTests {
    private func snapshot(_ json: String) throws -> ProviderSnapshot {
        try CopilotUsageAPI.snapshot(from: try CopilotUsageAPI.decode(Data(json.utf8)))
    }

    private func fetch(token: String, host: String = "https://github.com") async throws -> ProviderSnapshot {
        let f = try CopilotFixture()
        defer { f.remove() }
        let tokens = String(decoding: try JSONSerialization.data(withJSONObject: ["\(host):me": token]), as: UTF8.self)
        try f.write(#"{"last_logged_in_user":{"host":"\#(host)","login":"me"},"copilot_tokens":\#(tokens)}"#, f.cli, "config.json")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CopilotServer.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        return try await CopilotProvider(logins: f.logins(), session: session).fetch()
    }

    // MARK: Reading the report

    @Test func aPaidPlanShowsItsPremiumShareAndSkipsWhatsUnlimited() throws {
        let s = try snapshot(proPlus)
        #expect(s.provider == .copilot)
        #expect(s.plan == "Pro+")
        #expect(s.source == .cli)
        #expect(s.windows.map(\.id) == ["premium"])
        let premium = try #require(s.windows.first)
        #expect(premium.title == "Premium")
        #expect(abs(premium.usedPercent - 24.1) < 0.001)
        #expect(premium.resetsAt == parseISODate("2026-05-01T00:00:00Z"))
        #expect(premium.durationSeconds == 30 * 86400)
    }

    @Test func windowsKeepTheirOrder() throws {
        let s = try snapshot(#"""
        {"copilot_plan":"individual","quota_snapshots":{
         "completions":{"entitlement":100,"percent_remaining":10},
         "chat":{"entitlement":100,"percent_remaining":20},
         "premium_interactions":{"entitlement":100,"percent_remaining":30}}}
        """#)
        #expect(s.windows.map(\.id) == ["premium", "chat", "completions"])
        #expect(s.windows.map(\.title) == ["Premium", "Chat", "Completions"])
        #expect(s.windows.map(\.usedPercent) == [70, 80, 90])
    }

    @Test func aMonthIsAsLongAsTheCalendarSays() throws {
        for (reset, days) in [("2026-03-01", 28), ("2028-03-01", 29), ("2026-05-01", 30), ("2026-04-01", 31)] {
            let s = try snapshot(#"{"quota_reset_date":"\#(reset)","quota_snapshots":{"chat":{"entitlement":10,"percent_remaining":5}}}"#)
            #expect(s.windows.first?.durationSeconds == days * 86400, "\(reset)")
        }
        let unknown = try snapshot(#"{"quota_snapshots":{"chat":{"entitlement":10,"percent_remaining":5}}}"#)
        #expect(unknown.windows.first?.resetsAt == nil)
        #expect(unknown.windows.first?.durationSeconds == nil)
    }

    @Test func aSeatWithNoShareToReportIsUnlimited() {
        for json in [
            businessCredits, businessBlank,
            #"{"copilot_plan":"individual","quota_snapshots":{"chat":{"entitlement":-1,"percent_remaining":100}}}"#,
            #"{"copilot_plan":"individual","token_based_billing":true,"quota_snapshots":null}"#,
            // An explicitly unlimited snapshot beats the legacy counts.
            #"""
            {"copilot_plan":"individual","monthly_quotas":{"chat":500},"limited_user_quotas":{"chat":100},
             "quota_snapshots":{"chat":{"unlimited":true,"entitlement":0}}}
            """#,
        ] {
            #expect(throws: ProviderError.noPlan("unlimited"), "\(json)") { try snapshot(json) }
        }
    }

    @Test func anEndedSubscriptionSaysSo() {
        #expect(throws: ProviderError.noPlan("subscription ended")) { try snapshot(liveEnded) }
    }

    @Test func anAccountWithoutAPlanSaysSo() {
        for json in [#"{"can_signup_for_limited":true,"copilot_plan":"individual"}"#, "{}"] {
            #expect(throws: ProviderError.noPlan("no copilot plan"), "\(json)") { try snapshot(json) }
        }
    }

    @Test func olderFreeAccountsReportWhatsLeftOfTheMonth() throws {
        let s = try snapshot(legacyFree)
        #expect(s.plan == "Free")
        #expect(s.windows.map(\.id) == ["chat", "completions"])
        #expect(s.windows.map(\.usedPercent) == [75, 25])
        #expect(s.windows[0].resetsAt == parseISODate("2026-12-01T00:00:00Z"))
    }

    @Test func freePremiumWithNoEntitlementIsLeftOut() throws {
        let s = try snapshot(#"""
        {"access_type_sku":"free_limited_copilot","quota_reset_date_utc":"2026-12-01T00:00:00.000Z","quota_snapshots":{
         "premium_interactions":{"entitlement":0,"percent_remaining":0,"remaining":0,"unlimited":false},
         "chat":{"entitlement":500,"percent_remaining":80,"remaining":400,"unlimited":false}}}
        """#)
        #expect(s.windows.map(\.id) == ["chat"])
        #expect(s.windows[0].usedPercent == 20)
    }

    @Test func tokenBilledAllowanceIsCalledAICreditsAndIgnoresHasQuota() throws {
        // Under token billing `has_quota` is always false, so it can't mean used up.
        let s = try snapshot(#"""
        {"copilot_plan":"individual","token_based_billing":true,"quota_reset_date_utc":"2026-12-01T00:00:00.000Z","quota_snapshots":{
         "premium_interactions":{"entitlement":1000,"remaining":600,"percent_remaining":60,"has_quota":false,"credits_used":400}}}
        """#)
        let window = try #require(s.windows.first)
        #expect(window.title == "AI Credits")
        #expect(window.usedPercent == 40)
    }

    @Test func overageStaysAtAllUsedAndOddNumbersAreSafe() throws {
        let s = try snapshot(#"""
        {"copilot_plan":"individual","quota_snapshots":{
         "premium_interactions":{"entitlement":300,"remaining":-75,"percent_remaining":-25,"overage_count":75,"overage_permitted":true},
         "chat":{"entitlement":-1,"percent_remaining":100},
         "completions":{"entitlement":"2000","remaining":"500"}}}
        """#)
        #expect(s.windows.map(\.id) == ["premium", "completions"])
        #expect(s.windows.map(\.usedPercent) == [100, 75])
    }

    @Test func aNullOrBrokenQuotaLosesOnlyItself() throws {
        let s = try snapshot(#"""
        {"copilot_plan":"individual","monthly_quotas":{"chat":null},"limited_user_quotas":{"chat":null},"quota_snapshots":{
         "chat":null,"completions":7,"premium_interactions":{"entitlement":300,"percent_remaining":50}}}
        """#)
        #expect(s.windows.map(\.id) == ["premium"])
    }

    @Test func aWrongTypeInOneFieldDoesntLoseTheReport() throws {
        let s = try snapshot(#"""
        {"copilot_plan":"individual","quota_snapshots":{
         "premium_interactions":{"entitlement":300,"percent_remaining":50,"credits_used":{"a":1},"quota_reset_at":"soon"}}}
        """#)
        #expect(s.windows.first?.usedPercent == 50)
    }

    @Test func aSnapshotsOwnResetWinsThenUTCThenTheDay() throws {
        func reset(_ extra: String, _ snapshotExtra: String = "") throws -> Date? {
            try snapshot(#"{"copilot_plan":"individual",\#(extra)"quota_snapshots":{"premium_interactions":{\#(snapshotExtra)"entitlement":10,"percent_remaining":5}}}"#)
                .windows.first?.resetsAt
        }
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(try reset(#""quota_reset_date_utc":"2026-12-01T00:00:00.000Z","#, #""quota_reset_at":1800000000,"#) == at)
        #expect(try reset(#""quota_reset_date_utc":"2026-12-01T00:00:00.000Z","quota_reset_date":"2026-11-15","#) == parseISODate("2026-12-01T00:00:00Z"))
        #expect(try reset(#""quota_reset_date":"2026-11-15","#) == parseISODate("2026-11-15T00:00:00Z"))
        #expect(try reset(#""quota_reset_date":"soon","#) == nil)
        #expect(try reset("") == nil)
    }

    @Test func plansHaveTheNamesGitHubSells() throws {
        func plan(_ plan: String, sku: String = "x") throws -> String? {
            try snapshot(#"{"copilot_plan":"\#(plan)","access_type_sku":"\#(sku)","quota_snapshots":{"premium_interactions":{"entitlement":10,"percent_remaining":5}}}"#).plan
        }
        #expect(try plan("individual") == "Pro")
        #expect(try plan("individual_pro") == "Pro+")
        #expect(try plan("individual_max") == "Max")
        #expect(try plan("individual_edu") == "Education")
        #expect(try plan("business") == "Business")
        #expect(try plan("enterprise") == "Enterprise")
        #expect(try plan("something_new") == nil)
        #expect(try plan("individual", sku: "free_educational_quota") == "Education")
        #expect(try plan("individual", sku: "free_limited_copilot") == "Free")
    }

    // MARK: Where a token may go

    @Test func aTokenOnlyGoesToGitHubOrThisMac() {
        func origin(_ host: String) -> String? { CopilotUsageAPI.origin(host: host)?.absoluteString }
        #expect(origin("https://github.com") == "https://api.github.com")
        #expect(origin("github.com") == "https://api.github.com")
        #expect(origin("https://acme.ghe.com") == "https://api.acme.ghe.com")
        #expect(origin("https://api.acme.ghe.com") == "https://api.acme.ghe.com")
        #expect(origin("http://127.0.0.1:8080") == "http://127.0.0.1:8080")
        for refused in [
            "http://github.com", "https://github.com:8443", "https://github.com.evil.example", "https://evilghe.com",
            "http://acme.ghe.com", "https://acme.ghe.com:8443", "https://example.com", "ftp://127.0.0.1", "", "https://",
        ] {
            #expect(origin(refused) == nil, "\(refused)")
        }
    }

    // MARK: Which login

    @Test func nothingOnThisMacFindsNothing() throws {
        let f = try CopilotFixture()
        defer { f.remove() }
        #expect(f.logins().find(optedIn: true) == nil)
        #expect(!CopilotProvider(logins: f.logins()).isConfigured())
    }

    @Test func theEnvironmentMovesTheFolders() {
        let logins = CopilotLogins(env: [
            "COPILOT_HOME": "/tmp/fixture-copilot", "XDG_CONFIG_HOME": "/tmp/fixture-config", "GH_CONFIG_DIR": "/tmp/fixture-gh",
        ])
        #expect(logins.cliHome.path == "/tmp/fixture-copilot")
        #expect(logins.editorConfig.path == "/tmp/fixture-config/github-copilot")
        #expect(logins.ghConfig.path == "/tmp/fixture-gh")
    }

    @Test func aCLIUserGhAlsoHoldsIsDetectedAndNeedsNoKeychain() throws {
        let f = try CopilotFixture()
        defer { f.remove() }
        try f.write(cliConfig, f.cli, "config.json")
        try f.write(ghHosts, f.gh, "hosts.yml")
        let calls = CopilotCalls()
        let logins = f.logins(
            gh: { host, user in calls.add("gh \(host) \(user ?? "-")"); return "gho_token" },
            keychain: { calls.add("keychain \($0)"); return "unwanted" })
        let login = try #require(logins.find(optedIn: false))
        #expect(login.source == .cli)
        #expect(login.name == "cli-user")
        #expect(logins.token(for: login, optedIn: true) == "gho_token")
        // The CLI's user, not `gh`'s active one, spelled as `gh` has it: its lookup minds the case.
        #expect(calls.all == ["gh github.com Cli-User"])
    }

    @Test func bothGenerationsOfTheCLIsFileAreRead() throws {
        let f = try CopilotFixture()
        defer { f.remove() }
        for config in [
            cliConfig, olderCLIConfig,
            #"{"loggedInUsers":[{"host":"https://github.com","login":"cli-user"}]}"#,
            #"{"logged_in_users":[{"host":"https://github.com","login":"cli-user"}]}"#,
        ] {
            try f.write(config, f.cli, "config.json")
            #expect(f.logins().find(optedIn: true)?.name == "cli-user", "\(config)")
        }
    }

    @Test func theKeychainPromptNeedsTheUserToOptIn() throws {
        let f = try CopilotFixture()
        defer { f.remove() }
        try f.write(cliConfig, f.cli, "config.json")
        let calls = CopilotCalls()
        let logins = f.logins(keychain: { calls.add($0); return "gho_keychain" })
        // Without `gh` holding that user, auto-detection stays out of it.
        #expect(logins.find(optedIn: false) == nil)
        #expect(calls.all.isEmpty)

        let login = try #require(logins.find(optedIn: true))
        #expect(logins.token(for: login, optedIn: false) == nil)
        #expect(calls.all.isEmpty)
        #expect(logins.token(for: login, optedIn: true) == "gho_keychain")
        #expect(calls.all == ["https://github.com:cli-user"])
    }

    @Test func aRefusedPromptIsntShownAgain() {
        let calls = CopilotCalls()
        let answers = CopilotAnswers(["gho_allowed", nil, "gho_later"])
        let keychain = CopilotLogins.untilRefused { calls.add($0); return answers.next() }
        #expect(keychain("a") == "gho_allowed")
        #expect(keychain("a") == nil)
        #expect(keychain("a") == nil)
        #expect(calls.all.count == 2)
        // Another account still gets asked.
        #expect(keychain("b") == "gho_later")
        #expect(calls.all == ["a", "a", "b"])
    }

    @Test func aCLIUserGhDoesntHoldCostsNoGhProcess() throws {
        let f = try CopilotFixture()
        defer { f.remove() }
        try f.write(cliConfig, f.cli, "config.json")
        let calls = CopilotCalls()
        let logins = f.logins(gh: { _, _ in calls.add("gh"); return "t" }, keychain: { _ in "gho_keychain" })
        let login = try #require(logins.find(optedIn: true))
        #expect(logins.token(for: login, optedIn: true) == "gho_keychain")
        #expect(calls.all.isEmpty)
    }

    @Test func aCLITokenInTheFileIsUsedAsIs() throws {
        let f = try CopilotFixture()
        defer { f.remove() }
        try f.write(#"""
        {"last_logged_in_user":{"host":"https://github.com","login":"cli-user"},
         "copilot_tokens":{"https://github.com:someone-else":"gho_other","https://github.com:cli-user":"gho_plain"}}
        """#, f.cli, "config.json")
        let calls = CopilotCalls()
        let logins = f.logins(gh: { _, _ in calls.add("gh"); return nil })
        let login = try #require(logins.find(optedIn: false))
        #expect(logins.token(for: login, optedIn: false) == "gho_plain")
        #expect(calls.all.isEmpty)
        try f.write(#"""
        {"lastLoggedInUser":{"host":"https://github.com","login":"cli-user"},"copilotTokens":{"https://github.com:cli-user":"gho_camel"}}
        """#, f.cli, "config.json")
        #expect(logins.find(optedIn: false)?.storedToken == "gho_camel")
    }

    @Test func anEditorPluginsLoginIsDetected() throws {
        let f = try CopilotFixture()
        defer { f.remove() }
        try f.write(#"{"github.com":{"user":"old","oauth_token":"gho_old"}}"#, f.editor, "hosts.json")
        #expect(f.logins().find(optedIn: false)?.storedToken == "gho_old")
        try f.write(#"""
        {"github.com:Iv1.b507a08c87ecfe98":{"user":"editor-user","oauth_token":"ghu_new","githubAppId":"Iv1.b507a08c87ecfe98"}}
        """#, f.editor, "apps.json")
        let login = try #require(f.logins().find(optedIn: false))
        #expect(login.source == .editor)
        #expect(login.host == "https://github.com")
        #expect(login.name == "editor-user")
        #expect(login.storedToken == "ghu_new")
        #expect(CopilotProvider(logins: f.logins()).isConfigured())
    }

    @Test func anEditorLoginForAnUnsupportedHostDoesntHideAGoodOne() throws {
        let f = try CopilotFixture()
        defer { f.remove() }
        try f.write(#"""
        {"a-server.example:Iv1.x":{"user":"elsewhere","oauth_token":"ghu_elsewhere"},
         "github.com:Iv1.x":{"user":"editor-user","oauth_token":"ghu_good"}}
        """#, f.editor, "apps.json")
        #expect(f.logins().find(optedIn: false)?.storedToken == "ghu_good")
        try f.write(#"{"a-server.example:Iv1.x":{"user":"elsewhere","oauth_token":"ghu_elsewhere"}}"#, f.editor, "apps.json")
        #expect(f.logins().find(optedIn: true) == nil)
    }

    @Test func ghAloneWaitsForTheUserToOptIn() throws {
        let f = try CopilotFixture()
        defer { f.remove() }
        try f.write(ghHosts, f.gh, "hosts.yml")
        let calls = CopilotCalls()
        let logins = f.logins(gh: { host, user in calls.add("\(host) \(user ?? "-")"); return "gho_gh" })
        #expect(logins.find(optedIn: false) == nil)
        #expect(!CopilotProvider(logins: logins, isOptedIn: { true }).isConfigured())
        let login = try #require(logins.find(optedIn: true))
        #expect(login.source == .gh)
        #expect(login.name == "gh-active")
        #expect(logins.token(for: login, optedIn: true) == "gho_gh")
        #expect(calls.all == ["github.com gh-active"])
    }

    @Test func aLoginYAMLHadToQuoteStillMatches() throws {
        let f = try CopilotFixture()
        defer { f.remove() }
        try f.write(#"{"lastLoggedInUser":{"host":"https://github.com","login":"123"}}"#, f.cli, "config.json")
        try f.write(#"""
        github.com:
            users:
                "123":
                    oauth_token: gho_secret
                'null':
            user: "null"
        """#, f.gh, "hosts.yml")
        let calls = CopilotCalls()
        let logins = f.logins(gh: { _, user in calls.add(user ?? "-"); return "t" })
        let login = try #require(logins.find(optedIn: false))
        #expect(logins.token(for: login, optedIn: false) == "t")
        #expect(calls.all == ["123"])
        try f.write("{}", f.cli, "config.json")
        #expect(logins.find(optedIn: true)?.name == "null")
    }

    @Test func optedInGhUsesAnEnterpriseHostWhenItsTheOnlyOne() throws {
        let f = try CopilotFixture()
        defer { f.remove() }
        try f.write("""
        acme.ghe.com:
            users:
                other:
            user: other
        self-hosted.example:
            user: nope
        """, f.gh, "hosts.yml")
        var login = try #require(f.logins().find(optedIn: true))
        #expect(login.host == "https://acme.ghe.com")
        #expect(login.name == "other")
        try f.write(ghHosts, f.gh, "hosts.yml")
        login = try #require(f.logins().find(optedIn: true))
        #expect(login.host == "https://github.com")
        try f.write("self-hosted.example:\n    user: nope\n", f.gh, "hosts.yml")
        #expect(f.logins().find(optedIn: true) == nil)
    }

    @Test func ghDoesntVouchForAUserOnAnotherHost() throws {
        let f = try CopilotFixture()
        defer { f.remove() }
        try f.write(#"{"last_logged_in_user":{"host":"https://acme.ghe.com","login":"gh-active"}}"#, f.cli, "config.json")
        try f.write(ghHosts, f.gh, "hosts.yml")
        #expect(f.logins().find(optedIn: false) == nil)
    }

    @Test func unreadableFilesCountAsNoLogin() throws {
        let f = try CopilotFixture()
        defer { f.remove() }
        for bad in ["", "[]", "not json", #"{"last_logged_in_user":"me"}"#, #"{"last_logged_in_user":{"host":"","login":"me"}}"#] {
            try f.write(bad, f.cli, "config.json")
            #expect(f.logins().find(optedIn: true) == nil, "\(bad)")
        }
        try f.write(#"{"github.com":"token","x":{"oauth_token":7},"y":{"oauth_token":""}}"#, f.editor, "apps.json")
        #expect(f.logins().find(optedIn: true) == nil)
    }

    @Test func detectionRunsNoProgram() throws {
        let f = try CopilotFixture()
        defer { f.remove() }
        try f.write(cliConfig, f.cli, "config.json")
        try f.write(ghHosts, f.gh, "hosts.yml")
        let calls = CopilotCalls()
        let logins = f.logins(gh: { _, _ in calls.add("gh"); return "t" }, keychain: { _ in calls.add("kc"); return "t" })
        #expect(CopilotProvider(logins: logins).isConfigured())
        #expect(calls.all.isEmpty)
    }

    // MARK: Asking gh

    @Test func ghIsToldNotToRefreshWhereItCanBe() {
        func asked(help: String?) -> (token: String?, calls: [[String]]) {
            var calls: [[String]] = []
            let token = CopilotLogins.ghToken(host: "github.com", user: "Me") { arguments in
                calls.append(arguments)
                return arguments.last == "--help" ? help : "gho_token"
            }
            return (token, calls)
        }
        let help = ["auth", "token", "--help"]
        let plain = ["auth", "token", "--hostname", "github.com", "--user", "Me"]

        let newer = asked(help: "FLAGS\n  -h, --hostname string\n      --no-refresh   Don't refresh")
        #expect(newer.token == "gho_token")
        #expect(newer.calls == [help, plain + ["--no-refresh"]])

        let older = asked(help: "FLAGS\n  -h, --hostname string")
        #expect(older.token == "gho_token")
        #expect(older.calls == [help, plain])

        // Not knowing which it is, `gh` is never asked for the token.
        let unknown = asked(help: nil)
        #expect(unknown.token == nil)
        #expect(unknown.calls == [help])
    }

    @Test func ghIsAskedForNoUserInParticularWithoutAName() {
        var last: [String] = []
        _ = CopilotLogins.ghToken(host: "acme.ghe.com", user: nil) { last = $0; return "" }
        #expect(last == ["auth", "token", "--hostname", "acme.ghe.com"])
    }

    // MARK: The request

    @Test func fetchesLikeGitHubsOwnClients() async throws {
        #expect(try await fetch(token: "good").windows.map(\.id) == ["premium"])
        #expect(CopilotServer.hosts.withLock { $0.contains("api.github.com") })
    }

    @Test func statusesMeanWhatTheySay() async {
        let answers: [(String, ProviderError)] = [
            ("bad", .unauthorized(status: 401)),
            ("sso", .unauthorized(status: 403)),
            ("limited", .rateLimited(retryAfter: nil)),
            ("secondary", .rateLimited(retryAfter: 60)),
            ("busy", .rateLimited(retryAfter: 120)),
            ("none", .noPlan("no copilot plan")),
            ("down", .httpStatus(500)),
            ("html", .unexpectedFormat("invalid JSON")),
        ]
        for (token, error) in answers {
            await #expect(throws: error, "\(token)") { try await fetch(token: token) }
        }
    }

    @Test func anUnreadableFieldFailsTheReportButAnUnreadableQuotaIsOnlyItself() throws {
        for json in [#"{"token_based_billing":"yes"}"#, #"{"copilot_plan":4}"#, #"{"quota_snapshots":[]}"#, #"{"monthly_quotas":7}"#] {
            #expect(throws: ProviderError.unexpectedFormat("invalid JSON"), "\(json)") { try CopilotUsageAPI.decode(Data(json.utf8)) }
        }
        let report = try CopilotUsageAPI.decode(Data(#"""
        {"copilot_plan":null,"quota_snapshots":{"chat":null,"completions":{"unlimited":"no","percent_remaining":50},
         "premium_interactions":{"unlimited":false,"entitlement":"300","percent_remaining":40}}}
        """#.utf8))
        #expect(report.snapshots?.keys.sorted() == ["premium_interactions"])
        #expect(report.snapshots?["premium_interactions"]?.entitlement == 300)
    }

    @Test func aBrokenTokenOrAStrangeHostNeverLeaves() async {
        await #expect(throws: ProviderError.loginExpired) { try await fetch(token: "has space\r\nX-Evil: 1") }
        await #expect(throws: ProviderError.noPlan("unsupported host")) { try await fetch(token: "good", host: "https://evil.example") }
        #expect(CopilotServer.hosts.withLock { !$0.contains("evil.example") && !$0.contains("api.evil.example") })
    }

    @Test func noUsableLoginIsNotSignedIn() async throws {
        let f = try CopilotFixture()
        defer { f.remove() }
        await #expect(throws: ProviderError.notConfigured) { try await CopilotProvider(logins: f.logins()).fetch() }
        try f.write(cliConfig, f.cli, "config.json")
        try f.write(ghHosts, f.gh, "hosts.yml")
        // `gh` lost the user since the check, and the Keychain isn't on the table.
        await #expect(throws: ProviderError.notConfigured) { try await CopilotProvider(logins: f.logins()).fetch() }
    }
}
