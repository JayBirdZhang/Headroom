import AppKit

HistoryImport.runChildIfRequested()
await Snapshot.runIfRequested()
#if HEADROOM_BENCH
await BenchDriver.runIfRequested()
#endif

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
