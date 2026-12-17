import SwiftUI
import UsageCore

/// What opens when the pointer rests on the notch: the five-hour limit of each app drawn large, under a
/// sentence when one of them needs attention. Pointing at one turns it into that app's weekly limit.
/// With only one app, its five hours and its week stand side by side, and pointing at either shows its models.
struct GlanceView: View {
    var gauges: [Gauge]
    var layout: GlanceLayout
    /// The height hidden behind the notch itself.
    var notchHeight: CGFloat
    var isOpen: Bool
    var hover = GlanceHover.none
    /// The dial being pointed at: a provider id (shows its week) or a one-provider dial id (shows its models).
    var pointed: Dial.ID?
    var drag: () -> Reorder? = { nil }
    /// Panel width, narrower when showing two dials or fewer.
    var width = GlanceView.width
    /// Below the notch. Tall enough for the sentence or not, whatever the gauges say by now: they hold still while the glance is open.
    var height = sentenceHeight

    static let padding: CGFloat = 14
    static let width: CGFloat = 400
    /// The height below the bar with a sentence and without one (wide vs narrow).
    static let sentenceHeight: CGFloat = 196, plainHeight: CGFloat = 168
    static let narrowSentenceHeight: CGFloat = 186, narrowPlainHeight: CGFloat = 158

    /// Two dials or fewer fit in a smaller panel with an icon Dashboard button beside the notch.
    static func isNarrow(_ gauges: [Gauge]) -> Bool { Dial.make(gauges).count <= 2 }
    static func plainHeight(for gauges: [Gauge]) -> CGFloat {
        let grid = DialGrid(count: Dial.make(gauges).count)
        // Small dials: the same space above and below as the large ones.
        if grid.isCompact { return 12 + grid.height + DialGrid.bottom }
        return isNarrow(gauges) ? narrowPlainHeight : plainHeight
    }
    static func sentenceHeight(for gauges: [Gauge]) -> CGFloat {
        DialGrid(count: Dial.make(gauges).count).isCompact ? plainHeight(for: gauges) + sentenceHeight - plainHeight
            : isNarrow(gauges) ? narrowSentenceHeight : sentenceHeight
    }

    /// The row beside the notch, with the buttons. Displays without a notch get one as well.
    static func bar(_ notchHeight: CGFloat) -> CGFloat { max(notchHeight, 30) }

    /// Width that fits the dials and clears the real notch on both sides.
    static func width(for gauges: [Gauge], notch: CGSize = CGSize(width: 185, height: 32)) -> CGFloat {
        let count = Dial.make(gauges).count
        guard count <= 2 else { return width }
        let needed: CGFloat = count == 2 ? 300 : count == 1 ? 228 : 240
        guard notch.height > 12 else { return needed }
        // Right buttons reach 66 pt from the right edge; keep clear space on both sides of the notch.
        let raw = max(340, ceil(notch.width) + 152)
        return raw.truncatingRemainder(dividingBy: 2) == 0 ? raw : raw + 1
    }

    /// The size below the notch.
    static func size(for gauges: [Gauge], notch: CGSize) -> CGSize {
        let body = headline(gauges).isEmpty ? plainHeight(for: gauges) : sentenceHeight(for: gauges)
        return CGSize(width: width(for: gauges, notch: notch), height: bar(notch.height) - notch.height + body)
    }

    static func size(for gauges: [Gauge], notchHeight: CGFloat) -> CGSize {
        size(for: gauges, notch: CGSize(width: 185, height: notchHeight))
    }

    /// The sentence is for a week that's out of view. One app's week is always in view, and says it itself.
    /// Grouped, it looks at every account, as their weeks are out of view (ADR 0020).
    static func headline(_ gauges: [Gauge], now: Date = Date()) -> Headline {
        let all = gauges.flatMap(\.accounts)
        return all.count == 1 ? Headline() : Headline.make(all, now: now)
    }

    /// The two buttons, measured from the panel's right edge. They sit in the bar.
    static let power: ClosedRange<CGFloat> = 12...38, gear: ClosedRange<CGFloat> = 40...66
    /// The dashboard's button, from the right edge as well.
    static let dashboard: ClosedRange<CGFloat> = dashboardRange(width: width)
    static func dashboardRange(width: CGFloat, isNarrow: Bool = false) -> ClosedRange<CGFloat> {
        isNarrow ? (width - 40...width - 12) : (width - 92...width - 12)
    }

