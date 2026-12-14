import Foundation

/// A provider's public status page. Only asked after its own service has failed, with no login or cookie.
public enum ServiceStatus {
    /// Where people can read about it. Nil for Google's, which has no page for these apps.
    public static func page(for provider: ProviderID) -> URL? {
        switch provider {
        case .claude: URL(string: "https://status.claude.com")
        case .codex: URL(string: "https://status.openai.com")
        case .gemini, .antigravity: nil
        }
    }

    /// Whether the provider says something is wrong. False when it can't be told.
    public static func hasIncident(_ provider: ProviderID, session: URLSession = .headroom) async -> Bool {
        guard let page = page(for: provider) else { return false }
        let request = URLRequest(url: page.appendingPathComponent("api/v2/status.json"), timeoutInterval: 5)
        guard let data = try? await HTTP.send(request, session: session, providerName: provider.rawValue) else { return false }
        return isIncident(data)
    }

    static func isIncident(_ data: Data) -> Bool {
        struct Page: Decodable {
            struct Status: Decodable { var indicator: String }
            var status: Status
        }
        guard let indicator = (try? JSONDecoder().decode(Page.self, from: data))?.status.indicator else { return false }
        return ["minor", "major", "critical"].contains(indicator)
    }
}
