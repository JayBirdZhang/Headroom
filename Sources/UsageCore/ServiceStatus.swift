import Foundation

/// A provider's public status page. Only asked after its own service has failed, with no login or cookie.
public enum ServiceStatus {
    /// Where people can read about it. Nil for Google's, which has no page for these apps.
    public static func page(for provider: ProviderID) -> URL? {
        switch provider {
        case .claude: URL(string: "https://status.claude.com")
        case .codex: URL(string: "https://status.openai.com")
        case .cursor: URL(string: "https://status.cursor.com")
        case .copilot: URL(string: "https://www.githubstatus.com")
        case .grok: URL(string: "https://status.x.ai")
        case .gemini, .antigravity: nil
        }
    }

    /// Whether the provider says something is wrong. False when it can't be told.
    public static func hasIncident(_ provider: ProviderID, session: URLSession = .headroom) async -> Bool {
        guard let page = page(for: provider) else { return false }
        let path = switch provider {
        case .copilot: "api/v2/summary.json"
        case .grok: "api/status"
        default: "api/v2/status.json"
        }
        let request = URLRequest(url: page.appendingPathComponent(path), timeoutInterval: 5)
        guard let data = try? await HTTP.send(request, session: session, providerName: provider.rawValue) else { return false }
        switch provider {
        case .copilot: return isCopilotIncident(data)
        case .grok: return isSpaceXSIIncident(data)
        default: return isIncident(data)
        }
    }

    static func isIncident(_ data: Data) -> Bool {
        guard let root = jsonObject(data),
              let status = root["status"] as? [String: Any],
              let indicator = status["indicator"] as? String
        else { return false }
        return indicator == "minor" || indicator == "major" || indicator == "critical"
    }

    static func isCopilotIncident(_ data: Data) -> Bool {
        guard let root = jsonObject(data) else { return false }
        func isBad(_ components: Any?) -> Bool {
            guard let list = components as? [[String: Any]] else { return false }
            return list.contains { item in
                guard let name = item["name"] as? String, name.contains("Copilot"),
                      let status = item["status"] as? String
                else { return false }
                return status == "degraded_performance" || status == "partial_outage"
                    || status == "major_outage" || status == "full_outage"
            }
        }
        if isBad(root["components"]) { return true }
        for incident in root["incidents"] as? [[String: Any]] ?? [] where incident["status"] as? String != "resolved" {
            if isBad(incident["components"]) { return true }
        }
        return false
    }

    static func isSpaceXSIIncident(_ data: Data) -> Bool {
        guard let root = jsonObject(data),
              let products = root["products"] as? [[String: Any]],
              let grok = products.first(where: { $0["id"] as? String == "grok" }),
              let components = grok["components"] as? [[String: Any]],
              let site = components.first(where: { $0["id"] as? String == "grok-com" }),
              let status = (site["status"] as? String)?.lowercased()
        else { return false }
        if status == "available" || status == "operational" || status.contains("maintenance") {
            return false
        }
        return status.contains("degraded") || status.contains("partial") || status.contains("outage")
            || status.contains("unavailable") || status.contains("down")
    }

    private static func jsonObject(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