    /// The button at a point measured from the top right corner. They reach up to the edge of the screen, where the
    /// pointer stops by itself. A click anywhere else opens the dashboard too.
    static func target(at point: CGPoint, width: CGFloat = Self.width, notchHeight: CGFloat, isNarrow: Bool = false) -> GlanceHover {
        guard point.y <= bar(notchHeight) else { return .none }
        if dashboardRange(width: width, isNarrow: isNarrow).contains(point.x) { return .dashboard }
        guard point.x >= power.lowerBound - 4, point.x <= gear.upperBound + 4 else { return .none }
        return point.x <= power.upperBound ? .quit : .settings
    }

    /// Which of `count` gauges is at a point measured from the bottom left corner.
    static func gauge(at point: CGPoint, count: Int, width: CGFloat = Self.width, height: CGFloat = plainHeight) -> Int? {
        let wide = width - 2 * padding, x = point.x - padding
        guard count > 0, x >= 0, x < wide, point.y > 0, point.y < height else { return nil }
        return Int(x / wide * CGFloat(count))
    }

    /// Which dial is under a point measured from the bottom left corner.
    static func dial(at point: CGPoint, gauges: [Gauge], width: CGFloat? = nil) -> Dial? {
        let dials = Dial.make(gauges)
        let w = width ?? Self.width(for: gauges)
        let limitY = plainHeight(for: gauges)
        guard !dials.isEmpty, point.y > 0, point.y < limitY else { return nil }
        let grid = DialGrid(count: dials.count)
        if grid.isCompact { return grid.index(at: point, width: w).map { dials[$0] } }
        if Dial.arePair(dials) {
            let span = 2 * GaugeRow.pairPitch, left = (w - span) / 2
            guard point.x >= left, point.x < left + span else { return nil }
            return dials[point.x < left + GaugeRow.pairPitch ? 0 : 1]
        }
        return gauge(at: point, count: dials.count, width: w, height: limitY).map { dials[$0] }
    }

    /// Which gauge is under a point measured from the bottom left corner, accounting for one-provider pairs.
    static func gauge(at point: CGPoint, gauges: [Gauge], width: CGFloat? = nil) -> Gauge? {
        dial(at: point, gauges: gauges, width: width)?.gauge
    }

    /// Which dial reacts to pointing: swaps a multi-provider gauge to its week, or shows a one-provider dial's models.
    static func pointed(at point: CGPoint, gauges: [Gauge], width: CGFloat? = nil) -> Dial.ID? {
        guard let hit = dial(at: point, gauges: gauges, width: width) else { return nil }
        if hit.showsModelsOnHover { return hit.canShowModels ? hit.id : nil }
        return hit.inView ? nil : hit.id
    }

    var body: some View {
        let narrow = Self.isNarrow(gauges), bar = Self.bar(notchHeight)
        let plain = Self.plainHeight(for: gauges)
        let hasSentence = height + notchHeight - bar > plain
        let topGap: CGFloat = narrow ? (hasSentence ? 10 : 8) : (hasSentence ? 14 : 12)
        VStack(spacing: 0) {
            buttons(isNarrow: narrow).frame(height: bar)
            if hasSentence { headline.padding(.top, narrow ? 6 : 8) }
            GaugeRow(gauges: gauges, layout: layout, isFilled: isOpen, pointed: pointed, drag: drag).padding(.top, topGap)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Self.padding)
        .frame(width: width, height: height + notchHeight, alignment: .top)
    }

    private var headline: some View {
        let headline = Self.headline(gauges)
        return (Text(headline.subject.isEmpty ? "" : headline.subject + " ")
            + Text(headline.warning).foregroundStyle(Surface.warning)
            + Text(headline.rest))
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(height: 18)
    }

