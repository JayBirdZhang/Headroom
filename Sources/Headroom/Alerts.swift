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
        let scheduler = NSBackgroundActivityScheduler(identifier: "io.github.jaybirdzhang.Headroom.alerts")
        scheduler.repeats = true
        scheduler.interval = 20 * 60
        scheduler.tolerance = 5 * 60
        scheduler.qualityOfService = .utility
        scheduler.schedule { [weak self] done in
            Task { @MainActor in self?.model.refreshLimits(only: [.claude, .codex]) }
            done(.finished)
        }
        self.scheduler = scheduler
    }

    private func check(_ gauges: [Gauge]) {
        guard Preferences.shared.sendsAlerts else { return }
        var sent = UserDefaults.standard.dictionary(forKey: "alertsSent") as? [String: Date] ?? [:]
        for (limit, resets) in Self.due(gauges, sent: sent, hidden: Preferences.shared.hiddenGauges) {
            sent[limit.id] = resets
            let text = Self.text(for: limit)
            let content = UNMutableNotificationContent()
            content.title = text.title
            content.body = text.body
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: limit.id, content: content, trigger: nil))
        }
        UserDefaults.standard.set(sent, forKey: "alertsSent")
    }

    /// The weekly limits to warn about, each with the reset that marks this week as done. A five-hour
    /// limit is over before a warning would help.
    nonisolated static func due(_ gauges: [Gauge], sent: [String: Date], hidden: Set<String> = []) -> [(Limit, Date)] {
        gauges.filter { !hidden.contains($0.id) && $0.problem == nil }.flatMap(\.limits).compactMap { limit in
            guard limit.window == .week, limit.runsOutAt != nil, let resets = limit.resetsAt, (limit.used ?? 0) >= minimumUsed else { return nil }
            // The same reset comes back a second or so different in every reading.
            if let last = sent[limit.id], abs(last.timeIntervalSince(resets)) < 86400 { return nil }
            return (limit, resets)
        }
    }

    nonisolated static func text(for limit: Limit, now: Date = Date(), calendar: Calendar = .current) -> (title: String, body: String) {
        let out = limit.runsOutAt.map { When.day($0, now: now, calendar: calendar) } ?? "early"
        let used = Int(((limit.used ?? 0) * 100).rounded())
        let reset = limit.resetsAt.map { " It resets \(When.hour($0, calendar: calendar))." } ?? ""
        let period = limit.windowLabel == "Week" ? "weekly" : limit.windowLabel.lowercased()
        return ("\(limit.name) runs out \(out)", "\(used)% of the \(period) limit is used.\(reset)")
    }
}
