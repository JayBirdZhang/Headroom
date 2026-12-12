#if HEADROOM_BENCH
import AppKit
import CommonCrypto
import CryptoKit
import QuartzCore
import SQLite3
import SwiftUI
@testable import UsageCore

// The measuring half of `Scripts/bench`. It exists only in builds made with `-DHEADROOM_BENCH`, so
// the app people run has none of it. `Scripts/bench` starts it once per sample, always with a
// throwaway home, and it writes one JSON file per run.
//
//     Headroom --bench <command> --root <.build/bench> --out <file.json> [--option value …]
//
// Every number is named by its unit: `_ms`, `_bytes`, `_count`, `_instructions`.

@MainActor
enum BenchDriver {
    /// Raised when a metric changes meaning, so an old baseline isn't compared with a new number.
    nonisolated static let version = 1

    static func runIfRequestedSync() {
        guard let command = BenchOptions.string("bench") else { return }
        // Launch is timed from the kernel's start of this process, so it does as little as possible first.
        if command == "launch" {
            BenchLaunch.arm()
            return
        }
        Task { @MainActor in
            await runIfRequested()
        }
        RunLoop.main.run()
    }

    static func runIfRequested() async {
        guard let command = BenchOptions.string("bench") else { return }
        // Launch is timed from the kernel's start of this process, so it does as little as possible first.
        if command == "launch" { return BenchLaunch.arm() }
        BenchSandbox.enter()
        let report = BenchReport(command: command)
        switch command {
        case "check": BenchSandbox.describe(report)
        case "fixtures": BenchFixtures.generate(report)
        case "seed": await BenchPrepare.seed(report)
        case "database": await BenchPrepare.database(report)
        case "floors": BenchFloors.run(report)
        case "history": await BenchHistory.run(report)
        case "limits": await BenchLimits.run(report)
        case "probe": BenchProbe.run(report)
        case "import": await BenchHistory.importOnce(report)
        case "glance": BenchApp.run(report, BenchGlance.run)
        case "dashboard": BenchApp.run(report, BenchDashboard.run)
        case "memory": BenchApp.run(report, BenchMemory.run)
        default: BenchSandbox.fail("unknown command \(command)")
        }
        report.finish()
    }
}

// MARK: - Options, output and the sandbox

enum BenchOptions {
    static func string(_ name: String) -> String? {
        let arguments = CommandLine.arguments
        guard let i = arguments.firstIndex(of: "--" + name), arguments.count > i + 1 else { return nil }
        return arguments[i + 1]
    }

    static func int(_ name: String, _ fallback: Int) -> Int { string(name).flatMap(Int.init) ?? fallback }

    static func url(_ name: String) -> URL {
        guard let path = string(name) else { BenchSandbox.fail("--\(name) is missing") }
        return URL(fileURLWithPath: path)
    }
}

/// What one run found. Values only: medians across runs are `Scripts/bench`'s job.
final class BenchReport: @unchecked Sendable {
    private let command: String
    private var metrics: [String: Double] = [:]
    private var digests: [String: String] = [:]
    private var info: [String: Any] = [:]

    init(command: String) { self.command = command }

    func set(_ name: String, _ value: Double) { metrics[name] = value.isFinite ? value : nil }
    func set(_ name: String, _ value: some BinaryInteger) { metrics[name] = Double(value) }
    func note(_ name: String, _ value: Any) { info[name] = value }

    /// Saves exact results as sorted JSON next to the report, and their SHA-256 in it.
    func digest(_ name: String, _ value: Any) {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            BenchSandbox.fail("the \(name) digest isn't JSON")
        }
        digests[name] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if let folder = BenchOptions.string("digest-dir") {
            try? data.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".json"))
        }
    }

    func finish() -> Never {
        let all: [String: Any] = ["driver": BenchDriver.version, "command": command, "metrics": metrics, "digests": digests, "info": info]
        let data = (try? JSONSerialization.data(withJSONObject: all, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        do { try data.write(to: BenchOptions.url("out")) } catch { BenchSandbox.fail("couldn't write the report: \(error)") }
        // Skips exit handlers, which have nothing left to do and can hang on AppKit.
        _exit(0)
    }
}

/// Every path the app uses has to be inside `--root`, or nothing runs.
enum BenchSandbox {
    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("bench: \(message)\n".utf8))
        _exit(78)
    }

    @MainActor
    static func enter() {
        let root = BenchOptions.url("root").resolvingSymlinksInPath().path + "/"
        func check(_ what: String, _ url: URL) {
            guard (url.resolvingSymlinksInPath().path + "/").hasPrefix(root) else { fail("\(what) is outside the sandbox: \(url.path)") }
        }
        // Home first: asking for the support folder also creates it.
        check("home", Paths.home)
        redirectTemporaryFiles(to: Paths.home.deletingLastPathComponent().appendingPathComponent("tmp"))
        check("temporary folder", FileManager.default.temporaryDirectory)
        check("support folder", Paths.appSupport)
        for folder in UsageStore.logRoots { check("log folder", folder) }
        guard let db = ProcessInfo.processInfo.environment["HEADROOM_DB"] else { fail("HEADROOM_DB isn't set") }
        check("database", URL(fileURLWithPath: db))
        if let out = BenchOptions.string("out") { check("report", URL(fileURLWithPath: out)) }

        let preferences = Preferences.shared
        preferences.isTemporary = true
        preferences.palette = .catppuccin
        preferences.layout = .meters
        preferences.texture = .solid
        preferences.measure = .cost
        preferences.hiddenGauges = []
        preferences.movesPointer = false
        preferences.sendsAlerts = false
    }

    /// macOS ignores `TMPDIR` here, and the app clones Antigravity's databases into the temporary folder.
    private static func redirectTemporaryFiles(to folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let selector = #selector(getter: FileManager.temporaryDirectory)
        guard let method = class_getInstanceMethod(FileManager.self, selector) else { fail("couldn't redirect temporary files") }
        let replacement: @convention(block) (AnyObject) -> NSURL = { _ in folder as NSURL }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
        // Atomic writes make their file in a folder of their own when macOS's sandbox is on.
        let other = #selector(FileManager.url(for:in:appropriateFor:create:))
        guard let method = class_getInstanceMethod(FileManager.self, other) else { fail("couldn't redirect atomic writes") }
        typealias Original = @convention(c) (AnyObject, Selector, UInt, UInt, NSURL?, Bool, NSErrorPointer) -> NSURL?
        let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
        let redirect: @convention(block) (AnyObject, UInt, UInt, NSURL?, Bool, NSErrorPointer) -> NSURL? = { manager, directory, domain, near, create, error in
            guard directory == FileManager.SearchPathDirectory.itemReplacementDirectory.rawValue else {
                return original(manager, other, directory, domain, near, create, error)
            }
            // Its own each time, as it's removed after the write.
            let made = folder.appendingPathComponent(UUID().uuidString)
            try? FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
            return made as NSURL
        }
        method_setImplementation(method, imp_implementationWithBlock(redirect))
    }

    @MainActor
    static func describe(_ report: BenchReport) {
        report.note("home", Paths.home.path)
        report.note("support", Paths.appSupport.path)
        report.note("temporary", FileManager.default.temporaryDirectory.path)
        report.note("claude_roots", UsageStore.claudeRoots.map(\.path))
        report.note("antigravity_roots", UsageStore.antigravityRoots.map(\.path))
        report.note("bundle", Bundle.main.bundleIdentifier ?? "none")
        report.note("today", DayKey.string(for: Date()))
        report.note("time_zone", TimeZone.current.identifier)
        report.note("fixture_version", BenchFixtures.version)
        report.note("display_hz", NSScreen.screens.first?.maximumFramesPerSecond ?? 0)
        report.note("display_asleep", CGDisplayIsAsleep(CGMainDisplayID()) != 0)
        report.note("screen_locked", BenchApp.isLocked)
        report.note("reduce_motion", NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        // The launched app must never move the pointer. `Scripts/bench` passes this setting as an argument.
        report.note("pointer_setting_works", UserDefaults.standard.object(forKey: "movesPointer") as? Bool == false)
        // CPU times come in ticks of the Mach clock. A spin of known length shows the conversion is right.
        let before = BenchMeter.usage(), start = BenchMeter.now()
        while BenchMeter.now() - start < 200_000_000 {}
        let after = BenchMeter.usage()
        report.note("cpu_ms_for_200ms_spin", Double(after.cpu - before.cpu) / 1e6)
        report.note("interval_peak_works", BenchMeter.resetPeak())
    }
}

// MARK: - Meters

enum BenchMeter {
    struct Usage {
        /// Nanoseconds of user plus system time.
        var cpu: UInt64 = 0
        var user: UInt64 = 0
        var system: UInt64 = 0
        var instructions: UInt64 = 0
        var footprint: UInt64 = 0
        var lifetimePeak: UInt64 = 0
        var intervalPeak: UInt64 = 0
        var diskRead: UInt64 = 0
        var logicalWrites: UInt64 = 0
        var idleWakeups: UInt64 = 0
        var interruptWakeups: UInt64 = 0
        var energy: UInt64 = 0
        var start: UInt64 = 0
    }

    private static let timebase: (UInt64, UInt64) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (UInt64(info.numer), UInt64(info.denom))
    }()

    static func nanoseconds(_ ticks: UInt64) -> UInt64 { ticks * timebase.0 / timebase.1 }
    static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
    static func ms(since start: UInt64) -> Double { Double(now() - start) / 1e6 }

    static func usage(of pid: pid_t = getpid()) -> Usage { reading(pid) ?? Usage() }

    static func reading(_ pid: pid_t) -> Usage? {
        var info = rusage_info_v6()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
        }
        guard result == 0 else { return nil }
        return Usage(
            cpu: nanoseconds(info.ri_user_time) + nanoseconds(info.ri_system_time), user: nanoseconds(info.ri_user_time),
            system: nanoseconds(info.ri_system_time), instructions: info.ri_instructions, footprint: info.ri_phys_footprint,
            lifetimePeak: info.ri_lifetime_max_phys_footprint, intervalPeak: info.ri_interval_max_phys_footprint,
            diskRead: info.ri_diskio_bytesread, logicalWrites: info.ri_logical_writes, idleWakeups: info.ri_pkg_idle_wkups,
            interruptWakeups: info.ri_interrupt_wkups, energy: info.ri_energy_nj, start: nanoseconds(info.ri_proc_start_abstime))
    }

    private static let reset: (@convention(c) (pid_t) -> Int32)? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "proc_reset_footprint_interval")
        .map { unsafeBitCast($0, to: (@convention(c) (pid_t) -> Int32).self) }

    /// Starts a new interval for `intervalPeak`.
    @discardableResult
    static func resetPeak() -> Bool { reset.map { $0(getpid()) == 0 } ?? false }

    /// The calling thread's CPU time in milliseconds.
    static func threadCPU() -> Double {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(pthread_mach_thread_np(pthread_self()), thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return .nan }
        return Double(info.user_time.seconds + info.system_time.seconds) * 1000 + Double(info.user_time.microseconds + info.system_time.microseconds) / 1000
    }

    static func median(_ values: [Double]) -> Double { percentile(values, 0.5) }

    static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return .nan }
        let sorted = values.sorted(), place = p * Double(sorted.count - 1), low = Int(place)
        return sorted[low] + (sorted[min(low + 1, sorted.count - 1)] - sorted[low]) * (place - Double(low))
    }
}

/// Times `count` runs of something and reports the median, the CPU time and the instructions of one.
extension BenchReport {
    /// For code that never waits: what it autoreleases goes after each run, as after each of the app's jobs.
    func timeEach(_ name: String, count: Int, isolation: isolated (any Actor)? = #isolation, _ body: () throws -> Void) async {
        await time(name, count: count, peak: true) { try autoreleasepool { try body() } }
    }

    func time(_ name: String, count: Int, peak: Bool = false, isolation: isolated (any Actor)? = #isolation, _ body: () async throws -> Void) async {
        do {
            // Once to load code and fill caches. The app has long done that by the time it matters.
            // The most memory one run takes shows only here: later ones reuse what it left behind.
            malloc_zone_pressure_relief(nil, 0)
            BenchMeter.resetPeak()
            let base = BenchMeter.usage().footprint
            try await body()
            if peak { set(name + "_peak_delta_bytes", Double(BenchMeter.usage().intervalPeak) - Double(base)) }
            var walls: [Double] = []
            walls.reserveCapacity(count)
            let before = BenchMeter.usage()
            for _ in 0..<count {
                let start = BenchMeter.now()
                try await body()
                walls.append(BenchMeter.ms(since: start))
            }
            let after = BenchMeter.usage()
            set(name + "_ms", BenchMeter.median(walls))
            set(name + "_cpu_ms", Double(after.cpu - before.cpu) / 1e6 / Double(count))
            set(name + "_instructions", Double(after.instructions - before.instructions) / Double(count))
        } catch {
            BenchSandbox.fail("\(name): \(error)")
        }
    }
}

