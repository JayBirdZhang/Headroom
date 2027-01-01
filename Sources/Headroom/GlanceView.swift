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
    /// How far each side of the panel goes as it opens. The buttons go as far in the same animation, so they stay put beside the edge.
    var travel: CGFloat = 0
    var hover = GlanceHover.none
    /// The dial being pointed at: a provider id (shows its week) or a one-provider dial id (shows its models).
    var pointed: Dial.ID?
    var drag: () -> Reorder? = { nil }
    /// Panel width, narrower when showing two dials or fewer.
    var width = GlanceView.width
    /// Below the notch. Tall enough for the sentence or not, whatever the gauges say by now: they hold still while the glance is open.
    var height = sentenceHeight
    /// A new version, which Settings says more about.
    var hasNews = false

    static let padding: CGFloat = 14
    static let width: CGFloat = 400
    /// The height below the bar with a sentence and without one (wide vs narrow).
    static let sentenceHeight: CGFloat = 196, plainHeight: CGFloat = 168
    static let narrowSentenceHeight: CGFloat = 186, narrowPlainHeight: CGFloat = 158

    /// Two dials or fewer fit in a smaller panel with an icon Dashboard button beside the notch.
    static func isNarrow(_ gauges: [Gauge]) -> Bool { Dial.make(gauges).count <= 2 }
    static func plainHeight(for gauges: [Gauge]) -> CGFloat {
        isNarrow(gauges) ? narrowPlainHeight : plainHeight + DialGrid(count: Dial.make(gauges).count).extraHeight
    }
    static func sentenceHeight(for gauges: [Gauge]) -> CGFloat {
        plainHeight(for: gauges) + sentenceHeight - plainHeight
    }

    /// The row beside the notch, with the buttons. Displays without a notch get one as well.
    static func bar(_ notchHeight: CGFloat) -> CGFloat { max(notchHeight, 30) }

    /// Width that fits the dials and clears the real notch on both sides.
    static func width(for gauges: [Gauge], notch: CGSize = CGSize(width: 185, height: 32)) -> CGFloat {
        let count = Dial.make(gauges).count
        // A fourth beside the others needs a column more (ADR 0020).
        guard count <= 2 else { return width + CGFloat(max((DialGrid(count: count).rows.max() ?? 0) - 3, 0)) * DialGrid.pitch }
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
        if grid.rows.count > 1 { return grid.index(at: point, width: w).map { dials[$0] } }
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

    /// Whether a point measured from the bottom left corner is on a dial's graphic, not its name, its time or the space around them.
    static func isOnGraphic(_ point: CGPoint, gauges: [Gauge], width: CGFloat) -> Bool {
        let dials = Dial.make(gauges), grid = DialGrid(count: dials.count), plain = plainHeight(for: gauges)
        func hit(_ index: Int, of count: Int, pitch: CGFloat, top: CGFloat, _ size: CGSize) -> Bool {
            let middle = width / 2 + (CGFloat(index) - CGFloat(count - 1) / 2) * pitch
            return abs(point.x - middle) <= size.width / 2 && point.y <= top && point.y >= top - size.height
        }
        let pitch = Dial.arePair(dials) ? GaugeRow.pairPitch : (width - 2 * padding) / CGFloat(max(dials.count, 1))
        let size = CGSize(width: GaugeGraphic.width, height: GaugeGraphic.size)
        if grid.rows.count > 1 {
            return grid.rows.indices.contains { row in
                let top = plain - 12 - CGFloat(row) * (DialGrid.rowHeight + DialGrid.rowGap)
                return (0..<grid.rows[row]).contains { hit($0, of: grid.rows[row], pitch: DialGrid.pitch, top: top, size) }
            }
        }
        return dials.indices.contains { hit($0, of: dials.count, pitch: pitch, top: plain - (isNarrow(gauges) ? 8 : 12), size) }
    }

    /// Which dial reacts to pointing: swaps a multi-provider gauge to its week, or shows a one-provider dial's models.
    static func pointed(at point: CGPoint, gauges: [Gauge], width: CGFloat? = nil) -> Dial.ID? {
        guard let hit = dial(at: point, gauges: gauges, width: width),
              isOnGraphic(point, gauges: gauges, width: width ?? Self.width(for: gauges)) else { return nil }
        if hit.showsModelsOnHover { return hit.reactsToPointing ? hit.id : nil }
        // One that always shows its week still says what can be used of it.
        return hit.inView && hit.usable == nil ? nil : hit.id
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
            .animation(.easeOut(duration: 0.12), value: hover)
            .offset(x: isOpen ? 0 : travel)
            .padding(.leading, width - dash.upperBound - Self.padding)
            .accessibilityLabel("Dashboard")
            Spacer(minLength: 0)
            Group {
                button("gearshape", .settings)
                    .overlay(alignment: .topTrailing) { if hasNews { NewsDot().padding(3) } }
                button("power", .quit)
            }
            .animation(.easeOut(duration: 0.12), value: hover)
            .offset(x: isOpen ? 0 : -travel)
        }
        .padding(.trailing, Self.power.lowerBound - Self.padding)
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

    /// "~10%".
    static func about(_ share: Double) -> String { "~\(Int((share * 100).rounded()))%" }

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

    /// Whether pointing at one of a single app's dials shows anything more.
    var reactsToPointing: Bool { canShowModels || (window == .week && usable != nil) }
    var usable: Double? { gauge.problem == nil ? gauge.usable : nil }
    /// What can still be used of the week, only while the week is pointed at.
    func usable(pointed: Dial.ID?) -> Double? { pointed == id && isWeek(pointed: pointed) ? usable : nil }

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
        } else {
            // ⌘-dragging works in one row only (ADR 0020).
            let isOneRow = grid.rows.count == 1
            VStack(spacing: DialGrid.rowGap) {
                ForEach(grid.ranges, id: \.lowerBound) { range in
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(dials[range]) { dial in
                            GaugeColumn(dial: dial, layout: layout, isFilled: isFilled, pointed: pointed)
                                .frame(maxWidth: isOneRow ? .infinity : DialGrid.pitch)
                                .frame(height: isOneRow ? nil : DialGrid.rowHeight, alignment: .top)
                                .contentShape(.rect)
                                .onHover { hovering in
                                    if !hovering { point(nil); return }
                                    if dial.showsModelsOnHover { point(dial.reactsToPointing ? dial.id : nil) }
                                    else { point(dial.inView ? nil : dial.id) }
                                }
                                .reorders(dial.gauge.id, .horizontal, isOneRow ? drag : { nil })
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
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
                    GaugeGraphic(gauge: gauge, layout: layout, isFilled: isFilled, isWeek: dial.window == .week, modelParts: parts, usable: dial.usable(pointed: pointed))
                        .frame(width: colWidth)
                        .contentShape(.rect)
                        .onHover { point($0 && dial.reactsToPointing ? dial.id : nil) }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(gauge.spokenName), \(dial.window == .week ? gauge.week.windowLabel.lowercased() : gauge.fiveHour.windowLabel.lowercased())")
                        .accessibilityValue(GaugeColumn.spoken(dial))
                }
            }
            VStack(spacing: 1) {
                GaugeName(name: gauge.name, count: gauge.count, note: dials.lazy.compactMap { $0.usable(pointed: pointed) }.first.map { "\(Gauge.about($0)) of the week usable" })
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

    var body: some View {
        let gauge = dial.gauge
        let showingModels = dial.showsModels(pointed: pointed)
        VStack(spacing: 0) {
            GaugeGraphic(gauge: gauge, layout: layout, isFilled: isFilled, isWeek: dial.isWeek(pointed: pointed), modelParts: showingModels ? dial.parts : [], usable: dial.usable(pointed: pointed))
            VStack(spacing: 1) {
                GaugeName(name: gauge.name, count: gauge.count, note: dial.usable(pointed: pointed).map { "\(Gauge.about($0)) usable" })
                if showingModels {
                    PartsSummary(parts: dial.parts).frame(height: 14).switchesAtOnce()
                } else {
                    Text(dial.status(pointed: pointed))
                        .font(.system(size: 11)).foregroundStyle(dial.warns(pointed: pointed) ? Surface.warning : Surface.secondary)
                        .frame(height: 14)
                }
            }
            .padding(.top, 8)
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(gauge.spokenName)
        .accessibilityValue(Self.spoken(dial))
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
            + (dial.usable.map { ", about \(Int(($0 * 100).rounded()))% more usable before then" } ?? "")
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
    /// What can still be used, while the week is pointed at: "~10% usable".
    var note: String?

    var body: some View {
        if let note {
            // The name matters more, so beside a long one only the amount is left.
            ViewThatFits(in: .horizontal) {
                line(note).fixedSize()
                line(String(note.prefix { $0 != " " }))
            }
        } else {
            line(nil)
        }
    }

    private func line(_ note: String?) -> some View {
        HStack(spacing: note == nil ? 3 : 4) {
            Text(name).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white).truncationMode(.middle)
            if count > 0 {
                Text("×\(count)").font(.system(size: 11, weight: .medium)).foregroundStyle(Surface.secondary).fixedSize()
            }
            if let note { Text(note).font(.system(size: 11)).foregroundStyle(Surface.secondary).fixedSize() }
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
    /// What can still be used of the week. Those segments are half lit, and the unlit ones after them will be lost.
    var usable: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let size: CGFloat = 104, width: CGFloat = 110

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
        .frame(width: Self.width, height: Self.size)
        .animation(reduceMotion || !isFilled ? nil : .easeOut(duration: 0.22), value: isWeek)
        .animation(reduceMotion || !isFilled ? nil : .easeOut(duration: 0.16), value: modelParts)
    }

    private func peak(of count: Int) -> Peak? {
        guard isWeek, isFilled, let claude = gauge.claudeWeek, claude.lit(of: count) > 0 else { return nil }
        return Peak(segment: claude.lit(of: count) - 1, color: Color(hex: Preferences.shared.palette.hex(.opus)))
    }

    private func reach(of count: Int) -> Int {
        guard let usable, let used = limit.used else { return 0 }
        return min(max(Int(((used + usable) * Double(count)).rounded()), limit.lit(of: count) + 1), count)
    }

    private var window: some View {
        Text(limit.windowLabel)
            .font(.system(size: 11, weight: isWeek ? .semibold : .regular))
            .foregroundStyle(isWeek ? Color(hex: gauge.accent) : Surface.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .switchesAtOnce()
    }
    private func percent(_ size: CGFloat) -> some View { RollingText(limit.percent, font: .figure(size)).foregroundStyle(.white) }

    private var ring: some View {
        let count = RingTicks.count
        let lit = limit.lit(of: count)
        return RingTicks(
            level: isFilled ? Double(lit) : 0, lit: lit, pace: limit.pace, week: isWeek ? 1 : 0,
            accent: gauge.accent, bands: bands, reach: reach(of: count), peak: peak(of: count))
            .modifier(Filling(isFilled: isFilled, lit: lit))
            .frame(width: Self.size)
            .overlay { VStack(spacing: 1) { percent(16); window }.frame(maxWidth: 66) }
    }

    private var meter: some View {
        let count = MeterBlocks.count
        let lit = limit.lit(of: count)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 5) { percent(17); window }
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                // Keep wide labels such as "100% Completions" inside the column so they never collide with neighbors.
                .frame(width: 100, height: 20, alignment: .leading)
                // The pace mark sits outside, so the number lines up with the blocks.
                .padding(.leading, MeterBlocks.margin)
            MeterBlocks(
                level: isFilled ? Double(lit) : 0, lit: lit, pace: limit.pace, week: isWeek ? 1 : 0,
                accent: gauge.accent, bands: bands, reach: reach(of: count), peak: peak(of: count))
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

private nonisolated func bandIndex(at place: Double, shares: [Double]) -> Int? {
    guard !shares.isEmpty else { return nil }
    var sum = 0.0
    for (index, share) in shares.enumerated() {
        sum += share
        if place <= sum { return index }
    }
    return shares.count - 1
}

/// Forty lines around a circle, 2.5% each, lighting up clockwise from the top.
private struct RingTicks: View, Animatable {
    static let count = 40

    var level: Double
    var lit: Int
    var pace: Double?
    /// 0 for the five hours, 1 for the week, and in between while one turns into the other.
    var week: Double
    var accent: UInt32
    var bands: [(Color, Double)] = []
    /// Segments up to this one can still be lit before the reset.
    var reach = 0
    var peak: Peak?
    nonisolated var animatableData: AnimatablePair<AnimatablePair<Double, Double>, Double> {
        get { .init(.init(level, pace ?? 0), week) }
        set { level = newValue.first.first; if pace != nil { pace = newValue.first.second }; week = newValue.second }
    }

    private nonisolated static func addTick(to path: inout Path, index i: Int, count: Int, in rect: CGRect, inset: CGFloat, spoke: CGFloat) {
        let middle = CGPoint(x: rect.midX, y: rect.midY), outer = rect.width / 2 - inset
        let turn = Double(i) / Double(count)
        let x = sin(turn * 2 * .pi), y = -cos(turn * 2 * .pi)
        path.move(to: CGPoint(x: middle.x + x * (outer - spoke), y: middle.y + y * (outer - spoke)))
        path.addLine(to: CGPoint(x: middle.x + x * outer, y: middle.y + y * outer))
    }

    var body: some View {
        let count = Self.count
        let base = Surface.lit(week: week, accent: accent), unlit = Surface.unlit
        let span = max(Double(lit), level, 1)
        let inset: CGFloat = 7
        let spoke: CGFloat = 10
        let stroke: CGFloat = 3
        let level = level, lit = lit, reach = reach, peakSegment = peak?.segment, shares = bands.map(\.1)
        ZStack {
            DrawnShape { rect in
                var path = Path()
                for i in 0..<count where i != peakSegment && level < Double(i) + 0.5 {
                    Self.addTick(to: &path, index: i, count: count, in: rect, inset: inset, spoke: spoke)
                }
                return path
            }.stroke(unlit, lineWidth: stroke)
            if reach > lit {
                DrawnShape { rect in
                    var path = Path()
                    for i in lit..<reach where i != peakSegment {
                        Self.addTick(to: &path, index: i, count: count, in: rect, inset: inset, spoke: spoke)
                    }
                    return path
                }.stroke(base.opacity(0.45), lineWidth: stroke)
            }
            if bands.isEmpty {
                DrawnShape { rect in
                    var path = Path()
                    for i in 0..<count where i != peakSegment && level >= Double(i) + 0.5 {
                        Self.addTick(to: &path, index: i, count: count, in: rect, inset: inset, spoke: spoke)
                    }
                    return path
                }.stroke(base, lineWidth: stroke)
            } else {
                ForEach(bands.indices, id: \.self) { band in
                    DrawnShape { rect in
                        var path = Path()
                        for i in 0..<count where i != peakSegment && level >= Double(i) + 0.5 {
                            if bandIndex(at: (Double(i) + 0.5) / span, shares: shares) == band {
                                Self.addTick(to: &path, index: i, count: count, in: rect, inset: inset, spoke: spoke)
                            }
                        }
                        return path
                    }.stroke(bands[band].0, lineWidth: stroke)
                }
            }
            if let peak {
                DrawnShape { rect in
                    var path = Path()
                    if peak.segment >= 0, peak.segment < count {
                        Self.addTick(to: &path, index: peak.segment, count: count, in: rect, inset: inset, spoke: spoke)
                    }
                    return path
                }.stroke(peak.color, lineWidth: stroke)
            }
            if let pace {
                // Outside, like the meters' mark, so it's never lost among lit segments.
                DrawnShape { rect in
                    let angle = (min(max(pace, 0), 1) * 360 + 90) * .pi / 180
                    let transform = CGAffineTransform(translationX: rect.midX, y: rect.midY).rotated(by: angle)
                    let markRect = CGRect(x: -rect.width / 2, y: -3.5, width: 5, height: 7)
                    return PaceMark().path(in: markRect).applying(transform)
                }.fill(.white)
            }
        }
        .transaction { $0.animation = nil }
    }
}

/// Fifteen blocks, switching on from the bottom.
private struct MeterBlocks: View, Animatable {
    static let count = 15
    private nonisolated static let gap: CGFloat = 1.5
    nonisolated static func row(_ i: Int, of total: Int, in size: CGSize) -> CGRect {
        let step = (size.height + gap) / CGFloat(total)
        return CGRect(x: 0, y: size.height - CGFloat(i + 1) * step + gap, width: size.width, height: step - gap)
    }

    /// Room beside the blocks for the pace mark.
    nonisolated static let margin: CGFloat = 8

    var level: Double
    var lit: Int
    var pace: Double?
    /// 0 for the five hours, 1 for the week, and in between while one turns into the other.
    var week: Double
    var accent: UInt32
    var bands: [(Color, Double)] = []
    /// Segments up to this one can still be lit before the reset.
    var reach = 0
    var peak: Peak?
    nonisolated var animatableData: AnimatablePair<AnimatablePair<Double, Double>, Double> {
        get { .init(.init(level, pace ?? 0), week) }
        set { level = newValue.first.first; if pace != nil { pace = newValue.first.second }; week = newValue.second }
    }

    private nonisolated static func tileRect(_ i: Int, of count: Int, in rect: CGRect) -> CGRect {
        let row = Self.row(i, of: count, in: rect.size)
        return CGRect(x: Self.margin, y: row.minY, width: rect.width - Self.margin, height: row.height)
    }

    var body: some View {
        let count = Self.count
        let base = Surface.lit(week: week, accent: accent), unlit = Surface.unlit
        let span = max(Double(lit), level, 1)
        let level = level, lit = lit, reach = reach, peakSegment = peak?.segment, shares = bands.map(\.1)
        ZStack {
            DrawnShape { rect in
                var path = Path()
                for i in 0..<count where i != peakSegment && level < Double(i) + 0.5 {
                    path.addTile(Self.tileRect(i, of: count, in: rect))
                }
                return path
            }.fill(unlit)
            if reach > lit {
                DrawnShape { rect in
                    var path = Path()
                    for i in lit..<reach where i != peakSegment { path.addTile(Self.tileRect(i, of: count, in: rect)) }
                    return path
                }.fill(base.opacity(0.45))
            }
            if bands.isEmpty {
                DrawnShape { rect in
                    var path = Path()
                    for i in 0..<count where i != peakSegment && level >= Double(i) + 0.5 {
                        path.addTile(Self.tileRect(i, of: count, in: rect))
                    }
                    return path
                }.fill(base)
            } else {
                ForEach(bands.indices, id: \.self) { band in
                    DrawnShape { rect in
                        var path = Path()
                        for i in 0..<count where i != peakSegment && level >= Double(i) + 0.5 {
                            if bandIndex(at: (Double(i) + 0.5) / span, shares: shares) == band {
                                path.addTile(Self.tileRect(i, of: count, in: rect))
                            }
                        }
                        return path
                    }.fill(bands[band].0)
                }
            }
            if let peak {
                DrawnShape { rect in
                    var path = Path()
                    if peak.segment >= 0, peak.segment < count {
                        path.addTile(Self.tileRect(peak.segment, of: count, in: rect))
                    }
                    return path
                }.fill(peak.color)
            }
            if let pace {
                DrawnShape { rect in
                    let y = rect.height * (1 - min(max(pace, 0), 1))
                    let markRect = CGRect(x: 0, y: min(max(y - 3.5, 0), rect.height - 7), width: 5, height: 7)
                    return PaceMark().path(in: markRect)
                }.fill(.white)
            }
        }
        .transaction { $0.animation = nil }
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
