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

    /// nil when this account has no limits to show: signed out, or one that can't use Gemini.
    static func windows(from data: Data) throws -> [LimitWindow]? {
        var text = data
        // Google puts `)]}'` before its JSON so that other sites can't load it as a script.
        if let start = text.firstIndex(of: UInt8(ascii: "\n")), text.starts(with: Data(")]}'".utf8)) {
            text = text[text.index(after: start)...]
        }
        // A signed-out session gets a web page instead.
        if text.first(where: { !$0.isASCIIWhitespace }) == UInt8(ascii: "<") { return nil }
        guard let chunks = try? JSONSerialization.jsonObject(with: Data(text)) as? [[String: Any]] else { throw changed }

        let viewers = chunks.compactMap { ($0["data"] as? [String: Any])?["viewer"] as? [String: Any] }
        for viewer in viewers {
            let gated = (viewer["if_can_see_usage_limits"] as? [String: Any])?["rpcs"] as? [String: Any]
            let open = viewer["rpcs"] as? [String: Any]
            guard let usage = (gated?["getUsageInfo"] ?? open?["getUsageInfo"]) as? [String: Any] else { continue }
            guard let pools = usage["pools"] as? [[String: Any]] else { throw changed }
            let windows = pools.compactMap(window)
            guard !windows.isEmpty else { throw changed }
            return windows.sorted { ($0.durationSeconds ?? 0) < ($1.durationSeconds ?? 0) }
        }
        return nil
    }

    private static func window(_ pool: [String: Any]) -> LimitWindow? {
        let seconds: Int
        switch pool["poolType"] as? String {
        case "GXU_FIVE_HOURLY": seconds = 5 * 3600
        case "GXU_WEEKLY": seconds = 7 * 86400
        default: return nil
        }
        guard let used = (pool["percentageUsed"] as? NSNumber)?.doubleValue, used.isFinite else { return nil }
        let reset = (pool["gxu"] as? [String: Any])?["windowRefreshesAt"] as? String
        let kind = WindowKind(durationSeconds: seconds)
        return LimitWindow(
            id: kind.idComponent!, title: WindowKind.title(durationSeconds: seconds),
            usedPercent: min(max(used * 100, 0), 100), resetsAt: reset.flatMap(parseISODate), durationSeconds: seconds)
    }

    private static let changed = ProviderError.unexpected("Gemini's usage page changed")
}

private extension UInt8 {
    var isASCIIWhitespace: Bool { self == 0x20 || (0x09...0x0D).contains(self) }
}
