import Foundation
import Observation

/// How the glance draws each limit.
enum GlanceLayout: String, CaseIterable, Identifiable {
    case rings, meters
    var id: String { rawValue }
    var name: String { rawValue.capitalized }
}

/// How the dashboard draws its chart.
enum ChartStyle: String, CaseIterable, Identifiable {
    case line, bars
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
    /// Gauges the user explicitly turned off in Settings, by id.
    var hiddenGauges: Set<String> { didSet { store?.set(Array(hiddenGauges).sorted(), forKey: "hiddenGauges") } }
    /// Gauges the user explicitly turned on in Settings, by id. Always wins over auto-detection.
    var shownGauges: Set<String> { didSet { store?.set(Array(shownGauges).sorted(), forKey: "shownGauges") } }
    /// Preferred order of gauge ids. Unknown ids are ignored; missing ones follow default order.
    var gaugeOrder: [String] { didSet { store?.set(gaugeOrder, forKey: "gaugeOrder") } }
    /// Slides the pointer out from behind the notch when the glance opens.
    var movesPointer: Bool { didSet { store?.set(movesPointer, forKey: "movesPointer") } }
    var sendsAlerts: Bool { didSet { store?.set(sendsAlerts, forKey: "sendsAlerts") } }
    /// Preferred display ID, or "" to follow the pointer across all connected screens.
    var display: String { didSet { store?.set(display, forKey: "display") } }

    @ObservationIgnored private var store: UserDefaults?
    /// Snapshots switch everything around and must not save any of it.
    @ObservationIgnored var isTemporary = false { didSet { if isTemporary { store = nil } } }

    init(store: UserDefaults = .standard) {
        self.store = store
        palette = store.string(forKey: "palette").flatMap(Palette.init) ?? .makers
        layout = store.string(forKey: "layout").flatMap(GlanceLayout.init) ?? .rings
        chart = store.string(forKey: "chart").flatMap(ChartStyle.init) ?? .line
        measure = store.string(forKey: "measure").flatMap(Measure.init) ?? .cost
        hiddenGauges = Set(store.stringArray(forKey: "hiddenGauges") ?? [])
        shownGauges = Set(store.stringArray(forKey: "shownGauges") ?? [])
        gaugeOrder = store.stringArray(forKey: "gaugeOrder") ?? []
        movesPointer = store.object(forKey: "movesPointer") as? Bool ?? true
        sendsAlerts = store.bool(forKey: "sendsAlerts")
        display = store.string(forKey: "display") ?? ""
    }
}

extension UserDefaults {
    /// Copies the settings of the app's old ID, once, and leaves alone what's set already. Returns whether it did.
    func bringSettings(from old: String, to new: String) -> Bool {
        let done = "broughtOldSettings", own = persistentDomain(forName: new) ?? [:]
        guard own[done] == nil else { return false }
        let settings = persistentDomain(forName: old) ?? [:]
        for (key, value) in settings where own[key] == nil { set(value, forKey: key) }
        set(true, forKey: done)
        return !settings.isEmpty
    }
}