    private func buttons(isNarrow: Bool) -> some View {
        let dash = Self.dashboardRange(width: width, isNarrow: isNarrow)
        return HStack(spacing: Self.gear.lowerBound - Self.power.upperBound) {
            Group {
                if isNarrow {
                    Image(systemName: "chart.bar.xaxis")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                } else {
                    Text("Dashboard")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: dash.upperBound - dash.lowerBound, height: 22)
            .background(hover == .dashboard ? Surface.pressed : Surface.button, in: .rect(cornerRadius: 7))
            .padding(.leading, width - dash.upperBound - Self.padding)
            .accessibilityLabel("Dashboard")
            Spacer(minLength: 0)
            button("gearshape", .settings)
            button("power", .quit)
        }
        .padding(.trailing, Self.power.lowerBound - Self.padding)
        .animation(.easeOut(duration: 0.12), value: hover)
    }

    private func button(_ symbol: String, _ target: GlanceHover) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white.opacity(hover == target ? 1 : 0.65))
            .frame(width: Self.gear.upperBound - Self.gear.lowerBound, height: 24)
            .background(Surface.chosen.opacity(hover == target ? 1 : 0), in: .rect(cornerRadius: 7))
    }
}

/// What a click would do right now.
enum GlanceHover { case none, dashboard, settings, quit }

extension Limit {
    var percent: String { used.map { $0 > 0 && $0 < 0.005 ? "<1%" : "\(Int(($0 * 100).rounded()))%" } ?? "–" }

    /// How many of `count` steps are on. Any use at all lights the first.
    func lit(of count: Int) -> Int {
        guard let used, used > 0 else { return 0 }
        return min(max(Int((used * Double(count)).rounded()), 1), count)
    }
}

extension Gauge {
    /// Always when it starts over. Whether it will last until then is for the color and the pace mark.
    func status(week isWeek: Bool, now: Date = Date()) -> String {
        let limit = isWeek ? week : fiveHour
        if let problem {
            if limit.used != nil, let fetchedAt, now.timeIntervalSince(fetchedAt) >= 1800 {
                return "\(problem.staleLabel) · \(When.shortAgo(fetchedAt, now: now))"
            }
            return problem.glanceLabel(now: now)
        }
        guard limit.used != nil else { return "Reading" }
        if limit.isUsedUp { return limit.resetsAt.map { "Back in \(When.left(until: $0, now: now))" } ?? "Used up" }
        return limit.resetsAt.map { "Resets in \(When.left(until: $0, now: now))" } ?? "Not started"
    }

    /// Whether that status is a warning.
    func warns(week isWeek: Bool, inView: Bool = false) -> Bool {
        guard problem == nil else { return false }
        let limit = isWeek ? week : fiveHour
        return !isWeek || inView ? limit.needsAttention : limit.isUsedUp
    }

    /// Claude inside Antigravity has a weekly limit of its own. It shows as one lit segment in
    /// Antigravity's graphic, like the peak on an audio meter.
    var claudeWeek: Limit? { others.first { $0.window == .week && $0.used != nil } }

    /// The color of whoever supplies it, as in the dashboard's line chart.
    @MainActor var accent: UInt32 {
        let family: ModelFamily = switch Account.app(of: id) {
        case "claude": .opus
        case "codex": .gpt
        case "grok": .grok
        case "copilot": .carbon
        case "cursor": .sonnet
        default: .neon
        }
        return Preferences.shared.palette.hex(family)
    }
}

extension Gauge.Part {
    /// Sorted largest-first, normalized to 1.0.
    static func ordered(_ parts: [Gauge.Part]) -> [Gauge.Part] {
        let kept = parts.filter { $0.share >= 0.02 }
            .inOrder { $0.share != $1.share ? $0.share > $1.share : $0.family.rawValue < $1.family.rawValue }
        let sum = kept.reduce(0) { $0 + $1.share }
        guard sum > 0 else { return [] }
        return kept.map { Gauge.Part(family: $0.family, share: $0.share / sum) }
    }

