import SwiftUI

struct DashboardView: View {
    var data: DashboardData?
    var progress: Double?
    @Binding var range: DashboardRange
    @State private var hovered: DashboardData.Day?

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            header
            if let data {
                HStack(alignment: .top, spacing: 34) {
                    DailyChart(days: data.days, hovered: $hovered).frame(height: 190)
                    ModelShares(shares: shares(data)).frame(width: 178)
                }
                HStack(alignment: .top, spacing: 34) {
                    HeatGrid(heat: data.heat)
                    activity(data).frame(width: 178, alignment: .leading)
                }
            } else {
                VStack(spacing: 10) {
                    if let progress { ProgressView(value: progress).frame(width: 220) } else { ProgressView() }
                    Text("Reading your history").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 400)
            }
        }
        .padding(EdgeInsets(top: 12, leading: 30, bottom: 30, trailing: 30))
        .frame(width: 780)
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                Text(money(hovered?.total ?? data?.totalCost ?? 0))
                    .font(.system(size: 46, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Text(hovered.map { $0.date.formatted(.dateTime.weekday(.wide).month().day()) } ?? "at API prices, last \(range.label)" + (data?.hasUnpriced == true ? ", without models that have no price" : ""))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            RangePicker(range: $range)
        }
    }

    /// Pointing at a day turns the list into that day's split.
    private func shares(_ data: DashboardData) -> [DashboardData.Share] {
        guard let hovered else { return data.shares }
        return data.shares.map { .init(family: $0.family, cost: hovered.cost[$0.family] ?? 0) }
    }

    private func activity(_ data: DashboardData) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            let hours = Int(data.agentSeconds / 3600), minutes = Int(data.agentSeconds / 60) % 60
            stat(hours > 0 ? "\(hours)h \(minutes)m" : "\(minutes)m", "agent time")
            stat(data.toolCalls.formatted(), "tool calls")
            stat(data.linesAdded.formatted(), "lines added")
        }
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(value).font(.system(size: 22, weight: .semibold, design: .rounded)).monospacedDigit()
            Text(label).foregroundStyle(.secondary)
        }
    }
}

/// API prices are in dollars everywhere, so a plain "$" is clearer than a region's "US$".
func money(_ value: Double) -> String {
    "$" + value.formatted(.number.precision(.fractionLength(value >= 100 ? 0 : 2)))
}

struct RangePicker: View {
    @Binding var range: DashboardRange

    var body: some View {
        HStack(spacing: 2) {
            ForEach(DashboardRange.allCases) { option in
                Button { range = option } label: {
                    Text(option.label)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(option == range ? .primary : .secondary)
                        .padding(.horizontal, 11).padding(.vertical, 5)
                        .background(option == range ? Color.primary.opacity(0.1) : .clear, in: .rect(cornerRadius: 7))
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(option == range ? .isSelected : [])
            }
        }
    }
}

/// One bar per day, stacked by model.
struct DailyChart: View {
    var days: [DashboardData.Day]
    @Binding var hovered: DashboardData.Day?

    var body: some View {
        let peak = max(days.map(\.total).max() ?? 0, 0.01)
        VStack(spacing: 7) {
            GeometryReader { geo in
                let gap: CGFloat = days.count > 60 ? 1.5 : days.count > 10 ? 4 : 10
                HStack(alignment: .bottom, spacing: gap) {
                    ForEach(days) { day in bar(day, height: geo.size.height, peak: peak) }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .bottom)
                .contentShape(.rect)
                .onContinuousHover { phase in
                    if case let .active(point) = phase, !days.isEmpty {
                        let i = Int(point.x / geo.size.width * CGFloat(days.count))
                        hovered = days[min(max(i, 0), days.count - 1)]
                    } else { hovered = nil }
                }
            }
            HStack {
                Text(days.first.map { label($0.date) } ?? "")
                Spacer()
                Text(days.last.map { label($0.date) } ?? "")
            }
            .font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .accessibilityElement()
        .accessibilityLabel("Cost per day by model")
        .accessibilityValue("Highest day \(money(peak))")
    }

    private func bar(_ day: DashboardData.Day, height: CGFloat, peak: Double) -> some View {
        let parts = ModelFamily.allCases.reversed().filter { (day.cost[$0] ?? 0) > 0 }
        // A hairline of background between parts keeps neighbours apart without relying on colour.
        return VStack(spacing: 0) {
            ForEach(parts) { family in
                let tall = (day.cost[family] ?? 0) / peak * height
                family.color.frame(height: max(tall - (tall > 4 ? 1.5 : 0), 0)).padding(.top, tall > 4 ? 1.5 : 0)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: 2, alignment: .bottom)
        .background(alignment: .bottom) { if parts.isEmpty { Color.primary.opacity(0.1).frame(height: 2) } }
        .clipShape(.rect(topLeadingRadius: 3, topTrailingRadius: 3))
        .opacity(hovered == nil || hovered == day ? 1 : 0.35)
    }

    private func label(_ date: Date) -> String { date.formatted(.dateTime.month().day()) }
}

/// The legend and the model split in one: a dot, a name, what it cost and its share as a bar.
struct ModelShares: View {
    var shares: [DashboardData.Share]

    var body: some View {
        let total = max(shares.map(\.cost).reduce(0, +), 0.000_1)
        VStack(alignment: .leading, spacing: 12) {
            ForEach(shares) { share in
                VStack(spacing: 5) {
                    HStack {
                        Text(share.family.name)
                        Spacer()
                        Text(money(share.cost)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.08))
                            Capsule().fill(share.family.color)
                                .frame(width: share.cost > 0 ? max(geo.size.width * share.cost / total, 5) : 0)
                        }
                    }
                    .frame(height: 5)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// When the tokens were used: weekdays down, hours across.
struct HeatGrid: View {
    var heat: [[Double]]
    private static let days = ["M", "T", "W", "T", "F", "S", "S"]

    var body: some View {
        let peak = max(heat.joined().max() ?? 0, 1)
        Grid(horizontalSpacing: 3, verticalSpacing: 3) {
            ForEach(0..<7, id: \.self) { day in
                GridRow {
                    Text(Self.days[day]).frame(width: 14, alignment: .leading)
                    ForEach(0..<24, id: \.self) { hour in
                        RoundedRectangle(cornerRadius: 3)
                            .fill(fill(heat[day][hour], peak: peak))
                            .aspectRatio(1, contentMode: .fit)
                    }
                }
            }
            GridRow {
                Text("")
                ForEach([0, 6, 12, 18], id: \.self) { hour in
                    Text(["12 AM", "6 AM", "12 PM", "6 PM"][hour / 6])
                        .gridCellColumns(6).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .font(.system(size: 10.5)).foregroundStyle(.secondary)
        .accessibilityElement()
        .accessibilityLabel("Use by weekday and hour")
    }

    /// Four steps, on a square root so that one huge hour doesn't wash out the rest.
    private func fill(_ value: Double, peak: Double) -> Color {
        guard value > 0 else { return .primary.opacity(0.055) }
        let step = min(max((sqrt(value / peak) * 4).rounded(.up), 1), 4)
        return Palette.opus.opacity(0.1 + step * 0.225)
    }
}
