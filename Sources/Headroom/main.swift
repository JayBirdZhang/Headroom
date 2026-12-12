import AppKit

HistoryImport.runChildIfRequested()
Snapshot.runIfRequested()
#if HEADROOM_BENCH
BenchDriver.runIfRequestedSync()
#endif

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
