import CommonCrypto
import Foundation

/// The OAuth login Claude Code stores. Read-only: Headroom never refreshes or rewrites it (ADR 0001).
///
/// Sources, in order:
/// 1. The login in `<config dir>/.credentials.json`, while it's unexpired.
/// 2. Otherwise, whichever login expires later: the one in the file or the Keychain item
///    `Claude Code-credentials` (suffixed like a folder's when `CLAUDE_CONFIG_DIR` is set), read via
///    `/usr/bin/security`.
///    Claude Code itself writes the item with that tool, so it is already on the item's access
///    list and reading through it does not show a password prompt, unlike a direct
///    Security.framework read from our own binary.
public struct ClaudeCredentials: Sendable {
    public var accessToken: String
    public var expiresAt: Date?
    public var subscriptionType: String?
    public var rateLimitTier: String?

    public var isExpired: Bool {
        guard let expiresAt else { return false }
        return expiresAt <= Date()
    }

    /// "max" → "Max", "pro" → "Pro"; tier refines Max (e.g. "default_claude_max_20x" → "Max 20x").
    public var planName: String? {
        guard let sub = subscriptionType?.lowercased(), !sub.isEmpty else { return nil }
        var name = sub.prefix(1).uppercased() + sub.dropFirst()
        if sub == "max", let tier = rateLimitTier?.lowercased(),
           let range = tier.range(of: #"\d+x"#, options: .regularExpression)
        {
            name += " \(tier[range])"
        }
        return name
    }

    static let keychainService = "Claude Code-credentials"

    /// Claude Code hashes `CLAUDE_CONFIG_DIR` as written, only NFC-normalized: `~/x/` and `~/x` name
    /// different items.
    static func keychainService(spelling: String) -> String {
        let utf8 = [UInt8](spelling.precomposedStringWithCanonicalMapping.utf8)
        var hash = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        _ = CC_SHA256(utf8, CC_LONG(utf8.count), &hash)
        let prefix = String(format: "%02x%02x%02x%02x", hash[0], hash[1], hash[2], hash[3])
        return "\(keychainService)-\(prefix)"
    }

    /// The Keychain items Claude Code may store its login in.
    static func keychainServices(env: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        guard let entries = Paths.claudeConfigDirEntries(env: env) else { return [keychainService] }
        return entries.map { keychainService(spelling: $0.spelling) }
    }

    public static func hasConfigDirectory(
        home: URL = Paths.home, env: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        Paths.claudeConfigDirs(home: home, env: env).contains {
            FileManager.default.fileExists(atPath: $0.path)
        }
    }

    /// Cheap, non-prompting detection: checks only for Claude Code's config directory or CLI binary.
    /// Never reads the Keychain or starts a subprocess.
    public static func hasLocalSetup(
        home: URL = Paths.home, env: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        hasConfigDirectory(home: home, env: env) || Paths.locateCLI("claude", home: home) != nil
    }

    public static func hasStoredLogin() -> Bool {
        if credentialFiles().contains(where: { FileManager.default.fileExists(atPath: $0.path) }) { return true }
        // Attribute-only lookup: never touches the secret, never prompts. Bounded, as for the read,
        // so a stalled `security` can't hold up startup.
        return keychainServices().contains { service in
            ChildProcess.output(of: "/usr/bin/security", ["find-generic-password", "-s", service], timeout: 5) != nil
        }
    }

    public static func load() throws -> ClaudeCredentials {
        guard let found = try find(env: ProcessInfo.processInfo.environment, keychain: readKeychain) else {
            throw ProviderError.notConfigured
        }
        return found
    }

    static func find(env: [String: String], keychain: (String) throws -> Data?) throws -> ClaudeCredentials? {
        let dirs = Paths.claudeConfigDirs(env: env)
        let file = dirs.lazy.compactMap { dir in
            try? parse(Data(contentsOf: dir.appendingPathComponent(".credentials.json")))
        }.first
        if let file, !file.isExpired { return file }
        // Claude Code on macOS keeps its login in the Keychain, so a `.credentials.json` beside it can
        // hold only MCP logins, or an expired copy from an older install.
        let items = try keychainServices(env: env).compactMap { service in
            try keychain(service).flatMap { try? parse($0) }
        }
        return freshest([file].compactMap(\.self) + items)
    }

    /// The login of one added folder (ADR 0020): its own `.credentials.json` and its own Keychain items,
    /// never the default ones, so two gauges can't show the same login.
    public static func load(folder: URL, home: URL = Paths.home) throws -> ClaudeCredentials {
        guard let found = try find(folder: folder, home: home, keychain: readKeychain) else { throw ProviderError.notConfigured }
        return found
    }

    static func find(folder: URL, home: URL, keychain: (String) throws -> Data?) throws -> ClaudeCredentials? {
        let file = try? parse(Data(contentsOf: folder.appendingPathComponent(".credentials.json")))
        if let file, !file.isExpired { return file }
        let items = try spellings(of: folder, home: home).map(keychainService(spelling:)).compactMap { service in
            try keychain(service).flatMap { try? parse($0) }
        }
        return freshest([file].compactMap(\.self) + items)
    }

    /// How a shell may have spelled a folder in `CLAUDE_CONFIG_DIR`. Each names a different Keychain item.
    static func spellings(of folder: URL, home: URL = Paths.home) -> [String] {
        let path = folder.standardizedFileURL.path
        var result = [path, path + "/"]
        let homePath = home.standardizedFileURL.path
        if path.hasPrefix(homePath + "/") {
            let short = "~" + path.dropFirst(homePath.count)
            result += [short, short + "/"]
        }
        return result
    }

    /// The login that stays valid longest; one with no expiry counts as never expiring.
    static func freshest(_ items: [ClaudeCredentials]) -> ClaudeCredentials? {
        items.max { ($0.expiresAt ?? .distantFuture) < ($1.expiresAt ?? .distantFuture) }
    }

    static func credentialFiles() -> [URL] {
        Paths.claudeConfigDirs().map { $0.appendingPathComponent(".credentials.json") }
    }

    static func parse(_ data: Data) throws -> ClaudeCredentials {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = json["claudeAiOauth"] as? [String: Any],
              let token = (oauth["accessToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty
        else { throw ProviderError.notConfigured }
        let expiresMs = (oauth["expiresAt"] as? NSNumber)?.doubleValue
        return ClaudeCredentials(
            accessToken: token,
            expiresAt: expiresMs.map { Date(timeIntervalSince1970: $0 / 1000) },
            subscriptionType: oauth["subscriptionType"] as? String,
            rateLimitTier: oauth["rateLimitTier"] as? String)
    }

    private static func readKeychain(_ service: String) throws -> Data? {
        // If macOS ever shows an access prompt, don't hang the refresh on it.
        guard let trimmed = ChildProcess.output(of: "/usr/bin/security", ["find-generic-password", "-s", service, "-w"], timeout: 5)
        else { return nil }
        // `security -w` prints hex for values it deems binary.
        if !trimmed.hasPrefix("{"), let decoded = Data(hexString: trimmed) { return decoded }
        return Data(trimmed.utf8)
    }
}

extension Data {
    init?(hexString: String) {
        guard hexString.count % 2 == 0, hexString.allSatisfy(\.isHexDigit) else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(hexString.count / 2)
        var i = hexString.startIndex
        while i < hexString.endIndex {
            let j = hexString.index(i, offsetBy: 2)
            guard let b = UInt8(hexString[i..<j], radix: 16) else { return nil }
            bytes.append(b)
            i = j
        }
        self.init(bytes)
    }
}