    /// Whole-percent shares summing to 100%, largest-remainder rounded, capped at the top 3 models.
    static func percents(_ parts: [Gauge.Part]) -> [(family: ModelFamily, percent: Int)] {
        let top = Array(ordered(parts).prefix(3))
        guard !top.isEmpty else { return [] }
        let sum = top.reduce(0) { $0 + $1.share }
        let exact = top.map { $0.share / sum * 100 }
        var ints = exact.map { Int($0.rounded(.down)) }
        let rem = 100 - ints.reduce(0, +)
        let byFrac = exact.indices.inOrder { (exact[$0] - Double(ints[$0])) > (exact[$1] - Double(ints[$1])) }
        for i in 0..<min(rem, byFrac.count) { ints[byFrac[i]] += 1 }
        return zip(top, ints).filter { $1 > 0 }.map { ($0.family, $1) }
    }

    /// Plain-text summary: "All Opus", or "Opus 62% · Sonnet 28%".
    static func summary(_ parts: [Gauge.Part]) -> String {
        let items = percents(parts)
        guard !items.isEmpty else { return "" }
        if items.count == 1 { return "All \(items[0].family.name)" }
        return items.map { "\($0.family.name) \($0.percent)%" }.joined(separator: " · ")
    }
}

/// One graphic in the glance. Each app gets one, showing its five hours until it's pointed at. With only
/// one app, each of its limits gets one, and pointing at either reveals which models used it.
struct Dial: Identifiable, Equatable {
    var gauge: Gauge
    /// The limit it always shows, or nil for five hours that turn into the week while pointed at.
    var window: Limit.Window?
    /// True only when this is the sole provider in the glance.
    var showsModelsOnHover = false

    var id: String { window.map { "\(gauge.id).\($0.rawValue)" } ?? gauge.id }
    var inView: Bool { window != nil }
    var limit: Limit { window == .week ? gauge.week : gauge.fiveHour }
    var parts: [Gauge.Part] { window == .week ? gauge.weekParts : gauge.parts }
    var canShowModels: Bool { showsModelsOnHover && gauge.problem == nil && (limit.used ?? 0) > 0 && !Gauge.Part.ordered(parts).isEmpty }

    static func make(_ gauges: [Gauge]) -> [Dial] {
        guard gauges.count == 1, let gauge = gauges[first: 0] else {
            return gauges.map { Dial(gauge: $0, window: $0.windows.count == 1 ? $0.windows.first : nil) }
        }
        let windows = [Limit.Window.fiveHour, .week].filter(gauge.windows.contains)
        return (windows.isEmpty ? [.fiveHour, .week] : windows).map { Dial(gauge: gauge, window: $0, showsModelsOnHover: true) }
    }

    /// Both limits of one app. They share its name, and anything wrong with it.
    static func arePair(_ dials: [Dial]) -> Bool { dials.count == 2 && dials[0].gauge.id == dials[1].gauge.id }

    func isWeek(pointed: Dial.ID?) -> Bool { window.map { $0 == .week } ?? (pointed == id) }
    func showsModels(pointed: Dial.ID?) -> Bool { pointed == id && canShowModels }
    func status(pointed: Dial.ID?, now: Date = Date()) -> String { gauge.status(week: isWeek(pointed: pointed), now: now) }
    func warns(pointed: Dial.ID?) -> Bool { gauge.warns(week: isWeek(pointed: pointed), inView: inView) }
}