// MARK: - Made-up history

/// SplitMix64. Its own copy, so changing the snapshots' made-up data never changes the fixtures.
struct BenchRandom: RandomNumberGenerator {
    private var state: UInt64
    init(_ seed: Int) { state = UInt64(bitPattern: Int64(seed)) &* 0xD134_2543_DE82_EF95 &+ 0x2545_F491_4F6C_DD1D }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &self) }
    mutating func chance(_ p: Double) -> Bool { Double.random(in: 0..<1, using: &self) < p }
    mutating func pick<T>(_ items: [T]) -> T { items[int(0...items.count - 1)] }

    private static let letters = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".utf8)
    private static let hex = Array("0123456789abcdef".utf8)

    mutating func id(_ prefix: String) -> String {
        prefix + String(decoding: (0..<22).map { _ in Self.letters[int(0...61)] }, as: UTF8.self)
    }

    mutating func uuid() -> String {
        var out: [UInt8] = []
        out.reserveCapacity(36)
        for i in 0..<32 {
            if [8, 12, 16, 20].contains(i) { out.append(UInt8(ascii: "-")) }
            out.append(Self.hex[int(0...15)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}

/// Ninety days of one person's Claude Code and Antigravity history, the same every time. Times are
/// relative to the day it was made (`anchor`), so day offsets and hours never change between runs.
enum BenchFixtures {
    /// Raised whenever the files come out different.
    static let version = 9
    static let days = 90

    /// Per unit of scale. Calibrated so that 1x makes a database of about 2.1 MB.
    static let sessions = 190, subagents = 66, conversations = 20

    struct File {
        var path: String
        var bytes: [UInt8]
        var modified: Int64
        /// Everything that has to be remembered to never count a thing twice.
        var ids: [String]
        var messages: Int
    }

    static var anchor: Int64 { Int64(Calendar.current.startOfDay(for: Date()).timeIntervalSince1970) * 1000 }

    static func generate(_ report: BenchReport) {
        let scale = BenchOptions.int("scale", 1), folder = BenchOptions.url("fixture"), fm = FileManager.default
        let started = BenchMeter.now()
        try? fm.removeItem(at: folder)
        for name in ["claude/projects", "gemini/antigravity-cli/conversations", "gemini/antigravity/conversations", "pristine"] {
            do { try fm.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true) } catch {
                BenchSandbox.fail("couldn't make the fixture folder: \(error)")
            }
        }
        let writer = Transcripts(scale: scale, anchor: anchor), total = (sessions + subagents) * scale
        let lock = NSLock()
        nonisolated(unsafe) var ids: [[String]] = Array(repeating: [], count: total + conversations * scale)
        nonisolated(unsafe) var bytes = 0, messages = 0, generations = 0
        DispatchQueue.concurrentPerform(iterations: total) { i in
            autoreleasepool {
                let file = i < sessions * scale ? writer.session(i) : writer.subagent(i - sessions * scale)
                save(file.bytes, to: folder.appendingPathComponent("claude/projects/" + file.path), modified: file.modified)
                lock.withLock { ids[i] = file.ids; bytes += file.bytes.count; messages += file.messages }
            }
        }
        DispatchQueue.concurrentPerform(iterations: conversations * scale) { i in
            autoreleasepool {
                let root = i % 3 == 2 ? "gemini/antigravity/conversations/" : "gemini/antigravity-cli/conversations/"
                let made = Conversations.write(i, anchor: anchor, to: folder.appendingPathComponent(root))
                lock.withLock { ids[total + i] = made.ids; generations += made.generations }
            }
        }
        // One transcript and one conversation that the incremental benchmarks add to, with clean copies.
        let live = writer.live()
        save(live.bytes, to: folder.appendingPathComponent("pristine/live.jsonl"), modified: live.modified)
        let talk = Conversations.write(-1, anchor: anchor, to: folder.appendingPathComponent("pristine"), name: "live")
        restoreLive(folder)

        let unique = Set(ids.joined()).union(live.ids + talk.ids).sorted()
        try? Data(unique.joined(separator: "\n").utf8).write(to: folder.appendingPathComponent("ids.txt"))
        try? Data(BenchPrices.json.utf8).write(to: folder.appendingPathComponent("models.dev.json"))
        let manifest: [String: Any] = [
            "version": version, "scale": scale, "anchor": DayKey.string(for: Date()), "time_zone": TimeZone.current.identifier,
            "transcripts": total + 1, "transcript_bytes": bytes + live.bytes.count, "messages": messages + live.messages,
            "conversations": conversations * scale + 1, "generations": generations + talk.generations, "unique_ids": unique.count,
            "records": unique.count { $0.hasPrefix("msg_") || $0.hasPrefix("resp_") },
        ]
        for (key, value) in manifest { report.note(key, value) }
        report.set("generate_ms", BenchMeter.ms(since: started))
        // Last, so a half-made fixture is never used.
        try? JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys, .prettyPrinted]).write(to: folder.appendingPathComponent("fixture.json"))
    }

    static func liveTranscript(_ fixture: URL) -> URL { fixture.appendingPathComponent("claude/projects/-Users-dev-work-live/live.jsonl") }
    static func liveConversation(_ fixture: URL) -> URL { fixture.appendingPathComponent("gemini/antigravity-cli/conversations/live.db") }

    /// The only two files a benchmark ever changes. Done before each run, so a run that was killed
    /// halfway can't spoil the next one.
    static func restoreLive(_ fixture: URL) {
        let fm = FileManager.default
        for (clean, live) in [("live.jsonl", liveTranscript(fixture)), ("live.db", liveConversation(fixture))] {
            let source = fixture.appendingPathComponent("pristine/" + clean)
            try? fm.createDirectory(at: live.deletingLastPathComponent(), withIntermediateDirectories: true)
            for extra in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: live.path + extra) }
            do { try fm.copyItem(at: source, to: live) } catch { BenchSandbox.fail("couldn't restore \(clean): \(error)") }
        }
    }

    static func save(_ bytes: [UInt8], to url: URL, modified: Int64) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { BenchSandbox.fail("couldn't write \(url.path)") }
        defer { close(fd) }
        var done = 0
        while done < bytes.count {
            let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + done, bytes.count - done) }
            guard n > 0 else { BenchSandbox.fail("couldn't write \(url.path): \(errno)") }
            done += n
        }
        touch(fd, modified)
    }

    /// Imports go oldest first, so the dates have to be the same every time too.
    static func touch(_ fd: Int32, _ millis: Int64) {
        let time = timespec(tv_sec: Int(millis / 1000), tv_nsec: Int(millis % 1000) * 1_000_000)
        var times = [time, time]
        futimens(fd, &times)
    }

    /// Claude Code transcripts. Field names and their order follow the format; the words are nonsense.
    struct Transcripts {
        let scale: Int
        let anchor: Int64
        private let projects: Int
        private let lines: [String]
        private let noise: [UInt8]
        private let dayWeights: [Double]

        init(scale: Int, anchor: Int64) {
            self.scale = scale
            self.anchor = anchor
            projects = 12 * min(scale, 10)
            var r = BenchRandom(90_001)
            let words = "value index result buffer handler request parse token window model layout update cursor store render import query daily total price limit reset state frame panel chart hover queue retry cache stream offset".split(separator: " ").map(String.init)
            lines = (0..<512).map { _ in
                String(repeating: " ", count: 2 * r.int(0...4)) + (0..<r.int(3...9)).map { _ in r.pick(words) }.joined(separator: " ")
            }
            noise = (0..<65_536).map { _ in Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)[r.int(0...63)] }
            // Busy and quiet days, quieter at weekends, and a little more of everything lately.
            dayWeights = (0..<BenchFixtures.days).map { d in
                Double.random(in: 0.3...1.7, using: &r) * (d % 7 >= 5 ? 0.25 : 1) * (1.3 - 0.6 * Double(d) / 90)
            }
        }

        /// Local time `hour` on the day `offset` days before the anchor, in epoch milliseconds.
        private func time(day offset: Int, _ r: inout BenchRandom) -> Int64 {
            let hour = offset == 0 ? r.int(8...17) : r.pick([8, 9, 9, 10, 10, 11, 11, 12, 13, 14, 14, 15, 15, 16, 16, 17, 18, 20, 21, 21, 22, 23, 0, 1])
            return anchor - Int64(offset) * 86_400_000 + Int64(hour) * 3_600_000 + Int64(r.int(0...3_599_999))
        }

        private func day(_ r: inout BenchRandom) -> Int {
            var place = Double.random(in: 0..<dayWeights.reduce(0, +), using: &r)
            for (offset, weight) in dayWeights.enumerated() {
                place -= weight
                if place < 0 { return offset }
            }
            return 0
        }

        private func project(_ i: Int) -> String { "project-\(String(format: "%03d", i % projects))" }

        private static func turns(_ r: inout BenchRandom) -> Int { r.int(3...11) }

        func session(_ i: Int) -> File {
            var identity = BenchRandom(1_000_000 + i)
            let id = identity.uuid()
            // Every twelfth session resumes the one before it: its first turns are copied in.
            let isFork = i % 12 == 7
            let home = project(isFork ? i - 1 : i)
            var t = Writer(self, session: id, project: home)
            if isFork {
                var parent = BenchRandom(2_000_000 + i - 1)
                t.start(at: time(day: day(&parent), &parent), long: (i - 1) % 23 == 11, oneHour: parent.chance(0.3), isSubagent: false, &parent)
                for _ in 0..<min(Self.turns(&parent), 4) { t.turn(&parent) }
                t.ids = []
                t.messages = 0
                var r = BenchRandom(3_000_000 + i)
                t.clock += Int64(r.int(600_000...5_400_000))
                for _ in 0..<r.int(1...4) { t.turn(&r) }
            } else {
                var r = BenchRandom(2_000_000 + i)
                // The first session is ninety days old and the second is from today.
                let picked = day(&r), start = time(day: i == 0 ? BenchFixtures.days - 1 : i == 1 ? 0 : picked, &r)
                let oneHour = r.chance(0.3)
                t.start(at: start, long: i % 23 == 11, oneHour: oneHour, isSubagent: false, &r)
                for _ in 0..<Self.turns(&r) { t.turn(&r) }
            }
            return t.file("-Users-dev-work-\(home)/\(id).jsonl")
        }

        func subagent(_ i: Int) -> File {
            var identity = BenchRandom(1_000_000 + i * 2)
            let id = identity.uuid(), home = project(i * 2)
            var t = Writer(self, session: id, project: home), r = BenchRandom(4_000_000 + i)
            let start = time(day: day(&r), &r)
            t.start(at: start, long: false, oneHour: false, isSubagent: true, &r)
            for _ in 0..<r.int(1...2) { t.turn(&r, steps: r.int(5...10)) }
            return t.file("-Users-dev-work-\(home)/\(id)/subagents/agent-\(r.uuid().prefix(8)).jsonl")
        }

        func live() -> File {
            var t = Writer(self, session: "live", project: "live"), r = BenchRandom(5_000_000)
            t.start(at: anchor + 18 * 3_600_000, long: false, oneHour: false, isSubagent: false, &r)
            for _ in 0..<6 { t.turn(&r) }
            return t.file("live.jsonl")
        }

        /// One more prompt and its answer, as the incremental benchmarks add.
        func addition(_ n: Int) -> [UInt8] {
            var t = Writer(self, session: "live", project: "live"), r = BenchRandom(6_000_000 + n)
            t.start(at: anchor + 20 * 3_600_000 + Int64(n) * 60_000, long: false, oneHour: false, isSubagent: false, &r)
            t.turn(&r, steps: 2)
            return t.bytes
        }

        private struct Writer {
            let source: Transcripts
            let session: String
            let project: String
            var bytes: [UInt8] = []
            var ids: [String] = []
            var messages = 0
            var clock: Int64 = 0
            private var parent = "null"
            private var model = ""
            private var context = 0
            private var oneHour = false
            private var isSubagent = false
            private var last: Int64 = 0

            init(_ source: Transcripts, session: String, project: String) {
                self.source = source
                self.session = session
                self.project = project
                bytes.reserveCapacity(1 << 17)
            }

            func file(_ path: String) -> File { File(path: path, bytes: bytes, modified: last, ids: ids, messages: messages) }

            mutating func start(at time: Int64, long: Bool, oneHour: Bool, isSubagent: Bool, _ r: inout BenchRandom) {
                clock = time
                self.oneHour = oneHour
                self.isSubagent = isSubagent
                model = isSubagent ? r.pick(["claude-haiku-5-5", "claude-sonnet-5-5"])
                    : r.pick(["claude-opus-5-5", "claude-opus-5-5", "claude-opus-5-5", "claude-sonnet-5-5", "claude-sonnet-5-5-20260915", "claude-fable-5-2"])
                context = long ? r.int(185_000...230_000) : r.int(14_000...40_000)
                if long { model = "claude-opus-5-5" }
                line(#"{"type":"file-history-snapshot","messageId":"\#(r.uuid())","snapshot":{"trackedFileBackups":{}},"isSnapshotUpdate":false}"#)
            }

            private mutating func line(_ text: String) {
                bytes.append(contentsOf: text.utf8)
                bytes.append(0x0A)
            }

            private var head: String {
                #"{"parentUuid":\#(parent),"isSidechain":\#(isSubagent),"userType":"external","cwd":"/Users/dev/work/\#(project)","sessionId":"\#(session)","version":"2.1.47","gitBranch":"main","#
            }

            private mutating func tail(_ r: inout BenchRandom) -> String {
                let id = r.uuid()
                parent = "\"\(id)\""
                last = clock
                return #""uuid":"\#(id)","timestamp":"\#(BenchFixtures.timestamp(clock))""#
            }

            /// About `size` characters of made-up program text, escaped for JSON.
            private func text(_ size: Int, _ r: inout BenchRandom) -> String {
                var out = "", i = r.int(0...511)
                out.reserveCapacity(size + 80)
                while out.utf8.count < size {
                    out += source.lines[i % 512]
                    out += "\\n"
                    i += 1
                }
                return out
            }

            private func signature(_ size: Int, _ r: inout BenchRandom) -> String {
                let at = r.int(0...(65_535 - size))
                return String(decoding: source.noise[at..<at + size], as: UTF8.self)
            }

            mutating func turn(_ r: inout BenchRandom, steps: Int? = nil) {
                clock += Int64(r.int(20_000...600_000))
                let prompt = text(r.int(40...500), &r), origin = r.chance(0.5) ? #","origin":{"kind":"human"}"# : ""
                let end = tail(&r)
                line(head + #""type":"user","message":{"role":"user","content":"\#(prompt)"},"# + end + origin + "}")
                if !isSubagent { ids.append("p:" + parent.dropFirst().dropLast()) }
                let count = steps ?? r.int(1...7)
                for step in 0..<count { message(isLast: step == count - 1, &r) }
                line(head + #""type":"system","subtype":"turn_duration","durationMs":\#(r.int(4_000...90_000)),"# + tail(&r) + "}")
                if context > 150_000, context < 185_000 || r.chance(0.04) { compact(&r) }
            }

            private mutating func compact(_ r: inout BenchRandom) {
                clock += 9_000
                let before = context
                context = r.int(12_000...22_000)
                let end = tail(&r)
                ids.append("c:" + parent.dropFirst().dropLast())
                line(head + #""type":"system","subtype":"compact_boundary","content":"Conversation compacted","isMeta":false,"#
                    + end + #","compactMetadata":{"trigger":"auto","preTokens":\#(before),"postTokens":\#(context)}}"#)
                let summary = text(2_000, &r)
                line(head + #""type":"user","isCompactSummary":true,"message":{"role":"user","content":"\#(summary)"},"# + tail(&r) + "}")
            }

            private mutating func message(isLast: Bool, _ r: inout BenchRandom) {
                let id = r.id("msg_01"), request = r.id("req_01")
                ids.append(id)
                messages += 1
                let written = r.int(300...5_000), output = r.chance(0.2) ? r.int(1_500...9_000) : r.int(60...1_400)
                let hourly = oneHour ? written : 0
                let cached = context, input = r.int(2...12)
                context += written
                var advisor = ""
                if r.chance(0.03) {
                    let words = r.int(200...1_500)
                    advisor = #",{"type":"advisor_message","model":"claude-fable-5-2","input_tokens":\#(r.int(8_000...60_000)),"output_tokens":\#(words),"cache_creation_input_tokens":0,"cache_read_input_tokens":0}"#
                }

                // One line per block while it streams. Only the last has the final counts.
                var blocks: [String] = [], calls: [(id: String, name: String)] = []
                if r.chance(0.4) { blocks.append(#"{"type":"thinking","thinking":"","signature":"\#(signature(r.int(100...160), &r))"}"#) }
                if isLast || r.chance(0.45) || blocks.isEmpty { blocks.append(#"{"type":"text","text":"\#(text(r.int(40...200), &r))"}"#) }
                if !isLast {
                    for _ in 0..<(r.chance(0.14) ? 2 : 1) {
                        let call = (id: r.id("toolu_01"), name: r.pick(["Bash", "Bash", "Bash", "Read", "Read", "Read", "Edit", "Edit", "Write", "Grep", "Glob", "mcp__docs__search", "WebFetch", "Task"]))
                        calls.append(call)
                        blocks.append(#"{"type":"tool_use","id":"\#(call.id)","name":"\#(call.name)","input":{"file_path":"/Users/dev/work/\#(project)/Sources/File\#(r.int(1...80)).swift","command":"\#(text(60, &r))"}}"#)
                    }
                }
                clock += Int64(r.int(1_500...12_000))
                for (i, block) in blocks.enumerated() {
                    let done = i == blocks.count - 1
                    if i > 0 { clock += Int64(r.int(400...14_000)) }
                    let iterations = done ? #","iterations":[{"type":"message","model":"\#(model)","input_tokens":\#(input),"output_tokens":\#(output)}\#(advisor)]"# : ""
                    let usage = #"{"input_tokens":\#(input),"cache_creation_input_tokens":\#(written),"cache_read_input_tokens":\#(cached),"cache_creation":{"ephemeral_5m_input_tokens":\#(written - hourly),"ephemeral_1h_input_tokens":\#(hourly)},"output_tokens":\#(done ? output : min(output, 1 + i * 7)),"service_tier":"standard"\#(iterations)}"#
                    line(head + #""message":{"model":"\#(model)","id":"\#(id)","type":"message","role":"assistant","content":[\#(block)],"stop_reason":\#(done ? (isLast ? "\"end_turn\"" : "\"tool_use\"") : "null"),"stop_sequence":null,"usage":\#(usage)},"requestId":"\#(request)","type":"assistant","# + tail(&r) + "}")
                }
                context += output
                for call in calls { result(call, &r) }
            }

            private mutating func result(_ call: (id: String, name: String), _ r: inout BenchRandom) {
                clock += Int64(r.int(80...9_000))
                func begin(_ content: String) -> String {
                    #""type":"user","message":{"role":"user","content":[{"tool_use_id":"\#(call.id)","type":"tool_result","content":"\#(content)"}]},"#
                }
                let file = "/Users/dev/work/\(project)/Sources/File\(r.int(1...80)).swift"
                switch call.name {
                case "Edit":
                    let hunks = (0..<r.int(1...3)).map { _ -> String in
                        let changed = (0..<r.int(2...18)).map { _ in "\"" + r.pick(["+", "+", "-", " "]) + r.pick(source.lines) + "\"" }
                        return #"{"oldStart":\#(r.int(1...400)),"oldLines":\#(changed.count),"newStart":\#(r.int(1...400)),"newLines":\#(changed.count),"lines":[\#(changed.joined(separator: ","))]}"#
                    }
                    let original = text(r.int(150...500), &r)
                    ids.append("e:" + call.id)
                    line(head + begin("The file \(file) has been updated.") + tail(&r)
                        + #","toolUseResult":{"filePath":"\#(file)","originalFile":"\#(original)","structuredPatch":[\#(hunks.joined(separator: ","))],"userModified":false}}"#)
                case "Write":
                    let content = text(r.int(200...1_400), &r)
                    ids.append("e:" + call.id)
                    line(head + begin("File created successfully at: \(file)") + tail(&r)
                        + #","toolUseResult":{"type":"create","filePath":"\#(file)","content":"\#(content)","structuredPatch":[]}}"#)
                default:
                    // Most results are short; one in eight is a wall of output, which the log repeats.
                    let output = text(r.chance(0.12) ? r.int(1_000...4_000) : r.int(30...120), &r)
                    line(head + begin(output) + tail(&r) + #","toolUseResult":{"stdout":"\#(output)","stderr":"","interrupted":false,"isImage":false}}"#)
                }
            }
        }
    }

    /// `2026-10-15T07:52:26.877Z`.
    static func timestamp(_ millis: Int64) -> String {
        var seconds = time_t(millis / 1000), parts = tm()
        gmtime_r(&seconds, &parts)
        func pad(_ n: some BinaryInteger, _ width: Int) -> String {
            let s = String(n)
            return String(repeating: "0", count: max(width - s.count, 0)) + s
        }
        return "\(parts.tm_year + 1900)-\(pad(parts.tm_mon + 1, 2))-\(pad(parts.tm_mday, 2))T\(pad(parts.tm_hour, 2)):\(pad(parts.tm_min, 2)):\(pad(parts.tm_sec, 2)).\(pad(millis % 1000, 3))Z"
    }

    /// Antigravity keeps one SQLite database per conversation, with Protocol Buffers inside.
    enum Conversations {
        private static func varint(_ value: UInt64) -> [UInt8] {
            var value = value, out: [UInt8] = []
            repeat {
                out.append(UInt8(value & 0x7F) | (value >= 0x80 ? 0x80 : 0))
                value >>= 7
            } while value > 0
            return out
        }

        private static func int(_ field: Int, _ value: Int) -> [UInt8] { varint(UInt64(field << 3)) + varint(UInt64(value)) }
        private static func bytes(_ field: Int, _ value: [UInt8]) -> [UInt8] { varint(UInt64(field << 3 | 2)) + varint(UInt64(value.count)) + value }
        private static func string(_ field: Int, _ value: String) -> [UInt8] { bytes(field, Array(value.utf8)) }
        private static func time(_ field: Int, _ seconds: Int64) -> [UInt8] { bytes(field, int(1, Int(seconds)) + int(2, 250_000_000)) }

        static func write(_ i: Int, anchor: Int64, to folder: URL, name: String? = nil) -> (ids: [String], generations: Int) {
            // Every tenth conversation is a copy of the one before, with a few more replies.
            let isCopy = i % 10 == 9
            var r = BenchRandom(7_000_000 + (isCopy ? i - 1 : i)), own = BenchRandom(8_000_000 + i)
            let url = folder.appendingPathComponent((name ?? own.uuid()) + ".db")
            let day = i < 0 ? 0 : r.int(0...BenchFixtures.days - 1)
            var clock = anchor / 1000 - Int64(day) * 86_400 + Int64(day == 0 ? r.int(8...17) : r.int(8...21)) * 3600
            let model = r.pick(["gemini-4-neon", "gemini-4-neon", "gemini-4-neon", "gemini-4-carbon", "gemini-4-carbon", "claude-opus-4-6"])
            let count = r.int(8...18), leavesWAL = i >= 0 && i % 3 == 0

            let db = Handle(url)
            // Some of Antigravity's databases have 32 KB pages.
            db.exec("PRAGMA page_size = \(i % 4 == 1 ? 32768 : 4096); PRAGMA journal_mode = WAL; PRAGMA synchronous = OFF;")
            db.exec("""
            CREATE TABLE steps (idx integer, step_type integer NOT NULL DEFAULT 0, metadata blob, step_payload blob, PRIMARY KEY (idx));
            CREATE TABLE gen_metadata (idx integer, data blob, size integer NOT NULL DEFAULT 0, PRIMARY KEY (idx));
            """)
            var ids: [String] = [], context = r.int(6_000...20_000)
            for g in 0..<count {
                if leavesWAL, g == count - 3 { db.exec("PRAGMA wal_checkpoint(TRUNCATE); PRAGMA wal_autocheckpoint = 0;") }
                if isCopy, g == count / 2 { r = own }
                let large = i > 0 && i % 9 == 4 && g == 2
                clock += Int64(r.int(8...240))
                let request = r.int(600...5_000)
                let id = add(to: db, index: g, at: clock, model: model, context: &context, request: large ? 500_000 : request, &r)
                if !isCopy || g >= count / 2 { ids.append(id) }
            }
            // Closing would fold the WAL into the database, as it isn't while Antigravity runs.
            let fm = FileManager.default, pair = [url.path, url.path + "-wal"]
            if leavesWAL { for path in pair { try? fm.copyItem(atPath: path, toPath: path + ".open") } }
            db.close()
            if leavesWAL {
                for path in pair {
                    try? fm.removeItem(atPath: path)
                    do { try fm.moveItem(atPath: path + ".open", toPath: path) } catch { BenchSandbox.fail("couldn't keep the WAL: \(error)") }
                }
            }
            for path in [url.path, url.path + "-wal"] {
                let fd = open(path, O_RDWR)
                if fd >= 0 { touch(fd, clock * 1000); Darwin.close(fd) }
            }
            try? FileManager.default.removeItem(atPath: url.path + "-shm")
            return (ids, count)
        }

        /// One more reply in the conversation the incremental benchmarks use.
        static func append(_ n: Int, anchor: Int64, to url: URL) {
            let db = Handle(url)
            var r = BenchRandom(9_000_000 + n), context = 30_000
            add(to: db, index: 1000 + n, at: anchor / 1000 + 20 * 3600 + Int64(n) * 60, model: "gemini-4-neon", context: &context, request: 2_000, &r)
            db.close()
        }

        @discardableResult
        private static func add(to db: Handle, index: Int, at clock: Int64, model: String, context: inout Int, request: Int, _ r: inout BenchRandom) -> String {
            let id = r.id("resp_"), input = r.int(200...6_000), output = r.int(40...2_500)
            var usage = int(1, 1532) + int(2, input) + int(3, output)
            usage += int(5, context) + int(6, 24) + string(7, id) + int(9, output / 3) + int(10, output - output / 3)
            context += input + output
            var generation = bytes(1, [UInt8](repeating: 0x41, count: request / 2)) + bytes(2, [UInt8](repeating: 0x42, count: request / 2))
            generation += int(3, 1532) + bytes(4, usage) + bytes(11, int(1, 7)) + string(19, model)
            generation += bytes(20, string(1, "used_claude") + string(2, "false"))
            let step = index * 2 + 1
            db.insert("INSERT INTO gen_metadata (idx, data, size) VALUES (?, ?, \(request))", index,
                      bytes(2, varint(UInt64(step)) + varint(UInt64(step + 1))) + string(4, "trajectory") + bytes(1, generation))
            db.insert("INSERT INTO steps (idx, metadata) VALUES (?, ?)", step,
                      time(1, clock - 9) + int(3, 2) + time(6, clock - 1) + time(7, clock) + time(8, clock) + bytes(9, usage))
            db.insert("INSERT INTO steps (idx, metadata) VALUES (?, ?)", step + 1, time(1, clock) + int(3, 5))
            return id
        }

        /// A raw connection: the app's own wrapper always tidies up its WAL when it closes.
        private final class Handle {
            private var db: OpaquePointer?

            init(_ url: URL) {
                guard sqlite3_open(url.path, &db) == SQLITE_OK else { BenchSandbox.fail("couldn't open \(url.path)") }
            }

            func exec(_ sql: String) {
                guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { BenchSandbox.fail("SQLite: \(String(cString: sqlite3_errmsg(db)))") }
            }

            func insert(_ sql: String, _ index: Int, _ blob: [UInt8]) {
                var statement: OpaquePointer?
                sqlite3_prepare_v2(db, sql, -1, &statement, nil)
                defer { sqlite3_finalize(statement) }
                sqlite3_bind_int64(statement, 1, Int64(index))
                let result = blob.withUnsafeBytes { bytes -> Int32 in
                    sqlite3_bind_blob(statement, 2, bytes.baseAddress, Int32(bytes.count), nil)
                    return sqlite3_step(statement)
                }
                guard result == SQLITE_DONE else { BenchSandbox.fail("SQLite: \(String(cString: sqlite3_errmsg(db)))") }
            }

            func close() { sqlite3_close(db) }
        }
    }
}

// MARK: - Prices and limits

/// About 1.5 MB in the shape of models.dev's `api.json`: 60 providers, two of which the app reads.
enum BenchPrices {
    private static let models: [String: [(String, Double, Double)]] = [
        "anthropic": [("claude-opus-5-5", 5, 25), ("claude-sonnet-5-5", 3, 15), ("claude-fable-5-2", 10, 50), ("claude-haiku-5-5", 1, 5), ("claude-opus-4-6", 5, 25)],
        "google": [("gemini-4-neon", 2, 12), ("gemini-4-carbon", 0.5, 3), ("gemini-3.8-flash", 0.3, 2.5)],
    ]

    static let json: String = {
        var r = BenchRandom(424_242)
        func entry(_ id: String, _ input: Double, _ output: Double) -> String {
            let tiers = r.chance(0.3) || id.contains("opus") || id.contains("neon")
                ? #","tiers":[{"input":\#(input * 2),"output":\#(output * 1.5),"cache_read":\#(input / 5),"cache_write":\#(input * 2.5),"tier":{"type":"context","size":200000}}],"context_over_200k":{"input":\#(input * 2),"output":\#(output * 1.5),"cache_read":\#(input / 5),"cache_write":\#(input * 2.5)}"# : ""
            return #""\#(id)":{"id":"\#(id)","name":"\#(id.capitalized)","family":"\#(id.prefix(8))","attachment":true,"reasoning":true,"tool_call":true,"structured_output":true,"temperature":true,"knowledge":"2026-04","release_date":"2026-0\#(r.int(1...9))-12","last_updated":"2026-0\#(r.int(1...9))-20","modalities":{"input":["text","image","pdf"],"output":["text"]},"open_weights":false,"cost":{"input":\#(input),"output":\#(output),"cache_read":\#(input / 10),"cache_write":\#(input * 1.25)\#(tiers)},"limit":{"context":\#(r.pick([128_000, 200_000, 1_000_000])),"output":\#(r.pick([8_192, 64_000]))}}"#
        }
        let providers = ["anthropic", "google"] + (2..<60).map { "provider-\($0)" }
        return "{" + providers.map { provider -> String in
            var list = models[provider]?.map { entry($0.0, $0.1, $0.2) } ?? []
            for i in 0..<r.int(38...54) { list.append(entry("\(provider)-model-\(i)", Double(r.int(1...40)) / 8, Double(r.int(4...200)) / 8)) }
            return #""\#(provider)":{"id":"\#(provider)","env":["\#(provider.uppercased())_API_KEY"],"npm":"@ai-sdk/\#(provider)","name":"\#(provider.capitalized)","doc":"https://example.com/\#(provider)","models":{\#(list.joined(separator: ","))}}"#
        }.joined(separator: ",") + "}"
    }()
}

enum BenchLimitData {
    static let claude = #"""
    {"five_hour":{"utilization":62.0,"resets_at":"RESET5+00:00"},"seven_day":{"utilization":31.0,"resets_at":"RESETW+00:00"},"seven_day_oauth_apps":null,"seven_day_opus":null,"seven_day_sonnet":{"utilization":12.0,"resets_at":"RESETWZ"},"extra_usage":{"is_enabled":true,"monthly_limit":5000,"used_credits":1234.0,"utilization":24.7,"currency":"USD"},"limits":[{"kind":"session","group":"session","percent":62,"severity":"normal","resets_at":"RESET5+00:00","scope":null,"is_active":true},{"kind":"weekly_all","group":"weekly","percent":31,"severity":"normal","resets_at":"RESETW+00:00","scope":null,"is_active":false},{"kind":"weekly_scoped","group":"weekly","percent":44,"severity":"normal","resets_at":"RESETWZ","scope":{"model":{"id":null,"display_name":"Fable"},"surface":null},"is_active":false},{"kind":"weekly_scoped","group":"weekly","percent":12,"severity":"normal","resets_at":"RESETW+00:00","scope":{"model":{"id":"claude-sonnet","display_name":"Sonnet"},"surface":null},"is_active":false}]}
    """#
    static let antigravity = #"""
    {"conversation_id":"","status":"SUCCESS","response":"Usage","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.9,"reset_time":"RESETWZ"},{"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.75,"reset_time":"RESET5Z"}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.5,"reset_time":"RESETWZ"},{"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.8,"reset_time":"RESET5Z"}]}]}}}
    """#
    static let gemini = """
    )]}'
    [{"data":{"viewer":{"id":"viewer","if_can_see_usage_limits":{"rpcs":{"getUsageInfo":{"pools":[{"poolType":"GXU_WEEKLY","percentageUsed":0.04,"gxu":{"windowRefreshesAt":"RESETWZ","limit":"1000","used":"40"}},{"poolType":"GXU_FIVE_HOURLY","percentageUsed":0.08,"gxu":{"windowRefreshesAt":"RESET5Z","limit":"200","used":"16"}},{"poolType":"SOMETHING_NEW","percentageUsed":0.9}]}}}}}},{"hasNext":false}]
    """

    /// Eight in the evening of the day the history ends, so the numbers don't depend on when this runs.
    static var now: Date { Date(timeIntervalSince1970: Double(BenchFixtures.anchor) / 1000 + 20 * 3600) }

    static func filled(_ text: String, now: Date = now) -> Data {
        func stamp(_ seconds: Double) -> String { String(BenchFixtures.timestamp(Int64((now.timeIntervalSince1970 + seconds) * 1000)).dropLast()) }
        return Data(text.replacingOccurrences(of: "RESET5", with: stamp(1.6 * 3600)).replacingOccurrences(of: "RESETW", with: stamp(2.4 * 86_400)).utf8)
    }

    static func cache(now: Date = now) throws -> LimitCache {
        var cache = LimitCache()
        cache.usesGemini = true
        cache.snapshots[.claude] = ClaudeUsageAPI.snapshot(from: try JSONDecoder().decode(ClaudeUsageAPI.UsageResponse.self, from: filled(claude, now: now)), plan: "max", now: now)
        cache.snapshots[.antigravity] = try AntigravityCLI.snapshot(fromUsageReport: filled(antigravity, now: now), now: now)
        cache.snapshots[.gemini] = ProviderSnapshot(provider: .gemini, plan: nil, windows: try GeminiAppAPI.windows(from: filled(gemini, now: now)) ?? [], source: .browser, fetchedAt: now)
        return cache
    }
}

/// Answers the price request from memory, so `prices.json` is written by the app's own code in
/// whatever format it uses, and nothing is ever fetched.
private final class BenchPriceServer: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(BenchPrices.json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// Gives a clean home what the app would have by the time it's used.
enum BenchPrepare {
    /// Fresh prices and limit readings, written by the app's own code.
    static func seed(_ report: BenchReport) async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BenchPriceServer.self]
        let prices = await PricingService(session: URLSession(configuration: config)).refreshIfNeeded()
        guard prices.fetchedAt != nil, prices.price(provider: .claude, model: "claude-opus-5-5") != nil else { BenchSandbox.fail("couldn't write prices.json") }
        do { try BenchLimitData.cache(now: Date()).save() } catch { BenchSandbox.fail("couldn't write limits.json: \(error)") }
        await requireFreshPrices()
    }

    /// An imported database, for the benchmarks that only read one.
    static func database(_ report: BenchReport) async {
        BenchFixtures.restoreLive(BenchOptions.url("fixture"))
        do { report.set("records_count", try await openStore().ingestAll().recordsAdded) } catch { BenchSandbox.fail("couldn't import: \(error)") }
    }

    static func openStore() throws -> UsageStore {
        try UsageStore(path: URL(fileURLWithPath: ProcessInfo.processInfo.environment["HEADROOM_DB"]!))
    }

    /// Anything older than a day would make the dashboard ask models.dev.
    static func requireFreshPrices() async {
        guard let at = await PricingService().current().fetchedAt, Date().timeIntervalSince(at) < 20 * 3600 else {
            BenchSandbox.fail("prices.json isn't fresh, so the app would fetch it")
        }
    }
}

// MARK: - History

/// Exact results in a form that can be compared between versions and between days: dates become days
/// before the fixture's last one, and money is rounded to a millionth of a dollar, below which only
/// the order of the additions shows.
enum BenchCanon {
    private static func number(_ day: String) -> Int {
        let parts = day.split(separator: "-").compactMap { Int32($0) }
        guard parts.count == 3 else { return 0 }
        var t = tm()
        t.tm_year = parts[0] - 1900
        t.tm_mon = parts[1] - 1
        t.tm_mday = parts[2]
        return timegm(&t) / 86_400
    }

    static func offset(_ day: String, today: String) -> Int { number(day) - number(today) }
    static func money(_ value: Double) -> String { String(format: "%.6f", value) }
    private static func counts(_ t: TokenCounts) -> [Int64] { [t.input, t.output, t.cacheWrite, t.cacheWrite1h, t.cacheRead] }

    static func daily(_ rows: [DailyUsage]) -> [[Any]] {
        let today = DayKey.string(for: Date())
        return rows.sorted { ($0.day, $0.provider.rawValue, $0.model) < ($1.day, $1.provider.rawValue, $1.model) }.map { row in
            [offset(row.day, today: today), row.provider.rawValue, row.model, counts(row.tokens),
             row.long.sorted { $0.key < $1.key }.map { [$0.key] + counts($0.value) }]
        }
    }

    static func stats(_ rows: [DailyStat]) -> [[Any]] {
        let today = DayKey.string(for: Date())
        return rows.sorted { ($0.day, $0.provider.rawValue, $0.model, $0.key) < ($1.day, $1.provider.rawValue, $1.model, $1.key) }
            .map { [offset($0.day, today: today), $0.provider.rawValue, $0.model, $0.key, $0.value] }
    }

    private static func activity(_ a: Activity) -> [String: Any] {
        ["cost": money(a.cost), "tokens": money(a.tokens), "agentMillis": Int64((a.agentSeconds * 1000).rounded()), "toolCalls": a.toolCalls,
         "linesAdded": a.linesAdded, "linesRemoved": a.linesRemoved, "hours": a.hours.map(money)]
    }

    static func dashboard(_ data: DashboardData) -> [String: Any] {
        ["range": data.range.rawValue, "hasUnpriced": data.hasUnpriced, "families": data.families.map(\.name), "total": activity(data.total()),
         "byFamily": Dictionary(uniqueKeysWithValues: ModelFamily.allCases.map { ($0.name, activity(data.total($0))) }),
         "days": data.days.map { day in Dictionary(uniqueKeysWithValues: day.models.map { ($0.key.name, activity($0.value)) }) }]
    }

    static func parts(_ parts: [String: [Gauge.Part]]) -> [String: Any] {
        parts.mapValues { $0.map { [$0.family.name, String(format: "%.9f", $0.share)] } }
    }
}

enum BenchHistory {
    private static let repeats = 5

    static func run(_ report: BenchReport) async {
        let fixture = BenchOptions.url("fixture"), path = ProcessInfo.processInfo.environment["HEADROOM_DB"]!
        BenchFixtures.restoreLive(fixture)
        for extra in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + extra) }
        await BenchPrepare.requireFreshPrices()
        // Not the main actor, as in the app's own import. Quicker than its utility priority, so steadier.
        await Task.detached(priority: .userInitiated) {
            do { try await measure(report, fixture: fixture, path: path) } catch { BenchSandbox.fail("history: \(error)") }
        }.value
    }

    /// One whole import as the app's child process does it, at its priority. Read from inside just
    /// before it ends, so wall time includes starting the process.
    static func importOnce(_ report: BenchReport) async {
        BenchFixtures.restoreLive(BenchOptions.url("fixture"))
        for extra in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: ProcessInfo.processInfo.environment["HEADROOM_DB"]! + extra) }
        await Task.detached(priority: .utility) {
            do { _ = try await BenchPrepare.openStore().ingestAll { _ in } } catch { BenchSandbox.fail("import: \(error)") }
        }.value
        let usage = BenchMeter.usage()
        report.set("wall_ms", Double(BenchMeter.nanoseconds(mach_absolute_time()) - usage.start) / 1e6)
        report.set("cpu_ms", Double(usage.cpu) / 1e6)
        report.set("instructions", usage.instructions)
        report.set("peak_phys_footprint_bytes", usage.lifetimePeak)
        report.set("energy_mj", Double(usage.energy) / 1e6)
    }

    private static func measure(_ report: BenchReport, fixture: URL, path: String) async throws {
        BenchMeter.resetPeak()
        let before = BenchMeter.usage(), started = BenchMeter.now()
        let result = try await BenchPrepare.openStore().ingestAll { _ in }
        let wall = BenchMeter.ms(since: started), after = BenchMeter.usage()
        report.set("full_import_ms", wall)
        report.set("full_import_cpu_ms", Double(after.cpu - before.cpu) / 1e6)
        report.set("full_import_instructions", after.instructions - before.instructions)
        report.set("full_import_energy_mj", Double(after.energy - before.energy) / 1e6)
        report.set("full_import_disk_read_bytes", after.diskRead - before.diskRead)
        report.set("full_import_logical_writes_bytes", after.logicalWrites - before.logicalWrites)
        report.set("peak_phys_footprint_bytes", after.intervalPeak)
        report.set("peak_phys_footprint_delta_bytes", Double(after.intervalPeak) - Double(before.footprint))
        report.set("bytes_read_bytes", result.bytesRead)
        report.set("records_added_count", result.recordsAdded)
        report.set("files_scanned_count", result.filesScanned)
        report.set("db_size_bytes", size(of: path))
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: fixture.appendingPathComponent("fixture.json"))) as? [String: Any]
        guard manifest?["scale"] as? Int == BenchOptions.int("scale", 0), manifest?["records"] as? Int == result.recordsAdded else {
            BenchSandbox.fail("imported \(result.recordsAdded) records, but the fixture has \(manifest?["records"] ?? "none")")
        }

        let all = try BenchPrepare.openStore(), daily = BenchCanon.daily(try await all.daily(since: "0000"))
        let stats = BenchCanon.stats(try await all.stats(since: "0000"))
        report.digest("daily", daily)
        report.digest("stats", stats)
        try floor(report, fixture: fixture, results: [daily, stats])

        let quarter = DayKey.daysAgo(89), snapshots = try BenchLimitData.cache().snapshots
        await report.time("query_daily_90d", count: 20) { _ = try await all.daily(since: quarter) }
        await report.time("query_stats_90d", count: 20) { _ = try await all.stats(since: quarter) }
        for range in [DashboardRange.quarter, .month, .week] {
            await report.time("dashboard_load_\(range.rawValue)d", count: 10) {
                guard await DashboardLoader.load(range) != nil else { BenchSandbox.fail("the dashboard is empty") }
            }
            if let data = await DashboardLoader.load(range) { report.digest("dashboard_\(range.rawValue)d", BenchCanon.dashboard(data)) }
        }
        await report.time("parts_estimate", count: 10) { _ = await DashboardLoader.parts(of: snapshots, now: BenchLimitData.now) }
        let parts = await DashboardLoader.parts(of: snapshots, now: BenchLimitData.now)
        guard !parts.isEmpty else { BenchSandbox.fail("no model shares") }
        report.digest("parts", BenchCanon.parts(parts))

        try await increments(report, fixture: fixture)
        let final = try BenchPrepare.openStore()
        report.digest("after_increments", [BenchCanon.daily(try await final.daily(since: "0000")), BenchCanon.stats(try await final.stats(since: "0000"))])
        report.note("anchor", DayKey.string(for: Date()))
    }

    private static func increments(_ report: BenchReport, fixture: URL) async throws {
        var opens: [Double] = [], idle: [Double] = [], idleCPU: [Double] = [], small: [Double] = [], smallCPU: [Double] = []
        func timed(_ walls: inout [Double], _ cpus: inout [Double], expecting: Int) async throws {
            // Opened afresh each time, as every import is its own process.
            let opening = BenchMeter.now(), store = try BenchPrepare.openStore()
            opens.append(BenchMeter.ms(since: opening))
            let before = BenchMeter.usage(), start = BenchMeter.now()
            let result = try await store.ingestAll { _ in }
            walls.append(BenchMeter.ms(since: start))
            cpus.append(Double(BenchMeter.usage().cpu - before.cpu) / 1e6)
            guard result.recordsAdded == expecting else { BenchSandbox.fail("an incremental import added \(result.recordsAdded) records, not \(expecting)") }
        }
        for _ in 0..<repeats { try await timed(&idle, &idleCPU, expecting: 0) }
        let writer = BenchFixtures.Transcripts(scale: 1, anchor: BenchFixtures.anchor)
        for n in 0..<repeats {
            let file = try FileHandle(forWritingTo: BenchFixtures.liveTranscript(fixture))
            try file.seekToEnd()
            try file.write(contentsOf: Data(writer.addition(n)))
            try file.close()
            BenchFixtures.Conversations.append(n, anchor: BenchFixtures.anchor, to: BenchFixtures.liveConversation(fixture))
            // Two replies from Claude and one from Antigravity.
            try await timed(&small, &smallCPU, expecting: 3)
        }
        report.set("store_open_ms", BenchMeter.median(opens))
        report.set("incremental_noop_ms", BenchMeter.median(idle))
        report.set("incremental_noop_cpu_ms", BenchMeter.median(idleCPU))
        report.set("incremental_small_ms", BenchMeter.median(small))
        report.set("incremental_small_cpu_ms", BenchMeter.median(smallCPU))
    }

    /// The database with its log folded in, as it is once nobody has it open.
    private static func size(of path: String) -> Int {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK, sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil) == SQLITE_OK else {
            BenchSandbox.fail("couldn't checkpoint the database")
        }
        sqlite3_close(db)
        return ["", "-wal", "-shm"].reduce(0) { $0 + ((try? FileManager.default.attributesOfItem(atPath: path + $1)[.size] as? Int) ?? 0) }
    }

    /// What the database has to remember, as small as zlib makes it.
    private static func floor(_ report: BenchReport, fixture: URL, results: [Any]) throws {
        let ids = try Data(contentsOf: fixture.appendingPathComponent("ids.txt"))
        let totals = try JSONSerialization.data(withJSONObject: results)
        let small = (try (ids as NSData).compressed(using: .zlib).length, try (totals as NSData).compressed(using: .zlib).length)
        report.set("floor_zlib_ids_bytes", small.0)
        report.set("floor_zlib_totals_bytes", small.1)
        report.set("floor_zlib_bytes", small.0 + small.1)
    }
}

/// How fast this Mac can do the unavoidable part of an import: find the files and look at every byte.
enum BenchFloors {
    static func run(_ report: BenchReport) {
        let fixture = BenchOptions.url("fixture"), root = fixture.appendingPathComponent("claude/projects").path
        let repeats = BenchOptions.int("repeats", 5)
        func time(_ name: String, _ body: () -> (Int, Int)) -> (Int, Int) {
            var walls: [Double] = [], found = (0, 0)
            _ = body()
            for _ in 0..<repeats {
                let start = BenchMeter.now()
                found = body()
                walls.append(BenchMeter.ms(since: start))
            }
            report.set(name + "_ms", BenchMeter.median(walls))
            report.set(name + "_best_ms", walls.min() ?? .nan)
            return found
        }
        let fts = time("floor_fts_walk") { ftsWalk(root) { _ in } }
        let bulk = time("floor_getattrlistbulk_walk") { bulkWalk(root) }
        guard fts == bulk else { BenchSandbox.fail("the walks disagree: \(fts) and \(bulk)") }
        var paths: [String] = []
        _ = ftsWalk(root) { paths.append($0) }
        let read = time("floor_read_memchr") { readAll(paths) }
        report.set("floor_files_count", fts.0)
        report.set("floor_read_bytes", read.1)
        report.set("floor_lines_count", read.0)
    }

    private static func ftsWalk(_ root: String, _ visit: (String) -> Void) -> (Int, Int) {
        let path = strdup(root)
        defer { free(path) }
        var arguments: [UnsafeMutablePointer<CChar>?] = [path, nil], files = 0, bytes = 0
        guard let tree = fts_open(&arguments, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return (0, 0) }
        defer { fts_close(tree) }
        while let entry = fts_read(tree) {
            guard Int32(entry.pointee.fts_info) == FTS_F, let status = entry.pointee.fts_statp else { continue }
            files += 1
            bytes += Int(status.pointee.st_size)
            visit(String(cString: entry.pointee.fts_path))
        }
        return (files, bytes)
    }

    private static func bulkWalk(_ root: String) -> (Int, Int) {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 256 * 1024, alignment: 8)
        defer { buffer.deallocate() }
        var wanted = attrlist()
        wanted.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        wanted.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(bitPattern: ATTR_CMN_NAME) | attrgroup_t(bitPattern: ATTR_CMN_OBJTYPE)
            | attrgroup_t(bitPattern: ATTR_CMN_MODTIME) | attrgroup_t(bitPattern: ATTR_CMN_FILEID)
        wanted.fileattr = attrgroup_t(bitPattern: ATTR_FILE_DATALENGTH)
        var files = 0, bytes = 0, pending: [Int32] = [open(root, O_RDONLY | O_DIRECTORY)]
        while let folder = pending.popLast() {
            guard folder >= 0 else { continue }
            while true {
                let count = getattrlistbulk(folder, &wanted, buffer, 256 * 1024, 0)
                guard count > 0 else { break }
                var entry = UnsafeRawPointer(buffer)
                for _ in 0..<count {
                    let length = Int(entry.loadUnaligned(as: UInt32.self))
                    // Length, then which attributes came back, then each in the order of its bit.
                    let name = entry + 4 + MemoryLayout<attribute_set_t>.size
                    let type = name + MemoryLayout<attrreference_t>.size
                    if type.loadUnaligned(as: fsobj_type_t.self) == VDIR.rawValue {
                        let text = (name + Int(name.loadUnaligned(as: attrreference_t.self).attr_dataoffset)).assumingMemoryBound(to: CChar.self)
                        pending.append(openat(folder, text, O_RDONLY | O_DIRECTORY))
                    } else {
                        files += 1
                        bytes += Int((type + 4 + MemoryLayout<timespec>.size + 8).loadUnaligned(as: off_t.self))
                    }
                    entry += length
                }
            }
            close(folder)
        }
        return (files, bytes)
    }

    private static func readAll(_ paths: [String]) -> (Int, Int) {
        let size = 1 << 20, buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        defer { buffer.deallocate() }
        var lines = 0, bytes = 0
        for path in paths {
            let fd = open(path, O_RDONLY)
            guard fd >= 0 else { continue }
            while case let n = read(fd, buffer, size), n > 0 {
                bytes += n
                var at = 0
                while at < n, let found = memchr(buffer + at, 0x0A, n - at) {
                    lines += 1
                    at = buffer.distance(to: found) + 1
                }
            }
            close(fd)
        }
        return (lines, bytes)
    }
}

// MARK: - Reading limits

/// Our side of reading limits: everything but the waiting. Nothing here asks a server.
enum BenchLimits {
    static func run(_ report: BenchReport) async {
        let count = BenchOptions.int("iterations", 100)
        let claude = BenchLimitData.filled(BenchLimitData.claude), antigravity = BenchLimitData.filled(BenchLimitData.antigravity)
        let gemini = BenchLimitData.filled(BenchLimitData.gemini), now = BenchLimitData.now, models = Data(BenchPrices.json.utf8)
        var results: [String: Any] = [:]
        report.set("models_dev_json_bytes", models.count)

        await report.timeEach("claude_usage", count: count) {
            let usage = try ClaudeUsageAPI.decodeUsage(claude)
            results["claude"] = describe(ClaudeUsageAPI.snapshot(from: usage, plan: nil, now: now).windows, now: now)
        }
        await report.timeEach("antigravity_report", count: count) {
            results["antigravity"] = describe(try AntigravityCLI.snapshot(fromUsageReport: antigravity, now: now).windows, now: now)
        }
        await report.timeEach("gemini_request_windows", count: count) {
            let request = GeminiAppAPI.request(cookieHeader: "__Secure-1PSID=made-up", account: 1)
            results["gemini"] = [request.url?.query ?? "", describe(try GeminiAppAPI.windows(from: gemini) ?? [], now: now)] as [Any]
        }
        await report.timeEach("price_table_parse", count: count) {
            let table = try PriceTable.parse(models, fetchedAt: now)
            results["prices"] = [table.prices[.claude]?.count ?? 0, table.prices[.antigravity]?.count ?? 0,
                                 BenchCanon.money(table.price(provider: .claude, model: "claude-opus-5-5")?.tiers?.first?.price.input ?? -1)] as [Any]
        }
        do {
            let cache = try BenchLimitData.cache()
            await report.timeEach("limit_cache_round_trip", count: count) {
                let read = try JSONDecoder().decode(LimitCache.self, from: JSONEncoder().encode(cache))
                results["gauges"] = read.gauges(now: now).map { gauge in
                    [gauge.id, gauge.limits.map { [$0.id, BenchCanon.money($0.used ?? -1), BenchCanon.money($0.pace ?? -1), $0.runsOutAt == nil] as [Any] }] as [Any]
                }
            }
            await BenchPrepare.requireFreshPrices()
            await report.time("parts_1x", count: min(count, 20), peak: true) { results["parts"] = BenchCanon.parts(await DashboardLoader.parts(of: cache.snapshots, now: now)) }
        } catch { BenchSandbox.fail("limits: \(error)") }
        await cookies(report, count: count, &results)
        report.digest("limits", results)
    }

    private static func describe(_ windows: [LimitWindow], now: Date) -> [[Any]] {
        windows.map { [$0.id, $0.title, BenchCanon.money($0.usedPercent), BenchCanon.money($0.resetsAt?.timeIntervalSince(now) ?? -1), $0.isModelSpecific] }
    }

    /// A browser that doesn't exist, with a made-up key put in the cache first. The Keychain is only
    /// asked for keys the cache doesn't have, so it never is.
    private static func cookies(_ report: BenchReport, count: Int, _ results: inout [String: Any]) async {
        let browser = BrowserCookies.Browser(name: "Headroom Bench", root: "none", keychainService: "Headroom Bench Made-up", keychainAccount: "nobody")
        guard let key = BrowserCookies.key(for: browser, readPassword: { _, _ in Data("made-up password".utf8) }) else { BenchSandbox.fail("no made-up key") }
        let db = FileManager.default.temporaryDirectory.appendingPathComponent("Cookies")
        try? FileManager.default.removeItem(at: db)
        var handle: OpaquePointer?
        guard sqlite3_open(db.path, &handle) == SQLITE_OK else { BenchSandbox.fail("couldn't make the cookie database") }
        var sql = "CREATE TABLE meta (key TEXT, value TEXT); INSERT INTO meta VALUES ('version', '24'); CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, encrypted_value BLOB, expires_utc INTEGER);"
        var r = BenchRandom(50)
        for i in 0..<50 {
            let host = i % 2 == 0 ? ".google.com" : "google.com"
            let plain = Data(SHA256.hash(data: Data(host.utf8))) + Data((0..<r.int(1...6)).map { _ in r.id("v") }.joined().utf8)
            let hex = encrypt(plain, key: key).map { String(format: "%02X", $0) }.joined()
            sql += "INSERT INTO cookies VALUES ('\(host)', 'COOKIE_\(i)', '', X'\(hex)', 0);"
        }
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { BenchSandbox.fail("couldn't fill the cookie database") }
        sqlite3_close(handle)
        var found: [String: String] = [:]
        await report.timeEach("browser_cookies", count: count) {
            guard let rows = BrowserCookies.readRows(db: db, domain: "google.com", firefox: false), rows.count == 50,
                  let cookies = BrowserCookies.decrypt(rows, browser: browser, db: db), cookies.count == 50
            else { BenchSandbox.fail("the made-up cookies didn't decrypt") }
            found = cookies
        }
        results["cookies"] = found
        await report.timeEach("safe_storage_key", count: count) {
            _ = SafeStorage.key(service: "Headroom Bench Made-up", account: "nobody", readPassword: { _, _ in Data("made-up password".utf8) }, cache: SafeStorage.Cache())
        }
    }

    private static func encrypt(_ data: Data, key: Data) -> Data {
        var out = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128), length = 0
        let capacity = out.count, iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding), [UInt8](key), key.count, iv, [UInt8](data), data.count, &out, capacity, &length)
        guard status == kCCSuccess else { BenchSandbox.fail("couldn't encrypt") }
        return Data("v10".utf8) + Data(out.prefix(length))
    }
}

// MARK: - Launching and idling

/// Starts the real app, as shipped, watches it from outside, and stops it by its process id.
enum BenchProbe {
    @MainActor
    static func run(_ report: BenchReport) {
        let executable = BenchOptions.url("app").appendingPathComponent("Contents/MacOS/Headroom").path
        let idle = BenchOptions.int("idle", 0)
        // Wait past the 2.2s launch greeting + 180ms close so idle measurements see only settled idle.
        let settleMs = BenchOptions.int("settle-ms", 3500)
        // Made-up data, and it must never move the pointer, even if the pointer already rests on the notch.
        var words = [executable, "--demo", "-movesPointer", "<false/>"]
        if let texture = BenchOptions.string("texture") { words += ["-texture", texture] }
        var arguments = words.map { strdup($0) } + [nil], pid: pid_t = 0
        defer { arguments.forEach { free($0) } }
        let started = BenchMeter.now()
        guard posix_spawn(&pid, executable, nil, nil, &arguments, environ) == 0 else { BenchSandbox.fail("couldn't start the app") }
        // For `Scripts/bench`, in case this process doesn't live to stop it.
        if let file = BenchOptions.string("pid-file") { try? Data("\(pid)".utf8).write(to: URL(fileURLWithPath: file)) }
        func stop() {
            kill(pid, SIGKILL)
            var status: Int32 = 0
            waitpid(pid, &status, 0)
        }
        func fail(_ message: String) -> Never { stop(); BenchSandbox.fail(message) }

        var visible: Double?, work: [(ms: Double, cpu: UInt64)] = []
        var midFootprint: UInt64 = 0, midPeak: UInt64 = 0
        while BenchMeter.ms(since: started) < Double(settleMs) {
            guard let usage = BenchMeter.reading(pid) else { fail("the app quit") }
            let elapsed = BenchMeter.ms(since: started)
            work.append((elapsed, usage.cpu))
            if midFootprint == 0, elapsed >= 1200 {
                midFootprint = usage.footprint
                midPeak = usage.lifetimePeak
            }
            if visible == nil, elapsed > 20, hasWindow(pid) { visible = BenchMeter.ms(since: started) }
            usleep(visible == nil ? 300 : 2000)
        }
        guard let visible, let usage = BenchMeter.reading(pid) else { fail("the app never showed its window") }
        // Window memory differs a little with the display off. Both builds in a comparison take turns, so it evens out.
        report.note("display_on", BenchApp.isDisplayOn)
        report.set("window_visible_ms", visible)
        // A little housekeeping follows about a second later. By then launching is long done.
        report.set("settled_ms", work.first { Double($0.cpu) >= Double(usage.cpu) * 0.95 }?.ms ?? .nan)
        report.set("cpu_ms", Double(usage.cpu) / 1e6)
        report.set("cpu_user_ms", Double(usage.user) / 1e6)
        report.set("cpu_system_ms", Double(usage.system) / 1e6)
        report.set("instructions", usage.instructions)
        report.set("diskio_read_bytes", usage.diskRead)
        report.set("greeting_open_phys_footprint_bytes", midFootprint)
        report.set("greeting_open_peak_phys_footprint_bytes", midPeak)
        report.set("phys_footprint_bytes", usage.footprint)
        report.set("peak_phys_footprint_bytes", usage.lifetimePeak)

        if idle > 0 {
            guard let before = BenchMeter.reading(pid) else { fail("the app quit") }
            sleep(UInt32(idle))
            guard let after = BenchMeter.reading(pid) else { fail("the app quit") }
            report.set("idle_seconds_count", idle)
            report.set("idle_cpu_user_ms", Double(after.user - before.user) / 1e6)
            report.set("idle_cpu_system_ms", Double(after.system - before.system) / 1e6)
            report.set("idle_pkg_wakeups_count", after.idleWakeups - before.idleWakeups)
            report.set("idle_interrupt_wakeups_count", after.interruptWakeups - before.interruptWakeups)
            report.set("idle_logical_writes_bytes", after.logicalWrites - before.logicalWrites)
            report.set("idle_phys_footprint_bytes", after.footprint)
        }
        stop()
    }

    /// Asks only who owns the windows on screen, not what is in them or what they're called.
    private static func hasWindow(_ pid: pid_t) -> Bool {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains { ($0[kCGWindowOwnerPID as String] as? pid_t) == pid }
    }
}

/// The real app delegate, timed from inside: from the kernel starting the process to the notch window.
@MainActor
enum BenchLaunch {
    private static var entered: UInt64 = 0

    private static func sinceStart(_ time: UInt64, _ usage: BenchMeter.Usage) -> Double { Double(BenchMeter.nanoseconds(time) - usage.start) / 1e6 }

    static func arm() {
        entered = mach_absolute_time()
        guard CommandLine.arguments.contains("--demo"), (Paths.home.path + "/").hasPrefix(BenchOptions.url("root").path + "/") else {
            BenchSandbox.fail("launch needs --demo and a sandboxed home")
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: nil) { _ in
            let finished = mach_absolute_time()
            MainActor.assumeIsolated {
                waitForPanel { shown in
                    let usage = BenchMeter.usage(), report = BenchReport(command: "launch")
                    report.set("inside_main_ms", sinceStart(entered, usage))
                    report.set("inside_did_finish_launching_ms", sinceStart(finished, usage))
                    report.set("inside_panel_ordered_front_ms", sinceStart(shown, usage))
                    report.set("inside_cpu_ms", Double(usage.cpu) / 1e6)
                    report.finish()
                }
            }
        }
    }

    private static func waitForPanel(_ done: @escaping @MainActor (UInt64) -> Void) {
        DispatchQueue.main.async {
            if NSApp.windows.contains(where: { $0 is NSPanel && $0.isVisible }) { done(mach_absolute_time()) } else { waitForPanel(done) }
        }
    }
}

// MARK: - Views

/// Runs a benchmark inside a running app, so display links, animations and the main queue all work
/// as they do for people. It's never activated, and its windows let every click through.
@MainActor
enum BenchApp {
    private final class Delegate: NSObject, NSApplicationDelegate {
        let body: () async -> Void
        init(_ body: @escaping () async -> Void) { self.body = body }
        func applicationDidFinishLaunching(_ notification: Notification) {
            NSApp.appearance = NSAppearance(named: .darkAqua)
            Task { await body() }
        }
    }

    private static var delegate: Delegate?
    private static var sawEverything = true

    static func run(_ report: BenchReport, _ body: @escaping @MainActor (BenchReport) async -> Void) {
        let app = NSApplication.shared
        delegate = Delegate {
            await body(report)
            report.finish()
        }
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    static func wait(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

    static func flush(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }

    /// The bottom left of the main screen, away from the notch.
    static var corner: CGPoint {
        let frame = NSScreen.screens.first?.visibleFrame ?? .zero
        return CGPoint(x: frame.minX + 8, y: frame.minY + 8)
    }

    static var isDisplayOn: Bool { CGDisplayIsAsleep(CGMainDisplayID()) == 0 && !isLocked }
    static var isLocked: Bool { (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false }

    /// A window nobody can see gets no frames, and its numbers would mean nothing.
    /// Asked more than once, as the display can fall asleep halfway.
    static func noteVisibility(_ report: BenchReport, _ window: NSWindow) {
        sawEverything = sawEverything && window.occlusionState.contains(.visible) && isDisplayOn
        report.note("window_visible", sawEverything)
        report.note("display_hz", window.screen?.maximumFramesPerSecond ?? 0)
    }
}

/// Counts frames on the main thread, so a frame the main thread was too busy for shows up as a gap.
@MainActor
final class BenchFrames: NSObject {
    private var link: CADisplayLink?
    private var observers: [CFRunLoopObserver] = []
    private var woke: UInt64 = 0
    /// When the main thread got to each frame, and when the display refreshed for it.
    private(set) var ticks: [(at: UInt64, refresh: UInt64)] = []
    /// Each turn of the run loop, from waking to sleeping again.
    private(set) var turns: [(start: UInt64, ms: Double)] = []

    func start(in view: NSView) {
        ticks.reserveCapacity(4096)
        turns.reserveCapacity(4096)
        let link = view.displayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        self.link = link
        woke = BenchMeter.now()
        observe(.afterWaiting, order: .min) { $0.woke = BenchMeter.now() }
        observe(.beforeWaiting, order: .max) { $0.turns.append(($0.woke, BenchMeter.ms(since: $0.woke))) }
    }

    private func observe(_ activity: CFRunLoopActivity, order: CFIndex, _ body: @escaping @MainActor (BenchFrames) -> Void) {
        let observer = CFRunLoopObserverCreateWithHandler(nil, activity.rawValue, true, order) { [weak self] _, _ in
            MainActor.assumeIsolated { if let self { body(self) } }
        }
        guard let observer else { return }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        observers.append(observer)
    }

    func stop() {
        link?.invalidate()
        for observer in observers { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
    }

    @objc private func tick(_ link: CADisplayLink) { ticks.append((BenchMeter.now(), UInt64(link.timestamp * 1e9))) }

    /// The display's first refresh after `time`, the earliest that what was drawn by then could show.
    /// nil if none came, as when the display is asleep.
    func next(after time: UInt64, within ms: Int) async -> UInt64? {
        let start = BenchMeter.now()
        while BenchMeter.ms(since: start) < Double(ms) {
            if let tick = ticks.first(where: { $0.refresh > time }) { return tick.refresh }
            await BenchApp.wait(1)
        }
        return nil
    }

    func gaps(from start: UInt64, to end: UInt64) -> [Double] {
        let inside = ticks.map(\.at).filter { $0 >= start && $0 <= end }
        return zip(inside.dropFirst(), inside).map { Double($0 - $1) / 1e6 }
    }

    func work(from start: UInt64, to end: UInt64) -> [Double] {
        // Turns that only counted a frame aren't work.
        turns.filter { $0.start >= start && $0.start <= end && $0.ms > 0.1 }.map(\.ms)
    }
}

extension BenchReport {
    /// Draws one whole picture without a window, as `--snapshot` does. The only drawing number that
    /// holds while the display is asleep or locked.
    @MainActor
    func drawOffscreen(_ view: some View, name: String = "offscreen_draw", count: Int) async {
        await timeEach(name, count: count) {
            let renderer = ImageRenderer(content: view.environment(\.isSnapshot, true).environment(\.colorScheme, .dark))
            renderer.scale = 2
            guard renderer.cgImage != nil else { BenchSandbox.fail("couldn't draw off screen") }
        }
    }
}

/// Collects one value per repeat and reports medians.
final class BenchSamples {
    private var values: [String: [Double]] = [:]
    func add(_ name: String, _ value: Double) { if value.isFinite { values[name, default: []].append(value) } }
    func report(to report: BenchReport, prefix: String = "") { for (name, list) in values { report.set(prefix + name, BenchMeter.median(list)) } }
}

/// The glance, opened as `NotchController` does it: its panel and sensor are private, so this is a
/// copy of both, away from the notch and without the pointer.
@MainActor
enum BenchGlance {
    private static let dwell = 70.0
    /// The opening animation is 200 ms; this leaves room for a late one to finish.
    private static let settle = 350

    final class Panel: NSPanel {
        let sensor = NSView()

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
            ignoresMouseEvents = true
            contentView = sensor
            sensor.wantsLayer = true
            sensor.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.01).cgColor
        }

        override var canBecomeKey: Bool { false }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    private static let notch = NSScreen.screens.first(where: \.hasNotch)?.notchSize ?? CGSize(width: 185, height: 32)
    private static var openSize: CGSize { CGSize(width: GlanceView.size.width + 2 * GlanceShell.flare, height: GlanceView.size.height + notch.height) }

    private static func place(_ panel: Panel, _ size: CGSize, display: Bool) {
        let corner = BenchApp.corner
        panel.setFrame(CGRect(x: corner.x + (openSize.width - size.width) / 2, y: corner.y + openSize.height - size.height, width: size.width, height: size.height), display: display)
    }

    static func makePanel() -> Panel {
        let panel = Panel()
        place(panel, notch, display: true)
        panel.orderFrontRegardless()
        return panel
    }

    static func show(_ model: UsageModel, _ state: GlanceState, in panel: Panel) {
        state.notch = notch
        state.content = GlanceView.size
        place(panel, openSize, display: false)
        let host = NSHostingView(rootView: GlanceShell(model: model, state: state))
        host.frame = panel.sensor.bounds
        host.autoresizingMask = [.width, .height]
        panel.sensor.addSubview(host)
    }

    static func hide(_ state: GlanceState, in panel: Panel) async {
        state.isOpen = false
        await BenchApp.wait(180)
        panel.sensor.subviews.forEach { $0.removeFromSuperview() }
        place(panel, notch, display: true)
    }

    static func run(_ report: BenchReport) async {
        let layout = BenchOptions.string("layout").flatMap(GlanceLayout.init) ?? .meters
        Preferences.shared.layout = layout
        let model = UsageModel(showing: Snapshot.sampleGauges(Date())), panel = makePanel(), frames = BenchFrames()
        let state = GlanceState(), warm = BenchSamples(), cold = BenchSamples()
        await BenchApp.wait(400)
        frames.start(in: panel.sensor)
        await BenchApp.wait(100)
        var framesSeen = 0
        for i in 0...BenchOptions.int("iterations", 8) {
            // The first in a process also loads SwiftUI and draws the backdrop. Only once per launch, so it's kept apart.
            framesSeen += await open(model, state, panel, frames, into: i == 0 ? cold : warm)
            BenchApp.noteVisibility(report, panel)
            await hide(state, in: panel)
            await BenchApp.wait(120)
        }
        frames.stop()
        if framesSeen == 0 { report.note("window_visible", false) }
        let still = GlanceState()
        still.notch = notch
        still.content = GlanceView.size
        still.isOpen = true
        Preferences.shared.texture = .solid
        await report.drawOffscreen(GlanceShell(model: model, state: still).frame(width: openSize.width, height: openSize.height), name: "offscreen_draw", count: 30)
        Preferences.shared.texture = .dither
        await report.drawOffscreen(GlanceShell(model: model, state: still).frame(width: openSize.width, height: openSize.height), name: "offscreen_draw_dither", count: 30)
        Preferences.shared.texture = .solid
        cold.report(to: report, prefix: "cold_")
        warm.report(to: report)
        report.set("dwell_ms", dwell)
    }

    private static func open(_ model: UsageModel, _ state: GlanceState, _ panel: Panel, _ frames: BenchFrames, into samples: BenchSamples) async -> Int {
        let usage = BenchMeter.usage(), cpu = BenchMeter.threadCPU(), start = BenchMeter.now()
        show(model, state, in: panel)
        BenchApp.flush(panel)
        let drawn = BenchMeter.now()
        DispatchQueue.main.async { state.isOpen = true }
        // Asked again before anything else on the main thread, so it times the first turn that draws.
        let shown = await frames.next(after: drawn, within: 200)
        await BenchApp.wait(max(settle - Int(BenchMeter.ms(since: start)), 1))
        let end = start + UInt64(settle) * 1_000_000
        let busy = BenchMeter.threadCPU() - cpu, after = BenchMeter.usage()

        samples.add("create_layout_draw_ms", Double(drawn - start) / 1e6)
        samples.add("main_cpu_ms", busy)
        samples.add("process_cpu_ms", Double(after.cpu - usage.cpu) / 1e6)
        samples.add("instructions", Double(after.instructions - usage.instructions))
        let work = frames.work(from: drawn, to: end)
        samples.add("frame_work_total_ms", work.reduce(0, +))
        samples.add("frame_work_p50_ms", BenchMeter.percentile(work, 0.5))
        samples.add("frame_work_p95_ms", BenchMeter.percentile(work, 0.95))
        samples.add("frame_work_max_ms", work.max() ?? .nan)
        guard let shown else { return 0 }
        let first = Double(shown - start) / 1e6
        samples.add("first_frame_ms", first)
        samples.add("perceived_first_frame_ms", first + dwell)
        let gaps = frames.gaps(from: drawn, to: end), refresh = 1000 / Double(panel.screen?.maximumFramesPerSecond ?? 60)
        samples.add("frames_count", Double(gaps.count))
        samples.add("frame_p50_ms", BenchMeter.percentile(gaps, 0.5))
        samples.add("frame_p95_ms", BenchMeter.percentile(gaps, 0.95))
        samples.add("frame_max_ms", gaps.max() ?? .nan)
        samples.add("frames_over_8_33ms_count", Double(gaps.filter { $0 > 1000 / 120 }.count))
        samples.add("frames_over_16_67ms_count", Double(gaps.filter { $0 > 1000 / 60 }.count))
        // At exactly the refresh rate half of all gaps are a hair over. These are the ones that lost a frame.
        samples.add("frames_missed_count", Double(gaps.filter { $0 > refresh * 1.5 }.count))
        return gaps.count
    }
}

@MainActor
enum BenchDashboard {
    @Observable final class Pointer {
        var day: Int?
        var cell: HeatGrid.Cell?
    }

    /// The chart exactly as `DashboardView` sets it up, with the pointed day held outside.
    private struct Chart: View {
        var data: DashboardData
        @Bindable var pointer: Pointer
        var body: some View {
            let measure = Preferences.shared.measure, last = data.days.count - 1
            BarChart(
                values: data.days.map { $0.models.mapValues(measure.of) }, measure: measure,
                labels: Dictionary(uniqueKeysWithValues: stride(from: last, through: 0, by: -7).map {
                    ($0, $0 == last ? "Today" : data.days[$0].date.formatted(.dateTime.month(.abbreviated).day()))
                }),
                name: { data.days[$0].date.formatted(.dateTime.month(.abbreviated).day()) }, pointed: $pointer.day, open: { _ in })
                .frame(width: 536, height: 252).padding(20).background(.black)
        }
    }

    private struct Heat: View {
        var data: DashboardData
        @Bindable var pointer: Pointer
        var body: some View { HeatGrid(days: data.days, only: nil, pointed: $pointer.cell).frame(width: 536, height: 196).padding(20).background(.black) }
    }

    /// As `AppDelegate` makes it, but never key, and in a corner.
    static func window(_ view: some View) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.styleMask = [.titled, .closable, .fullSizeContentView, .miniaturizable]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = .black
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.ignoresMouseEvents = true
        window.setFrameOrigin(BenchApp.corner)
        return window
    }

    /// Waits for a range to load. SwiftUI may draw it before this returns, so it also says when the
    /// data arrived.
    private static func arrival(_ model: UsageModel, _ range: DashboardRange) async -> UInt64 {
        var arrived = BenchMeter.now()
        while model.dashboard?.range != range {
            arrived = await withCheckedContinuation { (next: CheckedContinuation<UInt64, Never>) in
                withObservationTracking { _ = model.dashboard } onChange: {
                    let now = BenchMeter.now()
                    DispatchQueue.main.async { next.resume(returning: now) }
                }
            }
        }
        return arrived
    }

    static func loaded(_ model: UsageModel, _ range: DashboardRange) async -> DashboardData {
        _ = await arrival(model, range)
        return model.dashboard!
    }

    /// Opens the real `DashboardRoot` on the real model. Changing the range is the model's one way to
    /// load without also starting an import, so a closed model is parked on a week first.
    static func open(_ model: UsageModel, _ range: DashboardRange) async -> NSWindow {
        let window = window(DashboardRoot(model: model, openSettings: {}))
        model.isDashboardOpen = true
        model.range = range
        window.orderFrontRegardless()
        return window
    }

    static func close(_ window: NSWindow, _ model: UsageModel) async {
        window.contentViewController = nil
        window.close()
        model.isDashboardOpen = false
        model.range = .week
        await BenchApp.wait(300)
    }

    static func run(_ report: BenchReport) async {
        await BenchPrepare.requireFreshPrices()
        let toggles = BenchOptions.int("toggles", 20), opens = BenchOptions.int("opens", 3), rounds = BenchOptions.int("rounds", 3)
        let model = UsageModel(isDemo: false), warm = BenchSamples(), cold = BenchSamples()
        model.range = .week
        await BenchApp.wait(400)
        // Frames are counted by a window of their own, as a closing one takes its display link with it.
        let panel = BenchGlance.makePanel(), frames = BenchFrames()
        frames.start(in: panel.sensor)

        var window: NSWindow!
        for i in 0..<opens {
            if i > 0 { await close(window, model) }
            let samples = i == 0 ? cold : warm
            let usage = BenchMeter.usage(), cpu = BenchMeter.threadCPU(), start = BenchMeter.now()
            window = await open(model, .month)
            BenchApp.flush(window)
            let shell = BenchMeter.now()
            let data = await arrival(model, .month)
            BenchApp.flush(window)
            let drawn = BenchMeter.now(), drawnCPU = BenchMeter.threadCPU() - cpu
            let shown = await frames.next(after: drawn, within: 200)
            samples.add("open_window_ms", Double(shell - start) / 1e6)
            samples.add("open_data_arrived_ms", Double(data - start) / 1e6)
            samples.add("open_render_ms", Double(drawn - data) / 1e6)
            samples.add("open_total_ms", Double(drawn - start) / 1e6)
            samples.add("open_main_cpu_ms", drawnCPU)
            if let shown { samples.add("open_first_frame_ms", Double(shown - start) / 1e6) }
            await BenchApp.wait(600)
            samples.add("open_settled_main_cpu_ms", BenchMeter.threadCPU() - cpu)
            samples.add("open_settled_instructions", Double(BenchMeter.usage().instructions - usage.instructions))
        }
        BenchApp.noteVisibility(report, window)
        cold.report(to: report, prefix: "cold_")
        warm.report(to: report)

        for range in [DashboardRange.month, .quarter, .week] {
            if model.range != range { model.range = range }
            report.digest("dashboard_\(range.rawValue)d", BenchCanon.dashboard(await loaded(model, range)))
            await BenchApp.wait(300)
        }
        model.range = .month
        let data = await loaded(model, .month)
        await BenchApp.wait(400)
        await ranges(report, model, window, rounds: rounds)
        await step(report, "measure_toggle", window, count: toggles, pause: 230) { Preferences.shared.measure = $0 % 2 == 0 ? .tokens : .cost }
        Preferences.shared.measure = .cost
        BenchApp.noteVisibility(report, window)
        await close(window, model)
        await hover(report, data)
        frames.stop()
        Preferences.shared.texture = .solid
        await report.drawOffscreen(DashboardView(data: data, range: .constant(.month)), name: "offscreen_draw", count: 20)
        Preferences.shared.texture = .dither
        await report.drawOffscreen(DashboardView(data: data, range: .constant(.month)), name: "offscreen_draw_dither", count: 20)
        Preferences.shared.texture = .solid
        var heatStep = 0
        await report.timeEach("offscreen_heat_hover", count: 24) {
            let h = heatStep % 24; heatStep += 1
            let v = HeatGrid(days: data.days, only: nil, pointed: .constant(.init(day: 2, hour: h)))
                .frame(width: 536, height: 196).padding(20).background(.black)
                .environment(\.isSnapshot, true).environment(\.colorScheme, .dark)
            let renderer = ImageRenderer(content: v)
            renderer.scale = 2
            guard renderer.cgImage != nil else { BenchSandbox.fail("couldn't draw heat off screen") }
        }
        var barStep = 0
        await report.timeEach("offscreen_bar_hover", count: 30) {
            let d = barStep % data.days.count; barStep += 1
            let last = data.days.count - 1
            let v = BarChart(
                values: data.days.map { $0.models.mapValues(Measure.cost.of) }, measure: .cost,
                labels: Dictionary(uniqueKeysWithValues: stride(from: last, through: 0, by: -7).map {
                    ($0, $0 == last ? "Today" : data.days[$0].date.formatted(.dateTime.month(.abbreviated).day()))
                }),
                name: { data.days[$0].date.formatted(.dateTime.month(.abbreviated).day()) }, pointed: .constant(d), open: { _ in })
                .frame(width: 536, height: 252).padding(20).background(.black)
                .environment(\.isSnapshot, true).environment(\.colorScheme, .dark)
            let renderer = ImageRenderer(content: v)
            renderer.scale = 2
            guard renderer.cgImage != nil else { BenchSandbox.fail("couldn't draw bar off screen") }
        }
    }

    private static func ranges(_ report: BenchReport, _ model: UsageModel, _ window: NSWindow, rounds: Int) async {
        let samples = BenchSamples()
        for _ in 0..<rounds {
            for range in [DashboardRange.quarter, .week, .month] {
                let cpu = BenchMeter.threadCPU(), start = BenchMeter.now()
                model.range = range
                let data = await arrival(model, range)
                BenchApp.flush(window)
                let drawn = BenchMeter.now()
                await BenchApp.wait(450)
                for name in ["range_switch", "range_switch_to_\(range.rawValue)d"] {
                    samples.add(name + "_ms", Double(drawn - start) / 1e6)
                    samples.add(name + "_load_ms", Double(data - start) / 1e6)
                    samples.add(name + "_render_ms", Double(drawn - data) / 1e6)
                    samples.add(name + "_settled_main_cpu_ms", BenchMeter.threadCPU() - cpu)
                }
            }
        }
        samples.report(to: report)
    }

    /// Changes one thing `count` times. Each is timed to the end of its layout and drawing; the CPU
    /// time also has the animation that follows.
    private static func step(_ report: BenchReport, _ name: String, _ window: NSWindow, count: Int, pause: Int, _ change: (Int) -> Void) async {
        var walls: [Double] = []
        let usage = BenchMeter.usage(), cpu = BenchMeter.threadCPU()
        for i in 0..<count {
            let start = BenchMeter.now()
            change(i)
            BenchApp.flush(window)
            walls.append(BenchMeter.ms(since: start))
            await BenchApp.wait(pause)
        }
        report.set(name + "_median_ms", BenchMeter.median(walls))
        report.set(name + "_max_ms", walls.max() ?? .nan)
        report.set(name + "_total_ms", walls.reduce(0, +))
        report.set(name + "_main_cpu_ms", BenchMeter.threadCPU() - cpu)
        report.set(name + "_instructions", BenchMeter.usage().instructions - usage.instructions)
    }

    private static func hover(_ report: BenchReport, _ data: DashboardData) async {
        let pointer = Pointer()
        let chart = window(Chart(data: data, pointer: pointer))
        chart.orderFrontRegardless()
        await BenchApp.wait(600)
        // About as fast as a pointer crosses the chart in half a second.
        await step(report, "hover_bars", chart, count: 30, pause: 16) { pointer.day = $0 }
        pointer.day = 3
        BenchApp.flush(chart)
        await BenchApp.wait(300)
        let third = pixels(chart)
        pointer.day = 20
        BenchApp.flush(chart)
        await BenchApp.wait(300)
        report.note("hover_changes_pixels", third != pixels(chart))
        chart.contentViewController = nil
        chart.close()

        let heat = window(Heat(data: data, pointer: pointer))
        heat.orderFrontRegardless()
        await BenchApp.wait(400)
        await step(report, "hover_heat", heat, count: 24, pause: 16) { pointer.cell = .init(day: 2, hour: $0) }
        heat.contentViewController = nil
        heat.close()

        // The pointed day is private state that only its first value can reach from outside, so each
        // step here builds the page again. An upper bound on a hover, not a hover.
        let host = NSHostingController(rootView: AnyView(EmptyView()))
        let page = window(EmptyView())
        page.contentViewController = host
        page.orderFrontRegardless()
        await step(report, "pointed_day_rebuild", page, count: 30, pause: 16) { day in
            host.rootView = AnyView(DashboardView(data: data, range: .constant(.month), pointedDay: day).id(day))
        }
        BenchApp.noteVisibility(report, page)
        page.contentViewController = nil
        page.close()
    }

    private static func pixels(_ window: NSWindow) -> Data? {
        guard let view = window.contentView, let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: image)
        return image.tiffRepresentation
    }
}

/// One session from launch to a closed dashboard, with the memory at each stop and the most it took to get there.
@MainActor
enum BenchMemory {
    static func run(_ report: BenchReport) async {
        await BenchPrepare.requireFreshPrices()
        func stage(_ name: String, settle: Int, _ body: () async -> Void) async {
            BenchMeter.resetPeak()
            await body()
            await BenchApp.wait(settle)
            let usage = BenchMeter.usage()
            report.set(name + "_phys_footprint_bytes", usage.footprint)
            report.set(name + "_peak_phys_footprint_bytes", usage.intervalPeak)
            report.set(name + "_lifetime_max_phys_footprint_bytes", usage.lifetimePeak)
        }
        let model = UsageModel(isDemo: false), glance = UsageModel(showing: Snapshot.sampleGauges(Date())), state = GlanceState()
        let panel = BenchGlance.makePanel()
        model.range = .week
        await stage("a_after_launch", settle: 1000) {}
        for (name, layout) in [("b_glance_meters", GlanceLayout.meters), ("c_glance_rings", .rings)] {
            await stage(name + "_open", settle: 600) {
                Preferences.shared.layout = layout
                BenchGlance.show(glance, state, in: panel)
                DispatchQueue.main.async { state.isOpen = true }
            }
            BenchApp.noteVisibility(report, panel)
            await stage(name + "_closed", settle: 1000) { await BenchGlance.hide(state, in: panel) }
        }
        var window: NSWindow!
        await stage("d_dashboard_30d", settle: 1000) {
            window = await BenchDashboard.open(model, .month)
            _ = await BenchDashboard.loaded(model, .month)
        }
        await stage("e_dashboard_90d", settle: 1000) {
            model.range = .quarter
            _ = await BenchDashboard.loaded(model, .quarter)
        }
        BenchApp.noteVisibility(report, window)
        await stage("f_dashboard_closed", settle: 1500) {
            await BenchDashboard.close(window, model)
            window = nil
        }
    }
}
#endif
