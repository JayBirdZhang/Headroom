import Foundation

/// How far one five-hour window moved the week: its first and latest reading.
public struct WindowSample: Codable, Sendable, Equatable {
    public struct Reading: Codable, Sendable, Equatable {
        public var at: Date
        public var session: Double
        public var week: Double
    }

    public var plan: String?
    public var sessionResetsAt: Date
    public var weekResetsAt: Date
    public var first: Reading
    public var last: Reading

    var session: Double { last.session - first.session }
    var week: Double { last.week - first.week }
    /// Once either limit is full, the two no longer move together.
    var isFull: Bool { last.session >= 100 || last.week >= 100 }
    /// How far off a difference can be, in points. Some apps give whole steps, others the exact share.
    var sessionStep: Double { Self.step(first.session, last.session) }
    var weekStep: Double { Self.step(first.week, last.week) }

    private static func step(_ a: Double, _ b: Double) -> Double {
        [a, b].allSatisfy { abs($0 - $0.rounded()) < 1e-6 } ? 1 : 0
    }
}

/// What a login's readings say about its five-hour window: a few numbers for each one, so a window's share of the
/// week is measured and never assumed. Percentages and times only.
public struct WindowHistory: Codable, Sendable, Equatable {
    public private(set) var samples: [WindowSample] = []

    /// The most windows kept, and for how long.
    static let limit = 20, maxAge: TimeInterval = 28 * 86400
    /// The same reset comes back a second or so different in every reading.
    static let sameReset: TimeInterval = 600
    /// Less of a window than this says little about it, in points.
    static let minimumMove = 5.0
    /// Two full windows are plenty. Older ones may be from before a limit changed.
    static let enough = 200.0

    public init() {}

    /// Adds a reading. The same window's latest one moves along. A new window, week or plan starts another sample,
    /// and so does a percentage that fell.
    public mutating func add(_ snapshot: ProviderSnapshot) {
        guard let session = snapshot.mainWindow(.session), let week = snapshot.mainWindow(.weekly),
              let sessionResets = session.resetsAt, let weekResets = week.resetsAt,
              sessionResets > snapshot.fetchedAt, weekResets > snapshot.fetchedAt
        else { return }
        let reading = WindowSample.Reading(at: snapshot.fetchedAt, session: session.usedPercent, week: week.usedPercent)
        if let old = samples.last {
            guard reading.at > old.last.at else { return }
            let isSame = old.plan == snapshot.plan
                && abs(old.sessionResetsAt.timeIntervalSince(sessionResets)) < Self.sameReset
                && abs(old.weekResetsAt.timeIntervalSince(weekResets)) < Self.sameReset
                && reading.session >= old.last.session && reading.week >= old.last.week
            if isSame {
                if !old.isFull { samples[samples.count - 1].last = reading }
                return
            }
            // It was read once or never moved, so it says nothing.
            if old.session < 1 { samples.removeLast() }
        }
        samples.append(WindowSample(plan: snapshot.plan, sessionResetsAt: sessionResets, weekResetsAt: weekResets, first: reading, last: reading))
        samples.removeAll { reading.at.timeIntervalSince($0.last.at) > Self.maxAge }
        samples = samples.suffix(Self.limit)
    }

    /// How much of the week one full five-hour window uses, in points. nil until the readings can tell.
    ///
    /// Whole steps can put a window off by a point of the week either way. Windows are gathered from the newest until
    /// there's enough, or until one clearly disagrees: the limits changed under the same plan name. Those that moved
    /// most are added up for as long as that makes the answer surer, so a window that has barely started never takes
    /// away what's known. The answer waits until the error is a quarter of it at most.
    public func windowWorth(plan: String?) -> Double? {
        var agreeing: [WindowSample] = [], total = Sum()
        for sample in usable(plan) {
            let older = Sum(sample)
            if !agreeing.isEmpty, older.range.lowerBound > total.range.upperBound * 1.25 || total.range.lowerBound > older.range.upperBound * 1.25 { break }
            agreeing.append(sample)
            total.add(sample)
            if total.session >= Self.enough { break }
        }
        var sum = Sum(), best = Sum()
        for sample in agreeing.inOrder({ $0.session > $1.session }) {
            sum.add(sample)
            if sum.error < best.error { best = sum }
        }
        return best.error <= 0.25 ? best.week / best.session * 100 : nil
    }

