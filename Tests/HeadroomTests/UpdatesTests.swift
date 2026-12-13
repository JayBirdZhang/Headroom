import Foundation
import SwiftUI
import Testing
@testable import Headroom

/// The same lines as `Scripts/make-appcast.sh` writes.
private let feed = """
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Headroom</title>
    <item>
      <title>1.10.0</title>
      <sparkle:version>12</sparkle:version>
      <sparkle:shortVersionString>1.10.0</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.2</sparkle:minimumSystemVersion>
      <enclosure url="https://example.com/Headroom.zip" sparkle:edSignature="x" length="1" type="application/octet-stream"/>
    </item>
  </channel>
</rss>
"""

@Test func theFeedNamesTheNewestVersion() throws {
    let release = try #require(Release(feed: feed))
    #expect(release.version == "1.10.0")
    #expect(release.build == "12")
    #expect(release.minimumSystem == "14.2")
    // What GitHub answers while there's no release, or it can't be seen.
    #expect(Release(feed: "Not Found") == nil)
    #expect(Release(feed: "") == nil)
}

@Test func onlyANewerVersionThatRunsHereCounts() throws {
    let release = try #require(Release(feed: feed))
    let sonoma = OperatingSystemVersion(majorVersion: 14, minorVersion: 2, patchVersion: 0)
    #expect(release.isNewer(than: "9", on: sonoma))
    #expect(!release.isNewer(than: "12", on: sonoma))
    #expect(!release.isNewer(than: "100", on: sonoma))
    #expect(!release.isNewer(than: "9", on: OperatingSystemVersion(majorVersion: 14, minorVersion: 1, patchVersion: 9)))
    #expect(release.isNewer(than: "9", on: OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)))
}

@Test func updatesAreLookedForOnceADay() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    // Never at launch, even when one is overdue.
    #expect(Updates.wait(since: nil, now: now) == 300)
    #expect(Updates.wait(since: now.addingTimeInterval(-200_000), now: now) == 300)
    #expect(Updates.wait(since: now.addingTimeInterval(-3600), now: now) == 82800)
    // A clock that was set back.
    #expect(Updates.wait(since: now.addingTimeInterval(1_000_000), now: now) == 86400)
}

/// Builds made on this Mac have no feed, so nothing replaces them.
@MainActor @Test func aBuildWithoutAFeedHasNoUpdates() {
    #expect(Updates(bundle: Bundle(for: BundleMarker.self)) == nil)
}
private final class BundleMarker {}

/// Settings is a short window, and the page scrolls in it.
@MainActor @Test func settingsFitAnyScreen() {
    let gauges = Snapshot.sampleGauges(Date())
    let model = UsageModel(showing: gauges)
    func height(_ view: SettingsView) -> CGFloat { NSHostingController(rootView: view).view.fittingSize.height }
    #expect(height(SettingsView(model: model)) > 600)
    #expect(height(SettingsView(model: model, height: 600)) == 600)
}
