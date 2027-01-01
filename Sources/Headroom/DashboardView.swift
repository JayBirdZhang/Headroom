import SwiftUI

/// Pointing at something previews it; clicking keeps it. The same three questions are always answered
/// in the same places: how much, by which model, doing what.
struct DashboardView: View {
    var data: DashboardData?
    var progress: Double?
    var isReading = false
    @Binding var range: DashboardRange
    var openSettings: () -> Void = {}
    /// A new version, which Settings says more about.
    var hasNews = false
    /// Accounts a grouped dial stands for, so each one's limits are somewhere (ADR 0020).
    var accounts: [Gauge] = []

    @Bindable private var preferences = Preferences.shared
    @State private var only: ModelFamily?
    @State private var pointedDay: Int?
    @State private var openDay: Int?
    @State private var pointedHour: Int?
    private var heatOpen: HeatGrid.Cell?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let width: CGFloat = 840
    private static let side: CGFloat = 200
    /// Fixed, so the window is the same size while history is still being read.
    private static let top: CGFloat = 252
    private static let bottom: CGFloat = 196
    private var motion: Animation? { reduceMotion ? nil : .timingCurve(0.2, 0.8, 0.2, 1, duration: 0.2) }

    /// For snapshots, which have no pointer.
    init(
        data: DashboardData?, progress: Double? = nil, isReading: Bool = false, range: Binding<DashboardRange>, openSettings: @escaping () -> Void = {},
        hasNews: Bool = false, accounts: [Gauge] = [], only: ModelFamily? = nil, pointedDay: Int? = nil, openDay: Int? = nil, pointedHour: Int? = nil, heatOpen: HeatGrid.Cell? = nil
    ) {
        self.heatOpen = heatOpen
        self.data = data
        self.progress = progress
        self.isReading = isReading
        _range = range
        self.openSettings = openSettings
        self.hasNews = hasNews
        self.accounts = accounts
        _only = State(initialValue: only)
        _pointedDay = State(initialValue: pointedDay)
        _openDay = State(initialValue: openDay)
        _pointedHour = State(initialValue: pointedHour)
    }

