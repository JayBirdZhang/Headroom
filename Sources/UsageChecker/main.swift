import AppKit

HistoryImport.runChildIfRequested()

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.run()
