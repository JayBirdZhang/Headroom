import SwiftUI

/// Pointing at something previews it; clicking keeps it. The same three questions are always answered
/// in the same places: how much, by which model, doing what.
struct DashboardView: View {
    var data: DashboardData?
    var progress: Double?
    @Binding var range: DashboardRange
    var openSettings: () -> Void = {}

    @Bindable private var preferences = Preferences.shared
    @State private var only: ModelFamily?
    @State private var pointedDay: Int?
    @State private var openDay: Int?
    @State private var pointedHour: Int?
    @State private var pointedCell: HeatGrid.Cell?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let width: CGFloat = 840
    private static let side: CGFloat = 200
    /// Fixed, so the window is the same size while history is still being read.
    private static let top: CGFloat = 252
    private static let bottom: CGFloat = 196
    private var motion: Animation? { reduceMotion ? nil : .timingCurve(0.2, 0.8, 0.2, 1, duration: 0.2) }

    /// For snapshots, which have no pointer.
    init(
        data: DashboardData?, progress: Double? = nil, range: Binding<DashboardRange>, openSettings: @escaping () -> Void = {},
        only: ModelFamily? = nil, pointedDay: Int? = nil, openDay: Int? = nil, pointedHour: Int? = nil
    ) {
        self.data = data
        self.progress = progress
        _range = range
        self.openSettings = openSettings
        _only = State(initialValue: only)
        _pointedDay = State(initialValue: pointedDay)
        _openDay = State(initialValue: openDay)
        _pointedHour = State(initialValue: pointedHour)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            if let data {
                let day = (openDay ?? pointedDay).flatMap { data.days.indices.contains($0) ? data.days[$0] : nil }
                header(data, day: day)
                HStack(alignment: .top, spacing: 40) {
                    chart(data)
                    ModelList(data: data, day: day, only: $only).frame(width: Self.side)
                }
                .frame(height: Self.top, alignment: .top)
                HStack(alignment: .top, spacing: 40) {
                    HeatGrid(days: data.days, only: only, pointed: $pointedCell)
                    stats(day?.total(only) ?? data.total(only)).frame(width: Self.side, alignment: .leading)
                }
                .frame(height: Self.bottom, alignment: .top)
            } else {
                header(nil, day: nil)
                VStack(spacing: 10) {
                    if let progress { ProgressView(value: progress).frame(width: 220) } else { ProgressView() }
                    Text("Reading your history").foregroundStyle(Surface.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: Self.top + 28 + Self.bottom)
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(Surface.primary)
        .padding(EdgeInsets(top: 12, leading: 32, bottom: 28, trailing: 32))
        .frame(width: Self.width)
        .windowBackdrop()
        .movesWindow()
        .animation(motion, value: data?.range)
        .animation(motion, value: only)
        .animation(motion, value: openDay)
        .animation(motion, value: pointedDay)
        .animation(motion, value: preferences.measure)
        .onChange(of: data?.range) { openDay = nil; pointedDay = nil }
        .onChange(of: openDay) { pointedHour = nil }
        .onExitCommand { if openDay != nil { openDay = nil } else { only = nil } }
    }

    // MARK: How much

    private var measure: Measure { preferences.measure }

    private func header(_ data: DashboardData?, day: DashboardData.Day?) -> some View {
        let total = day?.total(only) ?? data?.total(only) ?? Activity()
        let hour = openDay == nil ? nil : pointedHour
        return HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                RollingText(measure.text(hour.map { measure.of(total, hour: $0) } ?? measure.of(total))).font(.figure(42))
                Text(caption(data, day: day, hour: hour)).foregroundStyle(Surface.secondary).switchesAtOnce()
            }
            Spacer()
            Segments(options: Measure.allCases, chosen: $preferences.measure, name: \.name)
            Segments(options: DashboardRange.allCases, chosen: $range, name: \.label)
            Button(action: openSettings) {
                Image(systemName: "gearshape").font(.system(size: 14)).frame(width: 32, height: 32).contentShape(.rect)
            }
            .buttonStyle(HoverButton())
            .accessibilityLabel("Settings")
        }
    }

