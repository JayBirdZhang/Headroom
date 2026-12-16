import AppKit

/// Signs in to Claude Code or Codex with that app's own command, in a Terminal window the user can see.
/// Headroom only starts it: the login stays the app's own (ADR 0001).
@MainActor
enum TerminalSignIn {
    private static var watches: [URL: any DispatchSourceFileSystemObject] = [:]

    /// Opens Terminal, and calls back once the command ends or its window closes.
    static func run(_ command: [String], onEnd: @escaping @MainActor () -> Void) {
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal"),
              let file = try? write(command) else { return }
        watch(file, onEnd: onEnd)
        NSWorkspace.shared.open([file], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            // Counts as the end, so the watch goes with it.
            if error != nil { try? FileManager.default.removeItem(at: file) }
        }
    }

    /// Removes itself when it ends, which is how Headroom knows, without asking over and over.
    /// Leading `NAME=value` words are exported first, so a CLI signs in to another login's folder (ADR 0020).
    static func script(_ command: [String]) -> String {
        func quoted(_ word: String) -> String { "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let settings = command.prefix { $0.range(of: #"^[A-Z_][A-Z0-9_]*="#, options: .regularExpression) != nil }
        let words = command.dropFirst(settings.count).map(quoted).joined(separator: " ")
        let exports = settings.map { "export \(quoted($0))\n" }.joined()
        // A CLI from npm needs the `node` beside it.
        return """
            #!/bin/sh
            trap 'rm -f "$0"' EXIT
            trap 'exit 1' HUP INT TERM
            clear
            \(exports)set -- \(words)
            PATH="$PATH:$(dirname "$1")" "$@"
            echo
            echo 'You can close this window.'

            """
    }

    static func write(_ command: [String]) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("headroom-sign-in-\(UUID().uuidString).command")
        guard FileManager.default.createFile(
            atPath: file.path, contents: Data(script(command).utf8), attributes: [.posixPermissions: 0o700])
        else { throw CocoaError(.fileWriteUnknown) }
        return file
    }

    static func watch(_ file: URL, onEnd: @escaping @MainActor () -> Void) {
        let descriptor = open(file.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .delete, queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated {
                guard let source = watches.removeValue(forKey: file) else { return }
                source.cancel()
                onEnd()
            }
        }
        source.setCancelHandler { close(descriptor) }
        watches[file] = source
        source.resume()
    }
}
