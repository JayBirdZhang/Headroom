// The floor for a SwiftUI accessory app. This is ../../empty-appkit with EmptyView hosted in the
// panel and the window; keep everything outside the "content" section the same.
// Run by Scripts/bench-floors.
import AppKit
import QuartzCore
import SwiftUI

let mainStart = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

let closedSize = CGSize(width: 200, height: 32)
let openSize = CGSize(width: 536, height: 289)
let windowSize = CGSize(width: 840, height: 520)

// MARK: - Content

@MainActor func makePanelContent() -> NSView {
    NSHostingView(rootView: EmptyView().frame(width: openSize.width, height: openSize.height).background(.black))
}

@MainActor func makeWindow() -> NSWindow {
    let controller = NSHostingController(
        rootView: EmptyView().frame(width: windowSize.width, height: windowSize.height).background(.black))
    // Otherwise the frame grows by the title bar's height and isn't the AppKit control's size.
    controller.sizingOptions = []
    return NSWindow(contentViewController: controller)
}

// MARK: - Windows

let windowStyle: NSWindow.StyleMask = [.titled, .closable, .fullSizeContentView]

/// The same flags as Headroom's NotchPanel.
final class Panel: NSPanel {
    let sensor = SensorView()

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 8)
        collectionBehavior = [.fullScreenAuxiliary, .stationary, .canJoinAllSpaces, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
        contentView = sensor
    }

    override var canBecomeKey: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    /// Low on the screen, unlike Headroom, so a running Headroom keeps the notch to itself.
    func place(_ size: CGSize, display: Bool) {
        let area = NSScreen.screens.first?.visibleFrame ?? .zero
        setFrame(CGRect(x: area.midX - size.width / 2, y: area.minY, width: size.width, height: size.height), display: display)
    }
}

final class SensorView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.01).cgColor
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ view: NSView?) {
        subviews.forEach { $0.removeFromSuperview() }
        guard let view else { return }
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        addSubview(view)
    }

    override func mouseEntered(with event: NSEvent) {}
    override func mouseExited(with event: NSEvent) {}
    override func mouseMoved(with event: NSEvent) {}
}

// MARK: - Probes

/// From libproc.h, which the Darwin module leaves out. Restarts ri_interval_max_phys_footprint.
@_silgen_name("proc_reset_footprint_interval")
@discardableResult func resetFootprintInterval(_ pid: Int32) -> Int32

struct Report: Encodable {
    struct Launch: Encodable {
        /// Absolute CLOCK_UPTIME_RAW, so whoever spawned us can add the time before main().
        var mainUptimeNs: UInt64 = 0
        var launchedUptimeNs: UInt64 = 0
        var mainToDidFinishLaunchingMs = 0.0
        var mainToPanelFrontMs = 0.0
        var physFootprintBytes: UInt64 = 0
        var lifetimeMaxPhysFootprintBytes: UInt64 = 0
        var userCpuMs = 0.0
        var systemCpuMs = 0.0
        var diskBytesRead: UInt64 = 0
    }
    struct Idle: Encodable {
        var seconds = 0.0
        var cpuMs = 0.0
        var pkgIdleWakeups: UInt64 = 0
        var interruptWakeups: UInt64 = 0
        var physFootprintBytes: UInt64 = 0
    }
    struct Surface: Encodable {
        var width = 0.0
        var height = 0.0
        var openMs = 0.0
        var openMainCpuMs = 0.0
        var openPhysFootprintBytes: UInt64 = 0
        var openPeakPhysFootprintBytes: UInt64 = 0
        var closedPhysFootprintBytes: UInt64 = 0
    }
    var backingScale = 0.0
    var launch = Launch()
    var idle = Idle()
    var panel = Surface()
    var window = Surface()
    var lifetimeMaxPhysFootprintBytes: UInt64 = 0
}

func usage() -> rusage_info_v6 {
    var info = rusage_info_v6()
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0) }
    }
    precondition(result == 0, "proc_pid_rusage failed")
    return info
}

/// rusage times are in mach ticks, not nanoseconds.
func milliseconds(ticks: UInt64) -> Double {
    var timebase = mach_timebase_info_data_t()
    mach_timebase_info(&timebase)
    return Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1e6
}

func milliseconds(since start: UInt64, on clock: clockid_t = CLOCK_UPTIME_RAW) -> Double {
    Double(clock_gettime_nsec_np(clock) - start) / 1e6
}

// MARK: - App

@MainActor
final class Delegate: NSObject, NSApplicationDelegate {
    private let benchmarks = CommandLine.arguments.contains("--bench-floor")
    private let idleSeconds = option("--idle-seconds", default: 5)
    private let settleSeconds = option("--settle-seconds", default: 1)
    private var panel: Panel!
    private var window: NSWindow?
    private var report = Report()

