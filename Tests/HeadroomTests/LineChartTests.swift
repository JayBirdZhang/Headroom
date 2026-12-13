import CoreGraphics
import Foundation
import Testing
@testable import Headroom

@MainActor
@Test func lineChartGroupsByMakerPicksDominantFamilyAndOmitEmptyMakers() {
    let values: [[ModelFamily: Double]] = [
        [.opus: 10, .sonnet: 5, .fable: 2, .neon: 1, .carbon: 4],
        [.sonnet: 20, .carbon: 3],
        [:],
    ]
    let series = LineChart.series(from: values)

    #expect(series.map(\.maker) == [.claude, .google])
    #expect(series[0].values == [17, 20, 0])
    #expect(series[0].peak == 20)
    #expect(series[0].total == 37)
    // Sonnet (25) beats Opus (10) across the range, so Claude takes Sonnet's colour.
    #expect(series[0].family == .sonnet)

    #expect(series[1].values == [5, 3, 0])
    #expect(series[1].peak == 5)
    #expect(series[1].total == 8)
    // Carbon (7) beats Neon (1) across the range, so Google takes Carbon's colour.
    #expect(series[1].family == .carbon)

    // Filtering to a single model leaves one line in that model's colour.
    let filtered: [[ModelFamily: Double]] = [[.fable: 3], [.fable: 8]]
    let one = LineChart.series(from: filtered)
    #expect(one.count == 1)
    #expect(one[0].maker == .claude)
    #expect(one[0].family == .fable)
    #expect(one[0].values == [3, 8])

    // Other is drawn only when it has positive usage.
    let withOther: [[ModelFamily: Double]] = [[.other: 4]]
    let otherSeries = LineChart.series(from: withOther)
    #expect(otherSeries.map(\.maker) == [.other])
    #expect(otherSeries[0].family == .other)

    // OpenAI groups GPT/Codex models under the OpenAI maker.
    let withOpenAI: [[ModelFamily: Double]] = [[.opus: 5, .gpt: 9], [.gpt: 3]]
    let openAISeries = LineChart.series(from: withOpenAI)
    #expect(openAISeries.map(\.maker) == [.claude, .openai])
    #expect(openAISeries[1].maker.name == "OpenAI")
    #expect(openAISeries[1].family == .gpt)
    #expect(openAISeries[1].values == [9, 3])
}

@MainActor
@Test func lineChartPeakUsesHighestSingleLineNotStackedTotal() {
    let values: [[ModelFamily: Double]] = [
        [.opus: 30, .sonnet: 10, .neon: 35], // Claude = 40, Google = 35, stacked = 75
        [.opus: 20, .neon: 45, .other: 25],  // Claude = 20, Google = 45, Other = 25, stacked = 90
    ]
    let series = LineChart.series(from: values)
    #expect(LineChart.peakValue(in: series) == 45)
    #expect(Scale(peak: LineChart.peakValue(in: series)).top == 45)
}

@Test func monotoneSplineStaysWithinDataBoundsAndFlatOnZero() {
    let cases: [[CGFloat]] = [
        [0, 0, 100, 0, 0],
        [0, 1, 100, 1, 0],
        [100, 0, 0, 50, 0],
        [0, 5, 14, 17, 30, 10, 12, 13, 1.5, 0.8, 0.8, 9, 0],
        [40, 40, 40, 0, 0, 80, 80],
        [0, 2, 4, 80, 81, 82, 0],
    ]
    for ys in cases {
        let points = ys.enumerated().map { CGPoint(x: CGFloat($0.offset) * 20, y: $0.element) }
        let segments = MonotoneSpline.segments(for: points)
        #expect(segments.count == ys.count - 1)
        for (k, seg) in segments.enumerated() {
            let lo = min(ys[k], ys[k + 1])
            let hi = max(ys[k], ys[k + 1])
            for step in 0...40 {
                let t = CGFloat(step) / 40
                let p = seg.point(at: t)
                #expect(p.y >= -1e-6, "overshot below zero on \(ys) segment \(k) at t=\(t): \(p.y)")
                #expect(p.y >= lo - 1e-5 && p.y <= hi + 1e-5, "overshot [\(lo), \(hi)] on \(ys) segment \(k) at t=\(t): \(p.y)")
                if ys[k] == 0 && ys[k + 1] == 0 {
                    #expect(abs(p.y) < 1e-9)
                }
            }
        }
    }
}

@MainActor
@Test func lineChartHandlesZeroOneTwoAndAllZeroPoints() {
    // 0 points
    #expect(LineChart.series(from: []).isEmpty)
    #expect(LineChart.peakValue(in: []) == 0)
    #expect(MonotoneSpline.segments(for: []).isEmpty)

    // 1 point
    let oneSeries = LineChart.series(from: [[.opus: 12]])
    #expect(oneSeries.count == 1)
    #expect(oneSeries[0].values == [12])
    #expect(MonotoneSpline.segments(for: [CGPoint(x: 10, y: 12)]).isEmpty)

    // 2 points -> straight segment staying within endpoints
    let twoPoints = [CGPoint(x: 10, y: 0), CGPoint(x: 50, y: 40)]
    let twoSegs = MonotoneSpline.segments(for: twoPoints)
    #expect(twoSegs.count == 1)
    let mid = twoSegs[0].point(at: 0.5)
    #expect(abs(mid.x - 30) < 1e-5 && abs(mid.y - 20) < 1e-5)

    // All-zero points -> no series drawn, scale empty, spline flat at zero
    let zeros: [[ModelFamily: Double]] = [[.opus: 0, .neon: 0], [:], [.sonnet: 0]]
    let zeroSeries = LineChart.series(from: zeros)
    #expect(zeroSeries.isEmpty)
    #expect(LineChart.peakValue(in: zeroSeries) == 0)
    #expect(Scale(peak: 0).lines.isEmpty)
    let zeroSpline = MonotoneSpline.segments(for: [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 0), CGPoint(x: 20, y: 0)])
    #expect(zeroSpline.count == 2)
    for seg in zeroSpline {
        #expect(abs(seg.point(at: 0.5).y) < 1e-9)
    }
}

@MainActor
@Test func chartStylePreferenceDefaultsToBarsAndPersists() {
    let suite = "headroom.test.chart.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }

    #expect(ChartStyle.bars.name == "Bars")
    #expect(ChartStyle.line.name == "Line")

    let first = Preferences(store: defaults)
    #expect(first.chart == .bars)

    first.chart = .line
    #expect(defaults.string(forKey: "chart") == "line")

    let reloaded = Preferences(store: defaults)
    #expect(reloaded.chart == .line)
}
