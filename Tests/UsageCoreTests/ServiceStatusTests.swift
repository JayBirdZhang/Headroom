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
    #expect(ServiceStatus.page(for: .cursor)?.absoluteString == "https://status.cursor.com")
    #expect(ServiceStatus.page(for: .copilot)?.absoluteString == "https://www.githubstatus.com")
    #expect(ServiceStatus.page(for: .grok)?.absoluteString == "https://status.x.ai")
}

@Test func copilotIncidentChecksOnlyCopilotComponents() {
    let copilotDegraded = Data(#"{"components":[{"name":"Actions","status":"operational"},{"name":"Copilot","status":"partial_outage"}],"incidents":[]}"#.utf8)
    #expect(ServiceStatus.isCopilotIncident(copilotDegraded))

    // Unrelated GitHub outages (even open incidents without listed components) must not blame Copilot.
    let unrelated = Data(#"{"components":[{"name":"Git Operations","status":"major_outage"},{"name":"Copilot","status":"operational"}],"incidents":[{"status":"investigating","impact":"major","components":[]}]}"#.utf8)
    #expect(!ServiceStatus.isCopilotIncident(unrelated))

    let resolvedCopilotIncident = Data(#"{"components":[{"name":"Copilot","status":"operational"}],"incidents":[{"status":"resolved","impact":"major","components":[{"name":"Copilot","status":"major_outage"}]}]}"#.utf8)
    #expect(!ServiceStatus.isCopilotIncident(resolvedCopilotIncident))

    let openCopilotIncident = Data(#"{"components":[{"name":"Copilot","status":"operational"}],"incidents":[{"status":"investigating","impact":"minor","components":[{"name":"Copilot AI Model Providers","status":"degraded_performance"}]}]}"#.utf8)
    #expect(ServiceStatus.isCopilotIncident(openCopilotIncident))
}

@Test func xaiIncidentChecksOnlyGrokComComponent() {
    func payload(_ product: String, _ component: String, _ status: String) -> Data {
        Data(#"{"products":[{"id":"\#(product)","components":[{"id":"\#(component)","status":"\#(status)"}]}]}"#.utf8)
    }
    #expect(!ServiceStatus.isSpaceXSIIncident(payload("grok", "grok-com", "available")))
    #expect(!ServiceStatus.isSpaceXSIIncident(payload("grok", "grok-com", "operational")))
    #expect(!ServiceStatus.isSpaceXSIIncident(payload("grok", "grok-com", "maintenance")))
    #expect(ServiceStatus.isSpaceXSIIncident(payload("grok", "grok-com", "degraded_performance")))
    #expect(ServiceStatus.isSpaceXSIIncident(payload("grok", "grok-com", "major_outage")))
    #expect(!ServiceStatus.isSpaceXSIIncident(payload("api", "grok-com", "major_outage")))
    #expect(!ServiceStatus.isSpaceXSIIncident(Data("{}".utf8)))
}
