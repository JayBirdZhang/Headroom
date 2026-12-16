import Foundation
import UsageCore

/// Reads new history in a child copy of this executable, so the memory it takes is returned when it ends.
enum HistoryImport {
    private static let flag = "--import-history"

    /// Child side: ingest everything, printing "done/total" lines. Called before the app starts.
    static func runChildIfRequested() {
        guard CommandLine.arguments.contains(flag) else { return }
        Task.detached(priority: .utility) {
            do {
                let path = ProcessInfo.processInfo.environment["HEADROOM_DB"].map { URL(fileURLWithPath: $0) }
                let store = try path.map { try UsageStore(path: $0) } ?? UsageStore()
                let report: @Sendable (UsageStore.IngestProgress) -> Void = { p in
                    print("\(p.filesDone)/\(p.filesTotal)")
                    fflush(stdout)
                }
                _ = try await store.ingestAll(accounts: accounts(in: CommandLine.arguments), progress: report)
                exit(0)
            } catch {
                exit(1)
            }
        }
        dispatchMain()
    }

    /// The child's arguments, with the added logins whose history it reads too (ADR 0020).
    static func arguments(for accounts: [Account]) -> [String] {
        guard !accounts.isEmpty, let json = try? JSONEncoder().encode(accounts) else { return [flag] }
        return [flag, "--accounts", String(decoding: json, as: UTF8.self)]
    }

    static func accounts(in arguments: [String]) -> [Account] {
        guard let i = arguments.firstIndex(of: "--accounts"), arguments.indices.contains(i + 1) else { return [] }
        return (try? JSONDecoder().decode([Account].self, from: Data(arguments[i + 1].utf8))) ?? []
    }

    static func run(
        executable: URL? = Bundle.main.executableURL,
        arguments: [String] = [flag],
        progress: @escaping @MainActor @Sendable (Double) -> Void
    ) async -> Bool {
        guard let executable else { return false }
        return await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.qualityOfService = .utility
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice

            out.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty else {
                    handle.readabilityHandler = nil
                    return
                }
                guard let last = String(decoding: data, as: UTF8.self).split(separator: "\n").last else { return }
                let parts = last.split(separator: "/").compactMap { Double($0) }
                guard parts.count == 2, parts[1] > 0 else { return }
                let fraction = min(max(parts[0] / parts[1], 0), 1)
                Task { @MainActor in progress(fraction) }
            }

            let succeeded: Bool = await withCheckedContinuation { continuation in
                process.terminationHandler = { p in
                    continuation.resume(returning: p.terminationReason == .exit && p.terminationStatus == 0)
                }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    out.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(returning: false)
                }
            }
            out.fileHandleForReading.readabilityHandler = nil
            return succeeded
        }.value
    }
}
