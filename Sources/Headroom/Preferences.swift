import Foundation
import Observation

/// How the glance draws each limit.
enum GlanceLayout: String, CaseIterable, Identifiable {
    case meters, rings, rows
    var id: String { rawValue }
    var name: String { rawValue.capitalized }
}

/// Everything the Settings window can change, and nothing it can't.
@MainActor @Observable
final class Preferences {
    static let shared = Preferences()

    var palette: Palette { didSet { store?.set(palette.rawValue, forKey: "palette") } }
    var layout: GlanceLayout { didSet { store?.set(layout.rawValue, forKey: "layout") } }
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
        palette = store.string(forKey: "palette").flatMap(Palette.init) ?? .rosePine
        layout = store.string(forKey: "layout").flatMap(GlanceLayout.init) ?? .meters
        hiddenGauges = Set(store.stringArray(forKey: "hiddenGauges") ?? [])
        movesPointer = store.object(forKey: "movesPointer") as? Bool ?? true
        sendsAlerts = store.bool(forKey: "sendsAlerts")
    }
}