    var body: some View {
        WindowPage(width: Self.width, spacing: 28, bottom: 28) {
            if let data, !data.isEmpty {
                let day = (openDay ?? pointedDay).flatMap { data.days.indices.contains($0) ? data.days[$0] : nil }
                let total = day?.total(only) ?? data.total(only)
                header(data, day: day, total: total)
                if !accounts.isEmpty { AccountLimits(accounts: accounts) }
                HStack(alignment: .top, spacing: 40) {
                    chart(data)
                    // Scrolls once there are more models than fit beside the chart.
                    ViewThatFits(in: .vertical) {
                        ModelList(data: data, day: day, only: $only)
                        ScrollView { ModelList(data: data, day: day, only: $only).padding(.top, 3) }.scrollIndicators(.never)
                    }
                    .frame(width: Self.side)
                }
                .frame(height: Self.top, alignment: .top)
                HStack(alignment: .top, spacing: 40) {
                    HeatGrid(days: data.days, only: only, initialOpen: heatOpen).equatable()
                    stats(total).frame(width: Self.side, alignment: .leading)
                }
                .frame(height: Self.bottom, alignment: .top)
            } else if isReading || progress != nil {
                header(nil, day: nil, total: Activity())
                if !accounts.isEmpty { AccountLimits(accounts: accounts) }
                VStack(spacing: 10) {
                    if let progress { ProgressView(value: progress).frame(width: 220) } else { ProgressView() }
                    Text("Reading your history").foregroundStyle(Surface.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: Self.top + 28 + Self.bottom)
            } else {
                header(data, day: nil, total: Activity())
                if !accounts.isEmpty { AccountLimits(accounts: accounts) }
                Text(data.map { "No history in the last \($0.range.label)" } ?? "No history yet")
                    .foregroundStyle(Surface.secondary)
                    .frame(maxWidth: .infinity, minHeight: Self.top + 28 + Self.bottom)
            }
        }
        .animation(motion, value: Shown(range: data?.range, only: only, openDay: openDay, pointedDay: pointedDay, measure: measure, chart: preferences.chart))
        .onChange(of: data?.range) { openDay = nil; pointedDay = nil }
        .onChange(of: openDay) { pointedHour = nil }
        .onExitCommand { if openDay != nil { openDay = nil } else { only = nil } }
    }

    /// Everything that animates when it changes.
    private struct Shown: Equatable {
        var range: DashboardRange?
        var only: ModelFamily?
        var openDay: Int?
        var pointedDay: Int?
        var measure: Measure
        var chart: ChartStyle
    }

    // MARK: How much

    private var measure: Measure { preferences.measure }

    private func header(_ data: DashboardData?, day: DashboardData.Day?, total: Activity) -> some View {
        let hour = openDay == nil ? nil : pointedHour
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 10) {
                RollingText(measure.text(hour.map { measure.of(total, hour: $0) } ?? measure.of(total)), font: .figure(42))
                Spacer()
                Segments(options: Measure.allCases, chosen: $preferences.measure, name: \.name)
                Segments(options: DashboardRange.allCases, chosen: $range, name: \.label)
                Button(action: openSettings) {
                    Image(systemName: "gearshape").font(.system(size: 14)).frame(width: 32, height: 32).contentShape(.rect)
                        .overlay(alignment: .topTrailing) { if hasNews { NewsDot().padding(5) } }
                }
                .buttonStyle(HoverButton())
                .accessibilityLabel(hasNews ? "Settings, new version" : "Settings")
            }
            // The whole width and never a second line, which would resize the window while pointing at days.
            Text(caption(data, day: day, hour: hour)).lineLimit(1).foregroundStyle(Surface.secondary).switchesAtOnce()
        }
    }

    private func caption(_ data: DashboardData?, day: DashboardData.Day?, hour: Int?) -> String {
        guard let data else { return " " }
        let unit = measure == .cost ? "at API prices" : "tokens"
        let what = only.map { "\($0.name) \(unit)" } ?? unit
        guard let day else {
            return "\(what), last \(data.range.label)" + (data.hasUnpriced && measure == .cost ? ", without models that have no price" : "")
        }
        var parts = [When.wideDate(day.date)]
        if measure == .tokens { parts.insert(what, at: 0) }
        if let hour {
            parts.append("\(hourLabel(hour)) to \(hourLabel(hour + 1))" + (measure == .cost ? ", estimated" : ""))
            return parts.joined(separator: ", ")
        }
        var activeSum = 0.0, activeCount = 0
        for d in data.days {
            let v = d.value(for: measure, only: only)
            if v > 0 { activeSum += v; activeCount += 1 }
        }
        let value = day.value(for: measure, only: only)
        if value > 0, activeCount > 1 {
            let times = value / (activeSum / Double(activeCount))
            parts.append("\(times.formatted(.number.precision(.fractionLength(times < 10 ? 1 : 0))))× a typical active day")
        }
        return parts.joined(separator: ", ")
    }

    // MARK: When

    @ViewBuilder private func chart(_ data: DashboardData) -> some View {
        if let openDay, data.days.indices.contains(openDay) {
            let day = data.days[openDay]
            VStack(alignment: .leading, spacing: 10) {
                Button { self.openDay = nil } label: {
                    Label("All \(data.range.label)", systemImage: "chevron.left").padding(.horizontal, 8).frame(height: 24)
                }
                .buttonStyle(HoverButton())
                .padding(.leading, -8)
                chartView(
                    values: hourlyBarValues(for: day),
                    labels: [0: hourLabel(0), 6: hourLabel(6), 12: hourLabel(12), 18: hourLabel(18)],
                    name: hourLabel, pointed: $pointedHour, byModel: data.isSingleMaker)
            }
            .id("day \(openDay)")
            .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 8)), removal: .opacity))
        } else {
            chartView(
                values: dailyBarValues(for: data.days), labels: dateLabels(data),
                name: { data.range == .week ? When.shortWeekday(data.days[$0].date) : When.shortMonthDay(data.days[$0].date) },
                pointed: $pointedDay,
                open: { if data.days[$0].totalTokens(only) > 0 { pointedDay = nil; openDay = $0 } },
                byModel: data.isSingleMaker)
                .id("range \(data.range.rawValue)")
                .transition(.opacity)
        }
    }

    @ViewBuilder private func chartView(
        values: [[ModelFamily: Double]], labels: [Int: String], name: @escaping (Int) -> String,
        pointed: Binding<Int?>, open: ((Int) -> Void)? = nil, byModel: Bool
    ) -> some View {
        switch preferences.chart {
        case .bars:
            BarChart(values: values, measure: measure, labels: labels, name: name, pointed: pointed, open: open)
        case .line:
            LineChart(values: values, measure: measure, labels: labels, name: name, pointed: pointed, open: open, byModel: byModel)
        }
    }

    private func dailyBarValues(for days: [DashboardData.Day]) -> [[ModelFamily: Double]] {
        let measure = measure
        let only = only
        return days.map { day in
            if let only {
                guard let activity = day.models[only] else { return [:] }
                return [only: measure.of(activity)]
            }
            var result = [ModelFamily: Double](minimumCapacity: day.models.count)
            for (family, activity) in day.models {
                result[family] = measure.of(activity)
            }
            return result
        }
    }

    private func hourlyBarValues(for day: DashboardData.Day) -> [[ModelFamily: Double]] {
        let isCost = measure == .cost
        let entries: [(family: ModelFamily, activity: Activity, hourTotal: Double)] = day.models.compactMap { family, activity in
            guard only == nil || only == family else { return nil }
            let sum = isCost ? activity.hours.reduce(0, +) : 0
            return (family, activity, sum)
        }
        return (0..<24).map { hour in
            var result = [ModelFamily: Double](minimumCapacity: entries.count)
            for entry in entries {
                if isCost {
                    result[entry.family] = entry.hourTotal > 0 ? entry.activity.cost * entry.activity.hours[hour] / entry.hourTotal : 0
                } else {
                    result[entry.family] = entry.activity.hours[hour]
                }
            }
            return result
        }
    }

    private func dateLabels(_ data: DashboardData) -> [Int: String] {
        let last = data.days.count - 1
        switch data.range {
        case .week:
            return Dictionary(uniqueKeysWithValues: data.days.enumerated().map { ($0, When.shortWeekday($1.date)) })
        case .month, .quarter:
            let step = data.range == .month ? 7 : 14
            return Dictionary(uniqueKeysWithValues: stride(from: last, through: 0, by: -step).map {
                ($0, $0 == last ? "Today" : When.shortMonthDay(data.days[$0].date))
            })
        }
    }

    // MARK: Doing what

    private func stats(_ total: Activity) -> some View {
        let minutes = Int(total.agentSeconds / 60)
        let lines = total.linesAdded + total.linesRemoved
        return VStack(alignment: .leading, spacing: 14) {
            Stat(value: minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m", label: "agent time")
            Stat(value: total.toolCalls.formatted(), label: "tool calls")
            Stat(value: lines.formatted(), label: "lines changed", added: total.linesAdded, removed: total.linesRemoved)
        }
    }
}

