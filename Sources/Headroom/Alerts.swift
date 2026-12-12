import Foundation
import UserNotifications

/// One quiet notification when a limit is going to run out early. Never twice for the same week.
///
/// Claude is checked about every 20 minutes while alerts are on. Antigravity is only checked when the
/// glance opens: asking it means starting Google's CLI, and its maintainers ask apps not to do that
/// unattended.
@MainActor
final class Alerts {
    /// Below this a busy first morning would already look like trouble.
    nonisolated static let minimumUsed = 0.25

    private let model: UsageModel
    private var scheduler: NSBackgroundActivityScheduler?

    init(model: UsageModel) {
        self.model = model
        model.onReading = { [weak self] in self?.check($0) }
        if Preferences.shared.sendsAlerts { startChecking() }
    }

    /// Asks macOS for permission the first time. Returns whether alerts can be shown.
    func turnOn() async -> Bool {
        guard Bundle.main.bundleIdentifier != nil,
              (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) == true
        else { return false }
        startChecking()
        return true
    }

    func turnOff() {
        scheduler?.invalidate()
        scheduler = nil
    }

    private func startChecking() {
        turnOff()
        let scheduler = NSBackgroundActivityScheduler(identifier: "local.headroom.alerts")
        scheduler.repeats = true
        scheduler.interval = 20 * 60
        scheduler.tolerance = 5 * 60
        scheduler.qualityOfService = .utility
        scheduler.schedule { [weak self] done in
            Task { @MainActor in self?.model.refreshLimits(only: [.claude]) }
            done(.finished)
        }
        self.scheduler = scheduler
    }

    private func check(_ gauges: [Gauge]) {
        guard Preferences.shared.sendsAlerts else { return }
        var sent = UserDefaults.standard.dictionary(forKey: "alertsSent") as? [String: Date] ?? [:]
        for (gauge, resets) in Self.due(gauges, sent: sent, hidden: Preferences.shared.hiddenGauges) {
            sent[gauge.id] = resets
            let text = Self.text(for: gauge)
            let content = UNMutableNotificationContent()
            content.title = text.title
            content.body = text.body
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: gauge.id, content: content, trigger: nil))
        }
        UserDefaults.standard.set(sent, forKey: "alertsSent")
    }

    /// The gauges to warn about, each with the reset that marks this week as done.
    nonisolated static func due(_ gauges: [Gauge], sent: [String: Date], hidden: Set<String> = []) -> [(Gauge, Date)] {
        gauges.compactMap { gauge in
            guard gauge.runsOutAt != nil, let resets = gauge.resetsAt, (gauge.used ?? 0) >= minimumUsed, !hidden.contains(gauge.id)
            else { return nil }
            // The same reset comes back a second or so different in every reading.
            if let last = sent[gauge.id], abs(last.timeIntervalSince(resets)) < 86400 { return nil }
            return (gauge, resets)
        }
    }

    nonisolated static func text(for gauge: Gauge, now: Date = Date(), calendar: Calendar = .current) -> (title: String, body: String) {
        let headline = Headline.make([gauge], now: now, calendar: calendar)
        let used = Int(((gauge.used ?? 0) * 100).rounded())
        let reset = gauge.resetsAt.map { " It resets \(When.hour($0))." } ?? ""
        return ("\(headline.subject) \(headline.warning)", "\(used)% of the weekly limit is used.\(reset)")
    }
}
