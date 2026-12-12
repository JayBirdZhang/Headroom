import Foundation
import Observation

/// What the views show. Filled from the last saved readings at once, then refreshed when opened.
@MainActor @Observable
final class UsageModel {
    var gauges: [Gauge] = []
    var dashboard: DashboardData?
    var range = DashboardRange.month
    @ObservationIgnored let isDemo: Bool

    init(isDemo: Bool) {
        self.isDemo = isDemo
        if isDemo {
            gauges = Snapshot.sampleGauges(Date())
            dashboard = Snapshot.sampleDashboard(Date())
        }
    }

    func refresh() {
        if isDemo { return }
    }
}