func money(_ value: Double) -> String {
    // API prices are in dollars everywhere, so a plain "$" is clearer than a region's "US$".
    "$" + value.formatted(.number.precision(.fractionLength(value >= 100 ? 0 : 2)))
}

/// "1.2B", "45M", "820K".
func count(_ value: Double) -> String {
    switch value {
    case 1e9...: (value / 1e9).formatted(.number.precision(.fractionLength(1))) + "B"
    case 1e6...: (value / 1e6).formatted(.number.precision(.fractionLength(value < 1e7 ? 1 : 0))) + "M"
    case 1e3...: (value / 1e3).formatted(.number.precision(.fractionLength(0))) + "K"
    default: "\(Int(value))"
    }
}

func tokens(_ value: Double) -> String { count(value) + " tokens" }

func hourLabel(_ hour: Int) -> String { When.hourLabel(hour) }

struct Stat: View {
    var value: String
    var label: String
    var added = 0
    var removed = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            RollingText(value, font: .figure(20))
            HStack(spacing: 8) {
                Text(label).foregroundStyle(Surface.secondary)
                if added + removed > 0 {
                    HStack(spacing: 6) {
                        Text("+" + added.formatted()).foregroundStyle(Preferences.shared.palette.added)
                        Text("−" + removed.formatted()).foregroundStyle(Preferences.shared.palette.removed)
                    }
                    .font(.system(size: 11).monospacedDigit())
                    .switchesAtOnce()
                }
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }
}

