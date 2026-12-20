import AppKit
import Foundation
import SwiftUI
import Testing
@testable import UsageCore
@testable import Headroom

private func isDue(_ saved: [String: Any] = [:], limits: Bool = false, arguments: [String] = []) -> Bool {
    FirstRun.isDue(arguments: ["Headroom"] + arguments, isSet: { saved[$0] != nil }, hasLimits: { limits })
}

@Test func firstRunShowsOnlyToNewPeopleAndOnlyOnce() {
    #expect(isDue())
    #expect(!isDue([FirstRun.shown: true]))
    // Pointing at the notch once leaves readings behind, whatever the app ID was.
    #expect(!isDue(limits: true))
    // Turning something off is a choice too.
    for key in FirstRun.traces { #expect(!isDue([key: false]), "\(key)") }
    // What a new copy with the new app ID, or an update, writes by itself says nothing about the person.
    #expect(isDue(["broughtOldSettings": true, "updatesAutomatically": true, "updatesCheckedAt": Date()]))
    // Settings brought over from the old app ID do.
    #expect(!isDue(["broughtOldSettings": true, "layout": "meters"]))
    #expect(!isDue(["broughtOldSettings": true, FirstRun.shown: true]))
}

@Test func firstRunStaysAwayFromMadeUpDataUnlessAsked() {
    #expect(!isDue(arguments: ["--demo"]))
    #expect(isDue(arguments: ["--demo", "--first-run"]))
    #expect(isDue([FirstRun.shown: true, "layout": "rings"], limits: true, arguments: ["--first-run"]))
}

/// Notes what would be saved, and saves nothing.
private final class NotedDefaults: UserDefaults {
    nonisolated(unsafe) var keys: Set<String> = []
    override func set(_ value: Any?, forKey key: String) { keys.insert(key) }
    override func set(_ value: Bool, forKey key: String) { keys.insert(key) }
}

/// A choice that's saved but missing from the list would bring the window back for someone who made only that one.
@MainActor @Test func everySavedPreferenceCountsAsATrace() {
    let store = NotedDefaults()
    let preferences = Preferences(store: store)
    preferences.palette = .lagoon
    preferences.layout = .meters
    preferences.chart = .bars
    preferences.measure = .tokens
    preferences.hiddenGauges = ["claude"]
    preferences.shownGauges = ["codex"]
    preferences.gaugeOrder = ["codex"]
    preferences.movesPointer = false
    preferences.sendsAlerts = true
    preferences.display = "builtin"
    preferences.accounts = [Account(id: "claude-2", provider: .claude, folder: "/tmp/c")]
    preferences.gaugeNames = ["claude": "Work"]
    preferences.groupsAccounts = true
    #expect(store.keys.count == 13)
    #expect(store.keys.isSubset(of: FirstRun.traces))
}

@MainActor @Test func firstRunNamesWhatItFoundAndWarnsOnlyAboutClaude() {
    func found(_ ids: String...) -> (title: String, detail: String) { FirstRunView.found(LimitCache.sources.filter { ids.contains($0.id) }) }
    #expect(found("claude", "codex", "antigravity").title == "Found Claude, Codex, Antigravity")
    #expect(found("claude", "cursor").title == "Found Claude, Cursor plan (Beta)")
    #expect(found("claude").detail.contains("macOS may ask"))
    #expect(found("claude", "codex").detail.contains("macOS may ask"))
    #expect(!found("codex", "antigravity").detail.contains("macOS"))
    #expect(found().title == "Nothing found yet")
    for name in ["Claude Code", "Codex", "Antigravity", "Grok Build", "Copilot"] { #expect(found().detail.contains(name)) }
    #expect(FirstRunView.place(hasNotch: true).contains("notch"))
    #expect(!FirstRunView.place(hasNotch: false).contains("notch"))
}

/// With the 28 points of its title bar, it fits below the menu bar of a screen 800 points high.
@MainActor @Test func firstRunFitsASmallScreen() {
    let gauges = Snapshot.sampleGauges(Date())
    for shown in [[], [gauges[0]], gauges] {
        let size = NSHostingView(rootView: FirstRunView(model: UsageModel(showing: shown), hasNotch: false)).fittingSize
        #expect(size.width == 560)
        #expect(size.height > 500 && size.height < 680)
    }
}

@Test func everyProviderHasALogoThatFillsItsSquare() {
    for provider in ProviderID.allCases {
        let box = provider.logo.boundingRect
        #expect(CGRect(x: -0.1, y: -0.1, width: 24.2, height: 24.2).contains(box), "\(provider)")
        #expect(max(box.width, box.height) > 19, "\(provider)")
    }
}