    private func caption(_ data: DashboardData?, day: DashboardData.Day?, hour: Int?) -> String {
        guard let data else { return " " }
        let unit = measure == .cost ? "at API prices" : "tokens"
        let what = only.map { "\($0.name) \(unit)" } ?? unit
        guard let day else {
            return "\(what), last \(data.range.label)" + (data.hasUnpriced && measure == .cost ? ", without models that have no price" : "")
        }
        var parts = [day.date.formatted(.dateTime.weekday(.wide).month(.wide).day())]
        if measure == .tokens { parts.insert(what, at: 0) }
        if let hour {
            parts.append("\(hourLabel(hour)) to \(hourLabel(hour + 1))" + (measure == .cost ? ", estimated" : ""))
            return parts.joined(separator: ", ")
        }
        let active = data.days.map { measure.of($0.total(only)) }.filter { $0 > 0 }
        let value = measure.of(day.total(only))
        if value > 0, active.count > 1 {
            let times = value / (active.reduce(0, +) / Double(active.count))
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
                BarChart(
                    values: (0..<24).map { h in shown(day).mapValues { measure.of($0, hour: h) } },
                    measure: measure, labels: [0: hourLabel(0), 6: hourLabel(6), 12: hourLabel(12), 18: hourLabel(18)],
                    name: hourLabel, pointed: $pointedHour)
            }
            .id("day \(openDay)")
            .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 8)), removal: .opacity))
        } else {
            BarChart(
                values: data.days.map { shown($0).mapValues(measure.of) }, measure: measure, labels: dateLabels(data),
                name: { data.days[$0].date.formatted(data.range == .week ? .dateTime.weekday(.abbreviated) : .dateTime.month(.abbreviated).day()) },
                pointed: $pointedDay,
                open: { if data.days[$0].total(only).tokens > 0 { pointedDay = nil; openDay = $0 } })
                .id("range \(data.range.rawValue)")
                .transition(.opacity)
        }
    }

    private func shown(_ day: DashboardData.Day) -> [ModelFamily: Activity] { day.models.filter { only == nil || $0.key == only } }

    private func dateLabels(_ data: DashboardData) -> [Int: String] {
        let last = data.days.count - 1
        switch data.range {
        case .week:
            return Dictionary(uniqueKeysWithValues: data.days.enumerated().map { ($0, $1.date.formatted(.dateTime.weekday(.abbreviated))) })
        case .month, .quarter:
            let step = data.range == .month ? 7 : 14
            return Dictionary(uniqueKeysWithValues: stride(from: last, through: 0, by: -step).map {
                ($0, $0 == last ? "Today" : data.days[$0].date.formatted(.dateTime.month(.abbreviated).day()))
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

func hourLabel(_ hour: Int) -> String {
    When.time(Calendar.current.date(bySettingHour: hour % 24, minute: 0, second: 0, of: Date())!).replacingOccurrences(of: ":00 ", with: " ")
}

struct Stat: View {
    var value: String
    var label: String
    var added = 0
    var removed = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            RollingText(value).font(.figure(20))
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
        let unlit = Surface.unlit
        Canvas { context, size in
            let step = (size.width + 1.5) / CGFloat(Self.count)
            let lit = share > 0 ? max(Int((share * Double(Self.count)).rounded()), 1) : 0
            for i in 0..<Self.count {
                context.fill(Path(tile: CGRect(x: CGFloat(i) * step, y: 0, width: step - 1.5, height: size.height)), with: .color(i < lit ? color : unlit))
            }
        }
    }
}

/// The key, the model split and the filter in one. Click a model to see only its work.
struct ModelList: View {
    var data: DashboardData
    var day: DashboardData.Day?
    @Binding var only: ModelFamily?
    @State private var pointed: ModelFamily?

    var body: some View {
        let measure = Preferences.shared.measure
        let values = data.families.map { f in (f, measure.of(day?.total(f) ?? data.total(f))) }
        let total = max(values.map(\.1).reduce(0, +), 0.000_1)
        VStack(alignment: .leading, spacing: 2) {
            ForEach(values, id: \.0) { family, value in
                Button { only = only == family ? nil : family } label: { row(family, text: measure.text(value), share: value / total) }
                    .buttonStyle(.plain)
                    .onHover { pointed = $0 ? family : pointed == family ? nil : pointed }
                    .accessibilityAddTraits(only == family ? .isSelected : [])
            }
            if only != nil {
                Button("Show every model") { only = nil }
                    .buttonStyle(HoverButton())
                    .padding(.top, 6).padding(.leading, 8)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, -8)
        .padding(.top, -6)
    }

    private func row(_ family: ModelFamily, text: String, share: Double) -> some View {
        let color = Preferences.shared.palette.color(family)
        return VStack(spacing: 6) {
            HStack(spacing: 8) {
                Tile().fill(color).frame(width: 9, height: 9)
                Text(family.name)
                Spacer()
                RollingText(text).monospacedDigit().foregroundStyle(Surface.secondary)
            }
            SegmentBar(share: share, color: color).frame(height: 5)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Surface.raised.opacity(only == family ? 1 : pointed == family ? 0.6 : 0), in: .rect(cornerRadius: 8))
        .opacity(only == nil || only == family ? 1 : 0.5)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}