extension View {
    /// Two sentences in one place are unreadable halfway through a crossfade, so this one just switches.
    func switchesAtOnce() -> some View { transaction { $0.animation = nil } }
}

struct NewsDot: View {
    var body: some View { Circle().fill(Surface.primary).frame(width: 5, height: 5) }
}

struct HoverButton: ButtonStyle {
    @State private var isPointed = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isPointed ? Surface.primary : Surface.secondary)
            .background(Surface.raised.opacity(isPointed ? 1 : 0), in: .rect(cornerRadius: 8))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(.rect)
            .onHover { isPointed = $0 }
            .animation(.easeOut(duration: 0.12), value: isPointed)
    }
}

/// A switch between a few words. The chosen one is marked by a tile that slides.
struct Segments<Option: Hashable & Identifiable>: View {
    var options: [Option]
    @Binding var chosen: Option
    var name: (Option) -> String
    @State private var pointed: Option?
    @Namespace private var space

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options) { option in
                Button { withAnimation(.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.2)) { chosen = option } } label: {
                    Text(name(option))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(option == chosen || option == pointed ? Surface.primary : Surface.secondary)
                        .padding(.horizontal, 12)
                        .frame(height: 28)
                        .background {
                            if option == chosen {
                                RoundedRectangle(cornerRadius: 7).fill(Surface.chosen).shadow(color: .black.opacity(0.08), radius: 1, y: 0.5)
                                    .matchedGeometryEffect(id: "chosen", in: space)
                            }
                        }
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .onHover { pointed = $0 ? option : pointed == option ? nil : pointed }
                .accessibilityAddTraits(option == chosen ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Surface.raised, in: .rect(cornerRadius: 9))
    }
}

/// A share of a whole, as lit segments lying down.
struct SegmentBar: View, Animatable {
    static let count = 30
    var share: Double
    var color: Color
    nonisolated var animatableData: Double {
        get { share }
        set { share = newValue }
    }

    var body: some View {
        let count = Self.count
        let lit = share > 0 ? max(Int((share * Double(count)).rounded()), 1) : 0
        let unlit = Surface.unlit
        ZStack {
            DrawnShape { rect in
                let step = (rect.width + 1.5) / CGFloat(count), tileWidth = step - 1.5
                var path = Path()
                for i in lit..<count {
                    path.addTile(CGRect(x: CGFloat(i) * step, y: 0, width: tileWidth, height: rect.height))
                }
                return path
            }.fill(unlit)
            DrawnShape { rect in
                let step = (rect.width + 1.5) / CGFloat(count), tileWidth = step - 1.5
                var path = Path()
                for i in 0..<min(lit, count) {
                    path.addTile(CGRect(x: CGFloat(i) * step, y: 0, width: tileWidth, height: rect.height))
                }
                return path
            }.fill(color)
        }
        .transaction { $0.animation = nil }
    }
}

