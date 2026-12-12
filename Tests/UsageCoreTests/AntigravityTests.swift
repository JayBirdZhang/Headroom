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
