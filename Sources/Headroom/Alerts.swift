import Foundation
import UserNotifications

/// One quiet notification when a week is going to run out early, never twice for the same week, and one when a
/// used-up limit is back. macOS holds that one until the reset, so nothing has to run until then.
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
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
    }

    private func startChecking() {
        scheduler?.invalidate()
        let scheduler = NSBackgroundActivityScheduler(identifier: "io.github.jaybirdzhang.Headroom.alerts")
        scheduler.repeats = true
        scheduler.interval = 20 * 60
        scheduler.tolerance = 5 * 60
        scheduler.qualityOfService = .utility
        scheduler.schedule { [weak self] done in
            Task { @MainActor in self?.model.refreshLimits(only: [.claude, .codex, .grok]) }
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

        let now = Date(), hidden = Preferences.shared.hiddenGauges
        let back = Self.back(gauges, hidden: hidden, now: now)
        // Reset early, or hidden since. One that couldn't be read keeps what it had.
        let settled = gauges.filter { $0.problem == nil || hidden.contains($0.id) }.flatMap(\.limits).map(\.id)
        UNUserNotificationCenter.current().removePendingNotificationRequests(
            withIdentifiers: Set(settled).subtracting(back.map(\.0.id)).map(Self.backID))
        for (limit, resets) in back {
            let content = UNMutableNotificationContent()
            content.title = "\(limit.name) is back"
            content.body = "The \(Self.period(limit)) limit has reset."
            // The same name replaces the last one. A minute late, so it's true when it's read.
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: resets.timeIntervalSince(now) + 60, repeats: false)
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.backID(limit.id), content: content, trigger: trigger))
        }
    }

    nonisolated private static func backID(_ id: String) -> String { "back.\(id)" }

    /// A removed login's warnings and "is back" notifications go with it (ADR 0020).
    static func forget(gauge id: String) {
        let prefix = "\(id)."
        if var sent = UserDefaults.standard.dictionary(forKey: "alertsSent") as? [String: Date], sent.keys.contains(where: { $0.hasPrefix(prefix) }) {
            sent = sent.filter { !$0.key.hasPrefix(prefix) }
            UserDefaults.standard.set(sent, forKey: "alertsSent")
        }
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().getPendingNotificationRequests { requests in
            let ids = requests.map(\.identifier).filter { $0.hasPrefix(backID(prefix)) }
            if !ids.isEmpty { UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids) }
        }
    }

    /// The used-up limits to announce, each with when it resets. Five hours back are no use while the week is
    /// still used up, so only the last of them counts.
    nonisolated static func back(_ gauges: [Gauge], hidden: Set<String> = [], now: Date = Date()) -> [(Limit, Date)] {
        gauges.filter { !hidden.contains($0.id) && $0.problem == nil }.flatMap { gauge in
            let usedUp = gauge.limits.compactMap { limit in limit.resetsAt.map { (limit, $0) } }.filter { $0.0.isUsedUp && $0.1 > now }
            return usedUp.filter { one in !usedUp.contains { $0.0.name == one.0.name && $0.1 > one.1 } }
        }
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
        let reset = limit.resetsAt.map { " It resets \(When.reset($0, now: now, calendar: calendar))." } ?? ""
        return ("\(limit.name) runs out \(out)", "\(used)% of the \(period(limit)) limit is used.\(reset)")
    }

    nonisolated private static func period(_ limit: Limit) -> String {
        switch limit.windowLabel {
        case "Week": "weekly"
        case "Month": "monthly"
        case "5 hours": "5-hour"
        default: limit.windowLabel.lowercased()
        }
    }
}