    /// The fastest this login has got through a window, in points an hour. At least the pace that lasts exactly five hours.
    func fastestPace(plan: String?) -> Double {
        usable(plan).filter { $0.session >= 10 && $0.last.at.timeIntervalSince($0.first.at) >= 900 }
            .map { $0.session / $0.last.at.timeIntervalSince($0.first.at) * 3600 }
            .reduce(20, max)
    }

    /// Newest first, and only until the plan was last a different one.
    private func usable(_ plan: String?) -> [WindowSample] {
        samples.reversed().prefix { $0.plan == plan }.filter { $0.session >= Self.minimumMove }
    }

    /// Windows added up, and how far off that can be.
    private struct Sum {
        var session = 0.0, week = 0.0, sessionSteps = 0.0, weekSteps = 0.0

        init() {}
        init(_ sample: WindowSample) { add(sample) }

        mutating func add(_ sample: WindowSample) {
            session += sample.session
            week += sample.week
            sessionSteps += sample.sessionStep
            weekSteps += sample.weekStep
        }

        /// As a share of the answer.
        var error: Double { week > 0 ? max(weekSteps.squareRoot() / week, sessionSteps.squareRoot() / session) : .infinity }
        var range: ClosedRange<Double> {
            let off = weekSteps.squareRoot()
            return max(week - off, 0) / session...(week + off) / session
        }
    }
}

/// How much of a week can still be used before it resets, given the five-hour limit.
public struct ResetPlan: Sendable, Equatable {
    public enum Holdback: Sendable { case fiveHours, week }

    /// Points of the week not used yet.
    public var weekLeft: Double
    /// The most of it that can be used in time, working from now to the reset. Never more than `weekLeft`.
    public var usable: Double
    public var resetsAt: Date
    /// What one full five-hour window is worth, in points of the week.
    public var windowWorth: Double
    /// The five-hour windows it counts: the current one, and any that start before the reset.
    public var windows: Int
    public var heldBackBy: Holdback

    /// Points that will be lost whatever happens.
    public var lost: Double { weekLeft - usable }

    static let fiveHours: TimeInterval = 5 * 3600
    /// The app calls an older reading stale.
    static let maxAge: TimeInterval = 1800

    /// nil when there's no telling: no five-hour or weekly limit, an old reading, or too few readings to know what
    /// a window is worth.
    public init?(_ snapshot: ProviderSnapshot, history: WindowHistory, now: Date) {
        guard now.timeIntervalSince(snapshot.fetchedAt) < Self.maxAge,
              let week = snapshot.mainWindow(.weekly),
              let resets = week.resetsAt, resets > now, week.usedPercent < 100,
              let worth = history.windowWorth(plan: snapshot.plan)
        else { return nil }
        // Claude leaves the five hours out while they're empty. What was learned before shows that there are some.
        let session = snapshot.mainWindow(.session)
        guard session != nil || snapshot.provider == .claude else { return nil }
        let pace = history.fastestPace(plan: snapshot.plan)
        // A window's allowance comes all at once, but a short stay can't get through it.
        func share(_ allowance: Double, from: Date, to: Date) -> Double {
            min(allowance, to.timeIntervalSince(from) / 3600 * pace)
        }

        var points = 0.0, count = 0, start = now
        // One that isn't running starts with the next message, so all of it is there from now.
        if let session, let ends = session.resetsAt, ends > now {
            let end = min(ends, resets)
            let left = share(max(100 - session.usedPercent, 0), from: now, to: end)
            points += left
            if left > 0 { count += 1 }
            start = end
        }
        while start < resets {
            let end = min(start + Self.fiveHours, resets)
            points += share(100, from: start, to: end)
            count += 1
            start = end
        }

        weekLeft = 100 - week.usedPercent
        let most = points / 100 * worth
        usable = min(most, weekLeft)
        heldBackBy = most < weekLeft ? .fiveHours : .week
        resetsAt = resets
        windowWorth = worth
        windows = count
    }
}

extension ProviderSnapshot {
    /// The five-hour or weekly limit that covers every model.
    func mainWindow(_ kind: WindowKind) -> LimitWindow? {
        windows.first { !$0.isModelSpecific && $0.kind == kind }
    }
}