private extension Array {
    subscript(first index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

struct GaugeRow: View {
    var gauges: [Gauge]
    var layout: GlanceLayout
    var isFilled: Bool
    var pointed: Dial.ID?
    var drag: () -> Reorder? = { nil }
    /// Optional column pitch override for compact previews (such as first-run selection cards).
    var pitch: CGFloat?
    var point: (Dial.ID?) -> Void = { _ in }

    /// How far apart a pair stands: snug inside the 340 pt narrow panel with room for reset times.
    static let pairPitch: CGFloat = 134

    var body: some View {
        let dials = Dial.make(gauges)
        let grid = DialGrid(count: dials.count)
        if Dial.arePair(dials) {
            pair(dials)
        } else if grid.isCompact {
            // Small dials in even rows (ADR 0020). ⌘-dragging works in one row only.
            VStack(spacing: DialGrid.rowGap) {
                ForEach(grid.ranges, id: \.lowerBound) { range in
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(dials[range]) { dial in
                            GaugeColumn(dial: dial, layout: layout, isFilled: isFilled, pointed: pointed, isCompact: true)
                                .frame(width: DialGrid.pitch, height: DialGrid.rowHeight, alignment: .top)
                                .contentShape(.rect)
                                .onHover { point($0 && !dial.inView ? dial.id : nil) }
                                .reorders(dial.gauge.id, .horizontal, grid.rows.count == 1 ? drag : { nil })
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
        } else {
            HStack(alignment: .top, spacing: 0) {
                ForEach(dials) { dial in
                    GaugeColumn(dial: dial, layout: layout, isFilled: isFilled, pointed: pointed)
                        .frame(maxWidth: .infinity)
                        .contentShape(.rect)
                        .onHover { hovering in
                            if !hovering { point(nil); return }
                            if dial.showsModelsOnHover { point(dial.canShowModels ? dial.id : nil) }
                            else { point(dial.inView ? nil : dial.id) }
                        }
                        .reorders(dial.gauge.id, .horizontal, drag)
                }
            }
        }
    }

    /// One name for both, and one line for what they have in common (or the pointed dial's model split).
    private func pair(_ dials: [Dial]) -> some View {
        let gauge = dials[0].gauge, statuses = dials.map { $0.status(pointed: nil) }
        let colWidth = pitch ?? Self.pairPitch
        let active = dials.first { $0.showsModels(pointed: pointed) }
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(dials) { dial in
                    let parts = dial.showsModels(pointed: pointed) ? dial.parts : []
                    GaugeGraphic(gauge: gauge, layout: layout, isFilled: isFilled, isWeek: dial.window == .week, modelParts: parts)
                        .frame(width: colWidth)
                        .contentShape(.rect)
                        .onHover { point($0 && dial.canShowModels ? dial.id : nil) }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(gauge.spokenName), \(dial.window == .week ? gauge.week.windowLabel.lowercased() : gauge.fiveHour.windowLabel.lowercased())")
                        .accessibilityValue(GaugeColumn.spoken(dial))
                }
            }
            VStack(spacing: 1) {
                GaugeName(name: gauge.name, count: gauge.count)
                if let active {
                    PartsSummary(parts: active.parts)
                        .frame(height: 14)
                        .switchesAtOnce()
                } else if statuses[0] == statuses[1] {
                    Text(statuses[0]).font(.system(size: 11)).foregroundStyle(dials[0].warns(pointed: nil) ? Surface.warning : Surface.secondary)
                        .frame(height: 14)
                } else {
                    HStack(spacing: 0) {
                        ForEach(dials) { dial in
                            Text(dial.status(pointed: nil)).font(.system(size: 11))
                                .foregroundStyle(dial.warns(pointed: nil) ? Surface.warning : Surface.secondary)
                                .frame(width: colWidth, height: 14)
                        }
                    }
                }
            }
            .padding(.top, 8)
            .accessibilityHidden(true)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity)
    }
}

/// A gauge with its name and status under it.
struct GaugeColumn: View {
    var dial: Dial
    var layout: GlanceLayout
    var isFilled: Bool
    var pointed: Dial.ID?
    /// Four dials or more (ADR 0020).
    var isCompact = false

    var body: some View {
        let gauge = dial.gauge
        let showingModels = dial.showsModels(pointed: pointed)
        VStack(spacing: 0) {
            GaugeGraphic(gauge: gauge, layout: layout, isFilled: isFilled, isWeek: dial.isWeek(pointed: pointed), modelParts: showingModels ? dial.parts : [], isCompact: isCompact)
            VStack(spacing: 1) {
                GaugeName(name: gauge.name, count: gauge.count, isCompact: isCompact)
                if showingModels {
                    PartsSummary(parts: dial.parts).frame(height: 14).switchesAtOnce()
                } else {
                    Text(Self.shortened(dial.status(pointed: pointed), isCompact))
                        .font(.system(size: isCompact ? 10 : 11)).foregroundStyle(dial.warns(pointed: pointed) ? Surface.warning : Surface.secondary)
                        .minimumScaleFactor(isCompact ? 0.8 : 1)
                        .frame(height: isCompact ? 13 : 14)
                }
            }
            .padding(.top, isCompact ? 6 : 8)
            .padding(.horizontal, isCompact ? 2 : 0)
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(gauge.spokenName)
        .accessibilityValue(Self.spoken(dial))
    }

    /// A small dial says when, without "Resets in": its graphic already says which limit.
    static func shortened(_ status: String, _ isCompact: Bool) -> String {
        guard isCompact, status.hasPrefix("Resets in ") else { return status }
        return String(status.dropFirst("Resets in ".count))
    }

    /// Everything the graphic shows, for VoiceOver, which can't point at it or see that it's coral.
    static func spoken(_ dial: Dial, now: Date = Date()) -> String {
        let gauge = dial.gauge
        func early(_ limit: Limit) -> String {
            guard !limit.isUsedUp, let out = limit.runsOutAt else { return "" }
            return ", runs out in \(When.length(out.timeIntervalSince(now)))"
        }
        if let problem = gauge.problem { return problem.glanceLabel() }
        let fiveHours = "\(gauge.fiveHour.percent) of \(gauge.fiveHour.windowLabel.lowercased()) used, \(gauge.status(week: false, now: now))" + early(gauge.fiveHour)
        let week = "\(gauge.week.percent) of \(gauge.week.windowLabel.lowercased()) used, \(gauge.status(week: true, now: now))" + early(gauge.week)
            + (gauge.claudeWeek.map { ". Claude \($0.percent) of its week" } ?? "")
        let models = dial.canShowModels ? ". \(Gauge.Part.summary(dial.parts))" : ""
        switch dial.window {
        case .fiveHour: return fiveHours + models
        case .week: return week + models
        case nil: return "\(fiveHours). \(week)"
        }
    }
}

/// A gauge's name, with "×2" when it's the total of two logins (ADR 0020).
struct GaugeName: View {
    var name: String
    var count = 0
    var isCompact = false

    var body: some View {
        HStack(spacing: 3) {
            Text(name).font(.system(size: isCompact ? 11 : 12, weight: .semibold)).foregroundStyle(.white).truncationMode(.middle)
            if count > 0 {
                Text("×\(count)").font(.system(size: isCompact ? 10 : 11, weight: .medium)).foregroundStyle(Surface.secondary).fixedSize()
            }
        }
    }
}

/// Short model breakdown shown while pointing at a dial in one-provider mode.
private struct PartsSummary: View {
    var parts: [Gauge.Part]

    var body: some View {
        let items = Gauge.Part.percents(parts)
        let palette = Preferences.shared.palette
        HStack(spacing: 5) {
            if items.count == 1, let only = items.first {
                Tile().fill(palette.color(only.family)).frame(width: 6, height: 6)
                Text("All \(only.family.name)")
            } else {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    if index > 0 { Text("·").foregroundStyle(Surface.secondary.opacity(0.6)) }
                    HStack(spacing: 4) {
                        Tile().fill(palette.color(item.family)).frame(width: 6, height: 6)
                        Text("\(item.family.name) \(item.percent)%")
                    }
                }
            }
        }
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(Surface.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.85)
    }
}

/// The five hours, or the week. It's one graphic either way: the same segments light up to another level.
struct GaugeGraphic: View {
    var gauge: Gauge
    var layout: GlanceLayout
    var isFilled: Bool
    var isWeek = false
    var modelParts: [Gauge.Part] = []
    var isCompact = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let size: CGFloat = 104, compactSize: CGFloat = 78
    private var size: CGFloat { isCompact ? Self.compactSize : Self.size }

    private var limit: Limit { isWeek ? gauge.week : gauge.fiveHour }
    private var bands: [(Color, Double)] {
        let palette = Preferences.shared.palette
        return Gauge.Part.ordered(modelParts).map { (palette.color($0.family), $0.share) }
    }

    var body: some View {
        Group {
            switch layout {
            case .rings: ring
            case .meters: meter
            }
        }
        .frame(width: isCompact ? DialGrid.pitch - 4 : 110, height: size)
        .animation(reduceMotion || !isFilled ? nil : .easeOut(duration: 0.22), value: isWeek)
        .animation(reduceMotion || !isFilled ? nil : .easeOut(duration: 0.16), value: modelParts)
    }

    private func peak(of count: Int) -> Peak? {
        guard isWeek, isFilled, let claude = gauge.claudeWeek, claude.lit(of: count) > 0 else { return nil }
        return Peak(segment: claude.lit(of: count) - 1, color: Color(hex: Preferences.shared.palette.hex(.opus)))
    }

    private var window: some View {
        Text(limit.windowLabel)
            .font(.system(size: isCompact ? 9 : 11, weight: isWeek ? .semibold : .regular))
            .foregroundStyle(isWeek ? Color(hex: gauge.accent) : Surface.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .switchesAtOnce()
    }
    private func percent(_ size: CGFloat) -> some View { RollingText(limit.percent).font(.figure(size)).foregroundStyle(.white) }

    private var ring: some View {
        let count = isCompact ? RingTicks.compactCount : RingTicks.count
        let lit = limit.lit(of: count)
        return RingTicks(
            level: isFilled ? Double(lit) : 0, lit: lit, pace: limit.pace, week: isWeek ? 1 : 0,
            accent: gauge.accent, bands: bands, peak: peak(of: count), isCompact: isCompact)
            .modifier(Filling(isFilled: isFilled, lit: lit))
            .frame(width: size)
            .overlay { VStack(spacing: isCompact ? 0.5 : 1) { percent(isCompact ? 12 : 16); window }.frame(maxWidth: isCompact ? 48 : 66) }
    }

    private var meter: some View {
        let count = isCompact ? MeterBlocks.compactCount : MeterBlocks.count
        let lit = limit.lit(of: count)
        return VStack(alignment: .leading, spacing: isCompact ? 4 : 6) {
            HStack(alignment: .firstTextBaseline, spacing: isCompact ? 4 : 5) { percent(isCompact ? 13 : 17); window }
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                // Keep wide labels such as "100% Completions" inside the column so they never collide with neighbors.
                .frame(width: isCompact ? 76 : 100, height: isCompact ? 16 : 20, alignment: .leading)
                // The pace mark sits outside, so the number lines up with the blocks.
                .padding(.leading, MeterBlocks.margin)
            MeterBlocks(
                level: isFilled ? Double(lit) : 0, lit: lit, pace: limit.pace, week: isWeek ? 1 : 0,
                accent: gauge.accent, bands: bands, peak: peak(of: count), isCompact: isCompact)
                .modifier(Filling(isFilled: isFilled, lit: lit))
        }
        .padding(.trailing, MeterBlocks.margin)
    }
}

/// One segment lit on its own, at another limit's level.
private struct Peak: Equatable {
    var segment: Int
    var color: Color
}

/// Every level gets there together, one step after another, in about the time the panel takes to open.
private struct Filling: ViewModifier {
    var isFilled: Bool
    var lit: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .animation(reduceMotion || !isFilled ? nil : .linear(duration: 0.24), value: isFilled)
            .animation(reduceMotion ? nil : .linear(duration: 0.2), value: lit)
    }
}

private func bandColor(at place: Double, bands: [(Color, Double)], fallback: Color) -> Color {
    guard !bands.isEmpty else { return fallback }
    var sum = 0.0
    for (color, share) in bands {
        sum += share
        if place <= sum { return color }
    }
    return bands.last?.0 ?? fallback
}

/// Forty lines around a circle, 2.5% each, lighting up clockwise from the top (32 lighter ticks when compact).
private struct RingTicks: View, Animatable {
    static let count = 40
    static let compactCount = 32

    var level: Double
    var lit: Int
    var pace: Double?
    /// 0 for the five hours, 1 for the week, and in between while one turns into the other.
    var week: Double
    var accent: UInt32
    var bands: [(Color, Double)] = []
    var peak: Peak?
    var isCompact = false
    nonisolated var animatableData: AnimatablePair<AnimatablePair<Double, Double>, Double> {
        get { .init(.init(level, pace ?? 0), week) }
        set { level = newValue.first.first; if pace != nil { pace = newValue.first.second }; week = newValue.second }
    }

    var body: some View {
        let count = isCompact ? Self.compactCount : Self.count
        let base = Surface.lit(week: week, accent: accent), unlit = Surface.unlit
        let span = max(Double(lit), level, 1)
        let inset: CGFloat = isCompact ? 5.5 : 7
        let spoke: CGFloat = isCompact ? 7.5 : 10
        let stroke: CGFloat = isCompact ? 2.25 : 3
        Canvas { context, size in
            let middle = CGPoint(x: size.width / 2, y: size.height / 2), outer = size.width / 2 - inset
            func line(at turn: Double, from inner: CGFloat, to outer: CGFloat) -> Path {
                let x = sin(turn * 2 * .pi), y = -cos(turn * 2 * .pi)
                return Path {
                    $0.move(to: CGPoint(x: middle.x + x * inner, y: middle.y + y * inner))
                    $0.addLine(to: CGPoint(x: middle.x + x * outer, y: middle.y + y * outer))
                }
            }
            for i in 0..<count {
                let color: Color = if i == peak?.segment {
                    peak!.color
                } else if level >= Double(i) + 0.5 {
                    bandColor(at: (Double(i) + 0.5) / span, bands: bands, fallback: base)
                } else {
                    unlit
                }
                context.stroke(line(at: Double(i) / Double(count), from: outer - spoke, to: outer), with: .color(color),
                               lineWidth: stroke)
            }
            if let pace {
                // Outside, like the meters' mark, so it's never lost among lit segments.
                var mark = context
                mark.translateBy(x: middle.x, y: middle.y)
                mark.rotate(by: .degrees(min(max(pace, 0), 1) * 360 + 90))
                let markRect = isCompact ? CGRect(x: -size.width / 2, y: -2.75, width: 4, height: 5.5) : CGRect(x: -size.width / 2, y: -3.5, width: 5, height: 7)
                mark.fill(PaceMark().path(in: markRect), with: .color(.white))
            }
        }
    }
}

/// Fifteen blocks, switching on from the bottom (twelve when compact).
private struct MeterBlocks: View, Animatable {
    static let count = 15
    static let compactCount = 12
    private static let gap: CGFloat = 1.5
    static func row(_ i: Int, of total: Int, in size: CGSize) -> CGRect {
        let step = (size.height + gap) / CGFloat(total)
        return CGRect(x: 0, y: size.height - CGFloat(i + 1) * step + gap, width: size.width, height: step - gap)
    }

    /// Room beside the blocks for the pace mark.
    static let margin: CGFloat = 8

    var level: Double
    var lit: Int
    var pace: Double?
    /// 0 for the five hours, 1 for the week, and in between while one turns into the other.
    var week: Double
    var accent: UInt32
    var bands: [(Color, Double)] = []
    var peak: Peak?
    var isCompact = false
    nonisolated var animatableData: AnimatablePair<AnimatablePair<Double, Double>, Double> {
        get { .init(.init(level, pace ?? 0), week) }
        set { level = newValue.first.first; if pace != nil { pace = newValue.first.second }; week = newValue.second }
    }

    var body: some View {
        let count = isCompact ? Self.compactCount : Self.count
        let base = Surface.lit(week: week, accent: accent), unlit = Surface.unlit
        let span = max(Double(lit), level, 1)
        Canvas { context, size in
            let left = Self.margin, wide = size.width - left
            for i in 0..<count {
                let row = Self.row(i, of: count, in: size), y = row.minY, height = row.height
                let color: Color = if i == peak?.segment {
                    peak!.color
                } else if level >= Double(i) + 0.5 {
                    bandColor(at: (Double(i) + 0.5) / span, bands: bands, fallback: base)
                } else {
                    unlit
                }
                context.fill(Path(tile: CGRect(x: left, y: y, width: wide, height: height)), with: .color(color))
            }
            if let pace {
                let y = size.height * (1 - min(max(pace, 0), 1))
                let markRect = isCompact ? CGRect(x: 0.5, y: min(max(y - 2.75, 0), size.height - 5.5), width: 4, height: 5.5) : CGRect(x: 0, y: min(max(y - 3.5, 0), size.height - 7), width: 5, height: 7)
                context.fill(PaceMark().path(in: markRect), with: .color(.white))
            }
        }
    }
}

/// A small pointer at where steady use would be by now.
struct PaceMark: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.maxX, y: rect.midY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}
