import CoreServices
import Foundation

/// Collects changed log paths via FSEvents. Ingestion still runs on the refresh schedule;
/// dropped events, directory changes, and newly appearing roots ask the next drain for a full walk.
public final class LogWatcher: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "usage-checker.logwatcher", qos: .utility)
    private let rootsProvider: @Sendable () -> [URL]
    private var state: State

    // Retained by the stream, not the watcher: callbacks remain valid during teardown without
    // creating a watcher → stream → watcher cycle. All mutation runs on `queue`.
    private final class State {
        let roots: [String]
        var pending = Set<String>()
        var needsFullScan = true
        init(roots: [URL]) { self.roots = roots.map { $0.standardizedFileURL.path } }
    }

    /// Watches the live log roots, re-checking on each `drain()` so roots appearing after launch
    /// are picked up and watched automatically.
    public convenience init() {
        self.init(roots: { UsageStore.logRoots })
    }

    public convenience init(roots: [URL]) {
        self.init(roots: { roots })
    }

    public init(roots: @escaping @Sendable () -> [URL]) {
        rootsProvider = roots
        let initial = roots()
        let initialState = State(roots: initial)
        state = initialState
        stream = Self.startStream(roots: initial, state: initialState, queue: queue)
    }

    private static func startStream(roots: [URL], state: State, queue: DispatchQueue) -> FSEventStreamRef? {
        let paths = watchPaths(roots: roots)
        guard !paths.isEmpty else { return nil }
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(state).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<State>.fromOpaque(info).retain()
                return info
            }, release: { info in
                if let info { Unmanaged<State>.fromOpaque(info).release() }
            }, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagIgnoreSelf
                | kFSEventStreamCreateFlagWatchRoot)
        guard let stream = FSEventStreamCreate(
            nil, Self.callback, &context, paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 10, flags)
        else { return nil }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        return stream
    }

    private static func stopStream(_ stream: FSEventStreamRef) {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    /// Watch an existing parent too, so a CLI installed after launch is discovered.
    static func watchPaths(roots: [URL]) -> [String] {
        Array(Set(roots.map { root in
            var path = root.standardizedFileURL.deletingLastPathComponent().path
            while path != "/", !FileManager.default.fileExists(atPath: path) {
                path = (path as NSString).deletingLastPathComponent
            }
            return path
        }))
    }

    deinit {
        if let stream { Self.stopStream(stream) }
    }

    public enum Changes: Sendable, Equatable {
        case all
        case paths(Set<String>)
    }

    public func drain() -> Changes {
        let current = rootsProvider()
        let currentPaths = current.map { $0.standardizedFileURL.path }
        let (retired, changes): (FSEventStreamRef?, Changes) = queue.sync {
            if currentPaths != state.roots {
                let old = stream
                let nextState = State(roots: current)
                nextState.needsFullScan = false
                state = nextState
                stream = Self.startStream(roots: current, state: nextState, queue: queue)
                return (old, .all)
            }
            defer { state.pending.removeAll(); state.needsFullScan = false }
            return (nil, (state.needsFullScan || stream == nil) ? .all : .paths(state.pending))
        }
        if let retired { Self.stopStream(retired) }
        return changes
    }

    private static let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
        guard let info else { return }
        let state = Unmanaged<State>.fromOpaque(info).takeUnretainedValue()
        let list = unsafeBitCast(paths, to: NSArray.self)
        for i in 0..<count {
            let f = Int(flags[i])
            if f & (kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                    | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged) != 0 {
                state.needsFullScan = true
                continue
            }
            guard let path = list[i] as? String,
                  state.roots.contains(where: { path == $0 || path.hasPrefix($0 + "/") || $0.hasPrefix(path + "/") })
            else { continue }
            if f & kFSEventStreamEventFlagItemIsDir != 0 {
                state.needsFullScan = true
            } else if [".jsonl", ".db", ".db-wal"].contains(where: path.hasSuffix) {
                state.pending.insert(path)
            }
        }
    }
}
