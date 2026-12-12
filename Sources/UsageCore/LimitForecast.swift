import Foundation

/// When a Limit Window runs out at its current pace.
///
/// The pace is the window's own average: the share used so far, divided by the time since the
/// window opened (its reset minus its duration). The average includes the idle hours and nights
/// that will recur before the reset, so it needs no stored history, and one quiet or busy poll
/// barely moves it.
extension LimitWindow {
    /// Before this share of the window has passed, a forecast is mostly noise from 1% steps.
    public static let forecastMinimumElapsed = 0.05

    /// When the window reaches 0% left at its average pace so far, even if that comes after its
    /// Reset (then it lasts until the Reset). nil when it's untouched, already used up, or
    /// can't be forecast (no reset time or duration, or too early in the window). `asOf` is when
    /// `usedPercent` was read.
    public func runOutTime(asOf: Date) -> Date? {
        guard let resetsAt, let duration = durationSeconds, duration > 0 else { return nil }
        let length = TimeInterval(duration)
        let untilReset = resetsAt.timeIntervalSince(asOf)
        guard untilReset > 0, untilReset <= length else { return nil }
        let elapsed = length - untilReset
        guard elapsed >= length * Self.forecastMinimumElapsed else { return nil }

        let used = min(max(usedPercent, 0), 100)
        guard used > 0, used < 100 else { return nil }
        return asOf.addingTimeInterval((100 - used) * elapsed / used)
    }

    /// Whether a Run-out Time comes before this window's Reset, so the limit actually binds.
    public func runsOutBeforeReset(_ runOut: Date) -> Bool {
        resetsAt.map { runOut < $0 } ?? false
    }

    /// Under this many points of Reserve, a window is on pace, so 1% steps don't flip it.
    public static let onPaceMargin = 3.0

    /// What an even pace would have used by now: the share of the window passed, 0...100. nil
    /// when the window can't be forecast.
    public func evenPacePercent(asOf: Date) -> Double? {
        guard runOutTime(asOf: asOf) != nil, let resetsAt, let duration = durationSeconds else { return nil }
        let length = TimeInterval(duration)
        return (length - resetsAt.timeIntervalSince(asOf)) / length * 100
    }

    /// How much less is used than an even pace would have used by now: the share of the window
    /// passed minus the share used. nil unless the window lasts until its Reset.
    public func reservePercent(asOf: Date) -> Double? {
        guard let runOut = runOutTime(asOf: asOf), !runsOutBeforeReset(runOut),
            let even = evenPacePercent(asOf: asOf) else { return nil }
        return even - usedPercent
    }

    /// The Reserve as time: how long the window could go unused and still be on an even pace.
    public func reserveSeconds(asOf: Date) -> TimeInterval? {
        guard let reserve = reservePercent(asOf: asOf), let duration = durationSeconds else { return nil }
        return reserve / 100 * TimeInterval(duration)
    }
}

extension ProviderSnapshot {
    /// The window that runs out first, among those that run out before their Reset.
    public func firstRunOut(includeModelSpecific: Bool = true) -> (window: LimitWindow, at: Date)? {
        windows
            .filter { includeModelSpecific || !$0.isModelSpecific }
            .compactMap { w in w.runOutTime(asOf: fetchedAt).map { (w, $0) } }
            .filter { $0.0.runsOutBeforeReset($0.1) }
            .min { $0.1 < $1.1 }
    }

    /// Whether a window that isn't model-specific has nothing left, which blocks the whole
    /// Provider until its Reset.
    public var isUsedUp: Bool { !usedUpWindows.isEmpty }

    var usedUpWindows: [LimitWindow] {
        windows.filter { !$0.isModelSpecific && $0.remainingPercent <= 0 }
    }
}