    func applicationDidFinishLaunching(_ notification: Notification) {
        report.launch.mainToDidFinishLaunchingMs = milliseconds(since: mainStart)
        panel = Panel()
        panel.place(closedSize, display: true)
        panel.orderFrontRegardless()
        CATransaction.flush()
        guard benchmarks else { return }

        let now = usage()
        report.launch.mainToPanelFrontMs = milliseconds(since: mainStart)
        report.launch.mainUptimeNs = mainStart
        report.launch.launchedUptimeNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        report.launch.physFootprintBytes = now.ri_phys_footprint
        report.launch.lifetimeMaxPhysFootprintBytes = now.ri_lifetime_max_phys_footprint
        report.launch.userCpuMs = milliseconds(ticks: now.ri_user_time)
        report.launch.systemCpuMs = milliseconds(ticks: now.ri_system_time)
        report.launch.diskBytesRead = now.ri_diskio_bytesread
        report.backingScale = panel.backingScaleFactor
        // Let launch work that AppKit defers finish before calling anything idle.
        after(settleSeconds) { self.measureIdle() }
    }

    private func measureIdle() {
        let before = usage()
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        after(idleSeconds) {
            let now = usage()
            self.report.idle = Report.Idle(
                seconds: milliseconds(since: start) / 1000,
                cpuMs: milliseconds(ticks: now.ri_user_time + now.ri_system_time - before.ri_user_time - before.ri_system_time),
                pkgIdleWakeups: now.ri_pkg_idle_wkups - before.ri_pkg_idle_wkups,
                interruptWakeups: now.ri_interrupt_wkups - before.ri_interrupt_wkups,
                physFootprintBytes: now.ri_phys_footprint)
            self.measurePanel()
        }
    }

    private func measurePanel() {
        measure(
            open: {
                panel.place(openSize, display: false)
                panel.sensor.show(makePanelContent())
                return panel
            },
            close: {
                self.panel.sensor.show(nil)
                self.panel.place(closedSize, display: true)
            },
            then: {
                self.report.panel = $0
                self.measureWindow()
            })
    }

    private func measureWindow() {
        measure(
            open: {
                let window = makeWindow()
                window.styleMask = windowStyle
                window.setContentSize(windowSize)
                window.titlebarAppearsTransparent = true
                window.titleVisibility = .hidden
                window.backgroundColor = .black
                window.isReleasedWhenClosed = false
                window.isRestorable = false
                window.center()
                window.orderFrontRegardless()
                self.window = window
                return window
            },
            close: {
                self.window?.close()
                self.window?.contentViewController = nil
                self.window = nil
            },
            then: {
                self.report.window = $0
                self.finish()
            })
    }

    /// Times one open up to its first display, then reads memory while open and again once closed.
    private func measure(open: () -> NSWindow, close: @escaping () -> Void, then: @escaping (Report.Surface) -> Void) {
        var surface = Report.Surface()
        resetFootprintInterval(getpid())
        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        autoreleasepool {
            let window = open()
            window.displayIfNeeded()
            CATransaction.flush()
            surface.openMs = milliseconds(since: start)
            surface.openMainCpuMs = milliseconds(since: cpu, on: CLOCK_THREAD_CPUTIME_ID)
            surface.width = window.frame.width
            surface.height = window.frame.height
        }
        after(settleSeconds) {
            let now = usage()
            surface.openPhysFootprintBytes = now.ri_phys_footprint
            surface.openPeakPhysFootprintBytes = now.ri_interval_max_phys_footprint
            autoreleasepool {
                close()
                CATransaction.flush()
            }
            self.after(self.settleSeconds) {
                surface.closedPhysFootprintBytes = usage().ri_phys_footprint
                then(surface)
            }
        }
    }

    private func finish() {
        report.lifetimeMaxPhysFootprintBytes = usage().ri_lifetime_max_phys_footprint
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys]
        FileHandle.standardOutput.write(try! encoder.encode(report) + Data("\n".utf8))
        exit(0)
    }

    /// One shot, so nothing ticks while idle is being measured.
    private func after(_ seconds: Double, _ work: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated(work) }
    }
}

func option(_ name: String, default fallback: Double) -> Double {
    let arguments = CommandLine.arguments
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return fallback }
    return Double(arguments[index + 1]) ?? fallback
}

// `--noop`, or no arguments, shows the closed panel and sleeps until SIGTERM.
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.appearance = NSAppearance(named: .darkAqua)
let delegate = Delegate()
app.delegate = delegate
app.run()
