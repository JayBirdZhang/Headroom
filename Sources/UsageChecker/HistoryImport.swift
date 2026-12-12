import Foundation
import UsageCore

/// Runs the first full history import in a child copy of this executable.
enum HistoryImport {
    private static let flag = "--import-history"

    /// Child side: ingest everything, printing "done/total" lines. Called before the app starts.
    static func runChildIfRequested() {
        guard CommandLine.arguments.contains(flag) else { return }
        Task.detached(priority: .utility) {
            do {
                let path = ProcessInfo.processInfo.environment["USAGE_CHECKER_DB"].map { URL(fileURLWithPath: $0) }
                let store = try path.map { try UsageStore(path: $0) } ?? UsageStore()
                let report: @Sendable (UsageStore.IngestProgress) -> Void = { p in
                    print("\(p.filesDone)/\(p.filesTotal)")
                    fflush(stdout)
                }
                if try await store.hasCompletedInitialImport() { exit(0) }
                _ = try await store.ingestAll(progress: report)
                try await store.markInitialImportDone()
                exit(0)
            } catch {
                exit(1)
            }
        }
        dispatchMain()
    }

    /// Parent side. Failed imports stay incomplete and can be retried on the next launch.
    @MainActor
    static func run(progress: @escaping @MainActor (Double) -> Void) async -> Bool {
        guard let executable = Bundle.main.executableURL else { return false }
        let process = Process()
        process.executableURL = executable
        process.arguments = [flag]
        process.qualityOfService = .utility
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice

        let succeeded: Bool = await withCheckedContinuation { continuation in
            process.terminationHandler = { p in
                continuation.resume(returning: p.terminationReason == .exit && p.terminationStatus == 0)
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(returning: false)
                return
            }
            out.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty,
                      let last = String(decoding: data, as: UTF8.self).split(separator: "\n").last
                else { return }
                let parts = last.split(separator: "/").compactMap { Double($0) }
                guard parts.count == 2, parts[1] > 0 else { return }
                Task { @MainActor in progress(min(max(parts[0] / parts[1], 0), 1)) }
            }
        }
        out.fileHandleForReading.readabilityHandler = nil
        return succeeded
    }
}
