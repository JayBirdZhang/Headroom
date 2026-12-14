import Foundation
import Testing
@testable import UsageCore

@Test func aStatusPageOnlyCountsWhenItSaysSomethingIsWrong() {
    func page(_ indicator: String) -> Data {
        Data(#"{"page":{"name":"Claude","url":"https://status.claude.com"},"status":{"indicator":"\#(indicator)","description":"…"}}"#.utf8)
    }
    for indicator in ["minor", "major", "critical"] { #expect(ServiceStatus.isIncident(page(indicator))) }
    for indicator in ["none", "maintenance", ""] { #expect(!ServiceStatus.isIncident(page(indicator))) }
    #expect(!ServiceStatus.isIncident(Data("<html>".utf8)))
    #expect(ServiceStatus.page(for: .claude) != nil && ServiceStatus.page(for: .gemini) == nil)
}
