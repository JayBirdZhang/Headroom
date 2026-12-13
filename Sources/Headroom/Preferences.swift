import Foundation
import Observation

/// How the glance draws each limit.
enum GlanceLayout: String, CaseIterable, Identifiable {
    case meters, rings
    var id: String { rawValue }
    var name: String { rawValue.capitalized }
}

/// How the dashboard draws its chart.
enum ChartStyle: String, CaseIterable, Identifiable {
    case bars, line
    var id: String { rawValue }
    var name: String { rawValue.capitalized }
}

/// The dashboard counts money or tokens.
enum Measure: String, CaseIterable, Identifiable {
    case cost, tokens
    var id: String { rawValue }
    var name: String { rawValue.capitalized }

    func of(_ activity: Activity) -> Double { self == .cost ? activity.cost : activity.tokens }
    func of(_ activity: Activity, hour: Int) -> Double { self == .cost ? activity.cost(atHour: hour) : activity.hours[hour] }
    func text(_ value: Double) -> String { self == .cost ? money(value) : count(value) }
}

/// Everything the Settings window can change, and nothing it can't.
@MainActor @Observable
final class Preferences {
    static let shared = Preferences()

    var palette: Palette { didSet { store?.set(palette.rawValue, forKey: "palette") } }
    var layout: GlanceLayout { didSet { store?.set(layout.rawValue, forKey: "layout") } }
    var chart: ChartStyle { didSet { store?.set(chart.rawValue, forKey: "chart") } }
    /// What the dashboard counts.
    var measure: Measure { didSet { store?.set(measure.rawValue, forKey: "measure") } }
    /// The model that leads the dashboard, counted each way. Not a choice, but kept here so the glance has its
    /// accent the moment it opens.
    var leaders: [Measure: ModelFamily] {
        didSet { store?.set(Dictionary(uniqueKeysWithValues: leaders.map { ($0.key.rawValue, $0.value.rawValue) }), forKey: "leaders") }
    }
    /// The color of the week in the glance: the one there's most of in the dashboard.
    var accent: UInt32 { palette.hex(leaders[measure] ?? .opus) }
    /// Gauges the user doesn't want in the glance, by id.
    var hiddenGauges: Set<String> { didSet { store?.set(Array(hiddenGauges), forKey: "hiddenGauges") } }
    /// Slides the pointer out from behind the notch when the glance opens.
    var movesPointer: Bool { didSet { store?.set(movesPointer, forKey: "movesPointer") } }
    var sendsAlerts: Bool { didSet { store?.set(sendsAlerts, forKey: "sendsAlerts") } }

    @ObservationIgnored private var store: UserDefaults?
    /// Snapshots switch everything around and must not save any of it.
    @ObservationIgnored var isTemporary = false { didSet { if isTemporary { store = nil } } }

    init(store: UserDefaults = .standard) {
        self.store = store
        palette = store.string(forKey: "palette").flatMap(Palette.init) ?? .makers
        layout = store.string(forKey: "layout").flatMap(GlanceLayout.init) ?? .meters
        chart = store.string(forKey: "chart").flatMap(ChartStyle.init) ?? .bars
        measure = store.string(forKey: "measure").flatMap(Measure.init) ?? .cost
        leaders = (store.dictionary(forKey: "leaders") as? [String: Int] ?? [:]).reduce(into: [:]) { found, saved in
            if let measure = Measure(rawValue: saved.key) { found[measure] = ModelFamily(rawValue: saved.value) }
        }
        hiddenGauges = Set(store.stringArray(forKey: "hiddenGauges") ?? [])
        movesPointer = store.object(forKey: "movesPointer") as? Bool ?? true
        sendsAlerts = store.bool(forKey: "sendsAlerts")
    }
}
