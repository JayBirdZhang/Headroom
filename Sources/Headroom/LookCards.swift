import SwiftUI

/// Each look in a card of its own, so it's clear that there are others. In the first-run window and in Settings.
struct LookCards: View {
    var model: UsageModel
    /// Settings has more to show below them.
    var isCompact = false
    @Bindable private var preferences = Preferences.shared

    var body: some View {
        let gauges = examples, days = Self.days
        VStack(alignment: .leading, spacing: 8) {
            heading("Limits", detail: "Example numbers")
            HStack(spacing: 8) {
                ForEach(GlanceLayout.allCases) { layout in
                    Card(name: layout.name, isChosen: preferences.layout == layout, preview: AnyView(glance(layout, gauges))) { preferences.layout = layout }
                }
            }
            heading("Dashboard").padding(.top, 8)
            HStack(spacing: 8) {
                ForEach(ChartStyle.allCases) { style in
                    Card(name: style.name, isChosen: preferences.chart == style, preview: AnyView(chart(style, days))) { preferences.chart = style }
                }
            }
        }
    }

    /// The apps are this Mac's, but not the numbers: reading real ones could make macOS ask about a login, and an
    /// unused limit would look the same in every card.
    private var examples: [Gauge] {
        let samples = Snapshot.sampleGauges(Date()), found = model.foundSources.filter(model.isProviderEnabled).prefix(2)
        guard !found.isEmpty else { return [samples[0]] }
        return zip(found, [samples[0], samples[2]]).map { source, sample in
            var gauge = sample
            (gauge.id, gauge.name) = (source.id, source.name)
            return gauge
        }
    }

    /// Down to the names: when a limit resets matters less here. The pace mark sticks out on the left.
    private func glance(_ layout: GlanceLayout, _ gauges: [Gauge]) -> some View {
        let scale: CGFloat = isCompact ? 0.7 : 1
        return GaugeRow(gauges: gauges, layout: layout, isFilled: true, pitch: 110)
            .frame(width: 220, height: 127, alignment: .top)
            .padding(.horizontal, 8).clipped().padding(.horizontal, -8)
            .scaleEffect(scale)
            .frame(width: 220, height: 127 * scale)
    }

    /// Two weeks with a few busy days and two makers.
    private static let days = Snapshot.sampleDashboard(Date(), range: .month).days.suffix(14).map { $0.models.mapValues(\.cost) }

    /// The dashboard's own chart at half its size, without the amounts and names around it, which would be too small to read.
    private func chart(_ style: ChartStyle, _ days: [[ModelFamily: Double]]) -> some View {
        let height: CGFloat = isCompact ? 50 : 78
        return Group {
            switch style {
            case .line: LineChart(values: days, measure: .cost, labels: [:], name: { _ in "" }, pointed: .constant(nil))
            case .bars: BarChart(values: days, measure: .cost, labels: [:], name: { _ in "" }, pointed: .constant(nil))
            }
        }
        .frame(width: 484, height: 2 * height + 20)
        .scaleEffect(0.5, anchor: .topLeading)
        .frame(width: 220, height: height, alignment: .topLeading)
        .clipped()
    }

    private func heading(_ title: String, detail: String = "") -> some View {
        HStack {
            Text(title).font(.system(size: 12, weight: .medium))
            Spacer()
            Text(detail).font(.system(size: 11))
        }
        .foregroundStyle(Surface.secondary)
    }
}

/// Outlined like the palettes in Settings. Pointing at it lights up all of it a little, so the unlit segments stay visible.
private struct Card: View {
    var name: String
    var isChosen: Bool
    var preview: AnyView
    var choose: () -> Void
    @State private var isPointed = false

    var body: some View {
        Button(action: choose) {
            VStack(spacing: 8) {
                preview.allowsHitTesting(false).accessibilityHidden(true)
                HStack {
                    Text(name).font(.system(size: 12, weight: .medium))
                    Spacer()
                    Image(systemName: isChosen ? "checkmark.circle.fill" : "circle").accessibilityHidden(true)
                }
                .foregroundStyle(isChosen || isPointed ? Surface.primary : Surface.secondary)
            }
            .padding(12)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .overlay {
            let shape = RoundedRectangle(cornerRadius: 12)
            shape.fill(.white.opacity(isPointed ? 0.07 : 0))
                .overlay { shape.strokeBorder(isChosen ? Surface.secondary : isPointed ? Surface.pressed : Surface.hairline, lineWidth: isChosen ? 1.5 : 1) }
                .animation(.easeOut(duration: 0.12), value: isPointed)
                .allowsHitTesting(false)
        }
        .pointed($isPointed)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}
