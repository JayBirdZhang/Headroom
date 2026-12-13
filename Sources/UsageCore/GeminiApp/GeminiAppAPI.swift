import Foundation

/// The limits shown at gemini.google.com/usage, read with the request that page itself makes.
/// Google has no official way to read them, so a site change can break this.
///
/// The request and response shape come from CodexBar's `gemini-web` plugin (MIT).
enum GeminiAppAPI {
    static let origin = "https://gemini.google.com"
    private static let signature = "2/5lDNmBrHIZkSoin7wYb4bP/STTnKMgWgTsrorauoKeg="
    private static let variables = #"{"g1Request":{"entrypoints":["GEMINI_USAGE_SETTINGS_UPGRADE_BANNER"]},"workspaceRequest":{"recommendationsForSurfaceRequests":[]},"includeUsageLimits":true}"#

    private static let encodedQuery: String = {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        func encoded(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: allowed)! }
        return "query_signature=\(encoded(signature))&variables=\(encoded(variables))"
    }()

    /// `account` is Google's index for a browser signed in to several accounts: 0 is the default.
    static func request(cookieHeader: String, account: Int) -> URLRequest {
        let base = account == 0 ? origin : "\(origin)/u/\(account)"
        let url = URL(string: "\(base)/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery?\(encodedQuery)")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue(origin + "/usage", forHTTPHeaderField: "Referer")
        return request
    }

    private enum UsageOutcome {
        case none
        case invalidPools
        case windows([LimitWindow])
    }

    /// nil when this account has no limits to show: signed out, or one that can't use Gemini.
    static func windows(from data: Data) throws -> [LimitWindow]? {
        enum ParseResult {
            case signedOut
            case malformed
            case outcome(UsageOutcome)
        }

        let result: ParseResult = data.withUnsafeBytes { buf in
            guard let rawBase = buf.baseAddress, buf.count > 0 else { return .malformed }
            let bytes = rawBase.assumingMemoryBound(to: UInt8.self)
            var start = 0
            // Google puts `)]}'` before its JSON so that other sites can't load it as a script.
            if buf.count >= 4,
               bytes[0] == 0x29, bytes[1] == 0x5D, bytes[2] == 0x7D, bytes[3] == 0x27,
               let nl = memchr(rawBase, 0x0A, buf.count)
            {
                start = rawBase.distance(to: nl) + 1
            }
            var firstNonWS = start
            while firstNonWS < buf.count && bytes[firstNonWS].isASCIIWhitespace {
                firstNonWS += 1
            }
            // A signed-out session gets a web page instead.
            if firstNonWS < buf.count && bytes[firstNonWS] == 0x3C { // '<'
                return .signedOut
            }
            guard start < buf.count else { return .malformed }

            var scanner = JSONScanner(base: bytes + start, count: buf.count - start)
            scanner.skipUTF8BOM()
            var allChunksAreObjects = true
            var firstOutcome: UsageOutcome = .none

            let ok = scanner.scanArray(depth: 0) { _, chunk in
                guard chunk.peek() == 0x7B else {
                    allChunksAreObjects = false
                    return chunk.skipValue(depth: 1)
                }
                var viewerOutcome: UsageOutcome = .none
                let cOk = chunk.scanObject(depth: 1) { ck, cs in
                    guard cs.equals(ck, ascii: "data") else { return cs.skipValue(depth: 2) }
                    viewerOutcome = .none
                    guard cs.peek() == 0x7B else { return cs.skipValue(depth: 2) }
                    return cs.scanObject(depth: 2) { dk, ds in
                        guard ds.equals(dk, ascii: "viewer") else { return ds.skipValue(depth: 3) }
                        viewerOutcome = .none
                        guard ds.peek() == 0x7B else { return ds.skipValue(depth: 3) }
                        var gated: UsageOutcome = .none
                        var open: UsageOutcome = .none
                        let vOk = ds.scanObject(depth: 3) { vk, vs in
                            if vs.equals(vk, ascii: "if_can_see_usage_limits") {
                                gated = .none
                                guard vs.peek() == 0x7B else { return vs.skipValue(depth: 4) }
                                return vs.scanObject(depth: 4) { gk, gs in
                                    guard gs.equals(gk, ascii: "rpcs") else { return gs.skipValue(depth: 5) }
                                    let (rOk, rOut) = scanRPCs(&gs, depth: 5)
                                    gated = rOut
                                    return rOk
                                }
                            }
                            if vs.equals(vk, ascii: "rpcs") {
                                let (rOk, rOut) = scanRPCs(&vs, depth: 4)
                                open = rOut
                                return rOk
                            }
                            return vs.skipValue(depth: 4)
                        }
                        guard vOk else { return false }
                        if case .none = gated {
                            viewerOutcome = open
                        } else {
                            viewerOutcome = gated
                        }
                        return true
                    }
                }
                guard cOk else { return false }
                if case .none = firstOutcome {
                    firstOutcome = viewerOutcome
                }
                return true
            }
            guard ok, allChunksAreObjects, scanner.isAtEndAfterWhitespace() else { return .malformed }
            return .outcome(firstOutcome)
        }

        switch result {
        case .signedOut:
            return nil
        case .malformed:
            throw ProviderError.unexpectedFormat("invalid JSON")
        case let .outcome(outcome):
            switch outcome {
            case .none:
                return nil
            case .invalidPools:
                throw ProviderError.unexpectedFormat("missing pools")
            case let .windows(windows):
                guard !windows.isEmpty else { throw ProviderError.unexpectedFormat("no known pools") }
                return windows.inOrder { ($0.durationSeconds ?? 0) < ($1.durationSeconds ?? 0) }
            }
        }
    }

    private static func scanRPCs(_ scanner: inout JSONScanner, depth: Int) -> (ok: Bool, outcome: UsageOutcome) {
        guard scanner.peek() == 0x7B else { return (scanner.skipValue(depth: depth), .none) }
        var outcome: UsageOutcome = .none
        let ok = scanner.scanObject(depth: depth) { rk, rs in
            guard rs.equals(rk, ascii: "getUsageInfo") else { return rs.skipValue(depth: depth + 1) }
            guard rs.peek() == 0x7B else {
                outcome = .none
                return rs.skipValue(depth: depth + 1)
            }
            var poolsValid = false
            var parsedWindows: [LimitWindow] = []
            let uOk = rs.scanObject(depth: depth + 1) { uk, us in
                guard us.equals(uk, ascii: "pools") else { return us.skipValue(depth: depth + 2) }
                poolsValid = false
                parsedWindows.removeAll(keepingCapacity: true)
                guard us.peek() == 0x5B else { return us.skipValue(depth: depth + 2) }
                var allObjects = true
                let pOk = us.scanArray(depth: depth + 2) { _, ps in
                    guard ps.peek() == 0x7B else {
                        allObjects = false
                        return ps.skipValue(depth: depth + 3)
                    }
                    let (wOk, win) = scanPool(&ps, depth: depth + 3)
                    if let win { parsedWindows.append(win) }
                    return wOk
                }
                guard pOk else { return false }
                poolsValid = allObjects
                return true
            }
            guard uOk else { return false }
            outcome = poolsValid ? .windows(parsedWindows) : .invalidPools
            return true
        }
        return (ok, outcome)
    }

    private static func scanPool(_ scanner: inout JSONScanner, depth: Int) -> (ok: Bool, window: LimitWindow?) {
        var seconds: Int?
        var percentageUsed: Double?
        var resetAt: Date?
        let ok = scanner.scanObject(depth: depth) { key, s in
            if s.equals(key, ascii: "poolType") {
                if s.peek() == 0x22 {
                    guard let raw = s.scanString() else { return false }
                    if s.equals(raw, ascii: "GXU_FIVE_HOURLY") {
                        seconds = 5 * 3600
                    } else if s.equals(raw, ascii: "GXU_WEEKLY") {
                        seconds = 7 * 86400
                    } else {
                        seconds = nil
                    }
                    return true
                }
                seconds = nil
                return s.skipValue(depth: depth + 1)
            }
            if s.equals(key, ascii: "percentageUsed") {
                return s.readOptionalDouble(&percentageUsed, depth: depth + 1)
            }
            if s.equals(key, ascii: "gxu") {
                resetAt = nil
                guard s.peek() == 0x7B else { return s.skipValue(depth: depth + 1) }
                return s.scanObject(depth: depth + 1) { gk, gs in
                    if gs.equals(gk, ascii: "windowRefreshesAt") {
                        return gs.readOptionalISODate(&resetAt, depth: depth + 2)
                    }
                    return gs.skipValue(depth: depth + 2)
                }
            }
            return s.skipValue(depth: depth + 1)
        }
        guard ok else { return (false, nil) }
        guard let seconds, let used = percentageUsed, used.isFinite else { return (true, nil) }
        let kind = WindowKind(durationSeconds: seconds)
        let win = LimitWindow(
            id: kind.idComponent!, title: WindowKind.title(durationSeconds: seconds),
            usedPercent: min(max(used * 100, 0), 100), resetsAt: resetAt, durationSeconds: seconds)
        return (true, win)
    }

}

private extension UInt8 {
    var isASCIIWhitespace: Bool { self == 0x20 || (0x09...0x0D).contains(self) }
}
