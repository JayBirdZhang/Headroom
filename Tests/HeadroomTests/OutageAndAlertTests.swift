import Foundation
import Testing
@testable import Headroom
@testable import UsageCore

/// The status page is asked after the service fails, and never otherwise.
@MainActor @Test func anOutageIsToldApartFromOtherErrors() async throws {
    final class Asked: @unchecked Sendable { var count = 0 }
    func problem(_ error: ProviderError, incident: Bool) async throws -> (ReadingProblem?, Int) {
        let asked = Asked()
        var limits = LimitCache()
        limits.everFound = [.claude]
        let model = UsageModel(
            limits: limits,
            makeProviders: { _, _ in [(StubUsageProvider(id: .claude) { throw error }, 60)] },
            hasIncident: { _ in asked.count += 1; return incident })
        model.refreshLimits(only: [.claude], force: true)
        for _ in 0..<200 where model.problems[.claude] == nil { try await Task.sleep(for: .milliseconds(10)) }
        return (model.problems[.claude], asked.count)
    }
    let down = try await problem(.httpStatus(529), incident: true)
    #expect(down.0 == ReadingProblem(.outage, detail: "HTTP 529") && down.1 == 1)
    #expect(try await problem(.httpStatus(500), incident: false).0?.reason == .unavailable)
    let rejected = try await problem(.unauthorized(status: 401), incident: true)
    #expect(rejected.0?.reason == .signedOut && rejected.1 == 0)
    #expect(try await problem(.httpStatus(404), incident: true).1 == 0)

    let outage = ReadingProblem(.outage, detail: "HTTP 529")
    #expect(outage.settingsDetail(for: .claude) == "Claude is having problems. Try again later.")
    #expect(outage.canRetry() && !outage.canReport)
}

@Test func aUsedUpLimitIsAnnouncedWhenItIsBack() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func gauge(session: Double, week: Double, sessionResets: TimeInterval = 3600) -> Gauge {
        Gauge(
            id: "claude", name: "Claude",
            fiveHour: Limit(id: "claude.session", name: "Claude", window: .fiveHour, used: session, resetsAt: now + sessionResets),
            week: Limit(id: "claude.weekly", name: "Claude", window: .week, used: week, resetsAt: now + 3 * 86400))
    }
    func back(_ gauge: Gauge, hidden: Set<String> = []) -> [String] { Alerts.back([gauge], hidden: hidden, now: now).map(\.0.id) }
    #expect(back(gauge(session: 0.9, week: 0.5)).isEmpty)
    #expect(back(gauge(session: 1, week: 0.5)) == ["claude.session"])
    // The five hours come back first, but the week is still used up.
    #expect(back(gauge(session: 1, week: 1)) == ["claude.weekly"])
    // Already back, hidden, or not read.
    #expect(back(gauge(session: 1, week: 0.5, sessionResets: -60)).isEmpty)
    #expect(back(gauge(session: 1, week: 0.5), hidden: ["claude"]).isEmpty)
    var unread = gauge(session: 1, week: 0.5)
    unread.problem = ReadingProblem(.offline)
    #expect(back(unread).isEmpty)
}
