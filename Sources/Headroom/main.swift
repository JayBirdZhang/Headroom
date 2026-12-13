import AppKit

HistoryImport.runChildIfRequested()
#if DEBUG
Snapshot.runIfRequested()
#endif
#if HEADROOM_BENCH
BenchDriver.runIfRequestedSync()
#endif

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
