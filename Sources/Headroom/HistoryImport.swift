import Foundation
import UsageCore

/// Reads new history in a child copy of this executable, so the memory it takes is returned when it ends.
enum HistoryImport {
    private static let flag = "--import-history"

    static var mainStoreURL: URL {
        ProcessInfo.processInfo.environment["HEADROOM_DB"].map { URL(fileURLWithPath: $0) }
            ?? Paths.appSupport.appendingPathComponent("usage.sqlite")
    }

    /// Child side: ingest everything, printing "done/total" lines. Called before the app starts.
    static func runChildIfRequested() {
        guard CommandLine.arguments.contains(flag) else { return }
        Task.detached(priority: .utility) {
            do {
                let main = mainStoreURL
                let accounts = accounts(in: CommandLine.arguments)
                removeStale(beside: main, arguments: CommandLine.arguments)
                let totalStores = 1 + accounts.count
                let scale = 1000
                let denom = totalStores * scale
                func report(for storeIndex: Int) -> @Sendable (UsageStore.IngestProgress) -> Void {
                    let base = storeIndex * scale
                    return { p in
                        guard p.filesTotal > 0 else { return }
                        let part = min(max(p.filesDone, 0), p.filesTotal) * scale / p.filesTotal
                        print("\(base + part)/\(denom)")
                        fflush(stdout)
                    }
                }
                let store = try UsageStore(path: main)
                _ = try await store.ingestAll(progress: report(for: 0))
                for (offset, account) in accounts.enumerated() {
                    let accountStore = try UsageStore(path: UsageStore.accountPath(account.id, beside: main))
                    _ = try await accountStore.ingest(account: account, progress: report(for: offset + 1))
                }
                exit(0)
            } catch {
                exit(1)
            }
        }
        dispatchMain()
    }

    /// The child's arguments, with the added logins whose history it reads too (ADR 0020), and the
    /// removed ones whose history it only leaves alone, as they can still come back.
    static func arguments(for accounts: [Account], keeping removed: Set<String> = []) -> [String] {
        var arguments = [flag]
        if !accounts.isEmpty, let json = try? JSONEncoder().encode(accounts) {
            arguments += ["--accounts", String(decoding: json, as: UTF8.self)]
        }
        if !removed.isEmpty { arguments += ["--keep", removed.inOrder(<).joined(separator: ",")] }
        return arguments
    }

    static func accounts(in arguments: [String]) -> [Account] {
        guard let i = arguments.firstIndex(of: "--accounts"), arguments.indices.contains(i + 1) else { return [] }
        return (try? JSONDecoder().decode([Account].self, from: Data(arguments[i + 1].utf8))) ?? []
    }

    /// Deletes the history of logins that are gone for good.
    static func removeStale(beside main: URL, arguments: [String]) {
        var kept = Set(accounts(in: arguments).map(\.id))
        if let i = arguments.firstIndex(of: "--keep"), arguments.indices.contains(i + 1) {
            kept.formUnion(arguments[i + 1].split(separator: ",").map(String.init))
        }
        UsageStore.removeAccountFiles(beside: main, keeping: kept)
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
