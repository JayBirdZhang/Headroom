import Foundation
import Testing
@testable import Headroom

/// Made-up domains, so no test ever reads the real settings.
private func withDomains(_ name: String = #function, _ test: (_ store: UserDefaults, _ old: String, _ new: String) -> Void) throws {
    let name = name.prefix { $0 != "(" }, old = "headroom.tests.\(name).old", new = "headroom.tests.\(name).new"
    let store = try #require(UserDefaults(suiteName: new))
    func clear() { for domain in [old, new] { store.removePersistentDomain(forName: domain) } }
    clear()
    defer { clear() }
    test(store, old, new)
}

@Test func settingsComeAlongFromTheOldAppID() throws {
    try withDomains { store, old, new in
        let reset = Date(timeIntervalSince1970: 1_800_000_000)
        store.setPersistentDomain(["layout": "rings", "palette": "orchid", "movesPointer": false, "alertsSent": ["claude.week": reset]], forName: old)
        store.set("lagoon", forKey: "palette")
        #expect(store.bringSettings(from: old, to: new))
        #expect(store.string(forKey: "layout") == "rings")
        #expect(store.object(forKey: "movesPointer") as? Bool == false)
        #expect(store.dictionary(forKey: "alertsSent") as? [String: Date] == ["claude.week": reset])
        // Chosen in the new app, so it stays.
        #expect(store.string(forKey: "palette") == "lagoon")
    }
}

@Test func oldSettingsComeAlongOnlyOnce() throws {
    try withDomains { store, old, new in
        store.setPersistentDomain(["layout": "rings"], forName: old)
        #expect(store.bringSettings(from: old, to: new))
        store.removeObject(forKey: "layout")
        #expect(!store.bringSettings(from: old, to: new))
        #expect(store.string(forKey: "layout") == nil)
    }
}

@Test func aNewUserHasNothingToBring() throws {
    try withDomains { store, old, new in
        #expect(!store.bringSettings(from: old, to: new))
        // Settings made under the old ID later aren't brought along either.
        store.setPersistentDomain(["layout": "rings"], forName: old)
        #expect(!store.bringSettings(from: old, to: new))
    }
}