/// The key, the model split and the filter in one. Click a model to see only its work.
struct ModelList: View {
    var data: DashboardData
    var day: DashboardData.Day?
    @Binding var only: ModelFamily?
    @State private var pointed: ModelFamily?

    private func rows(measure: Measure) -> (items: [(ModelFamily, Double)], total: Double) {
        // Ranked over the whole range, so rows stay put while pointing at days.
        let totals = data.ranked(by: measure)
        var items: [(ModelFamily, Double)] = []
        items.reserveCapacity(totals.count)
        var sum = 0.0
        for item in totals {
            let value = day.map { $0.value(for: measure, only: item.family) }
                ?? (measure == .cost ? item.cost : item.tokens)
            items.append((item.family, value))
            sum += value
        }
        return (items, max(sum, 0.000_1))
    }

    var body: some View {
        let measure = Preferences.shared.measure
        let (values, total) = rows(measure: measure)
        let canFilter = values.count > 1 || only != nil
        let isDense = values.count > 5
        VStack(alignment: .leading, spacing: isDense ? 1 : 2) {
            ForEach(values, id: \.0) { family, value in
                if canFilter {
                    Button { only = only == family ? nil : family } label: { row(family, text: measure.text(value), share: value / total, isDense: isDense) }
                        .buttonStyle(.plain)
                        .onHover { pointed = $0 ? family : pointed == family ? nil : pointed }
                        .accessibilityAddTraits(only == family ? .isSelected : [])
                } else {
                    row(family, text: measure.text(value), share: value / total, isDense: isDense)
                }
            }
            if only != nil {
                Button("Show every model") { only = nil }
                    .buttonStyle(HoverButton())
                    .padding(.top, isDense ? 2 : 6).padding(.leading, 8)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, -8)
        .padding(.top, isDense ? -3 : -6)
    }

    private func row(_ family: ModelFamily, text: String, share: Double, isDense: Bool) -> some View {
        let color = Preferences.shared.palette.color(family)
        return VStack(spacing: isDense ? 4 : 6) {
            HStack(spacing: 8) {
                Tile().fill(color).frame(width: 9, height: 9)
                Text(family.name)
                Spacer()
                RollingText(text, font: .monospacedDigitSystemFont(ofSize: 13, weight: .regular)).foregroundStyle(Surface.secondary)
            }
            SegmentBar(share: share, color: color).frame(height: 5)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, isDense ? 2.5 : 6)
        .background(Surface.raised.opacity(only == family ? 1 : pointed == family ? 0.6 : 0), in: .rect(cornerRadius: 8))
        .opacity(only == nil || only == family ? 1 : 0.5)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

/// Every account of a grouped dial, with its limits, above the history (ADR 0020).
private struct AccountLimits: View {
    var accounts: [Gauge]

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 20, alignment: .leading), count: 3), alignment: .leading, spacing: 10) {
            ForEach(accounts) { gauge in
                VStack(alignment: .leading, spacing: 2) {
                    Text(gauge.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Text(Self.summary(gauge)).font(.system(size: 11).monospacedDigit()).foregroundStyle(Surface.secondary).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    /// "62% of 5 hours · 31% of week", or why there's no number.
    static func summary(_ gauge: Gauge, now: Date = Date()) -> String {
        if let problem = gauge.problem { return problem.glanceLabel(now: now) }
        return [Limit.Window.fiveHour, .week].filter(gauge.windows.contains).map {
            let limit = $0 == .week ? gauge.week : gauge.fiveHour
            let period = (limit.windowLabel == "Week" || limit.windowLabel == "Month") ? limit.windowLabel.lowercased() : limit.windowLabel
            return "\(limit.percent) of \(period)"
        }.joined(separator: " · ")
    }
}
