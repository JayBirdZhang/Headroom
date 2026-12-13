import AppKit

HistoryImport.runChildIfRequested()
#if DEBUG
Snapshot.runIfRequested()
#endif
#if HEADROOM_BENCH
BenchDriver.runIfRequestedSync()
#endif

// Before anything reads a setting. The benchmark and test copies have IDs of their own, and leave the real ones alone.
let hasOldSettings = Bundle.main.bundleIdentifier == "io.github.jaybirdzhang.Headroom"
    && UserDefaults.standard.bringSettings(from: "local.headroom", to: "io.github.jaybirdzhang.Headroom")

let app = NSApplication.shared
let delegate = AppDelegate(hasOldSettings: hasOldSettings)
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
