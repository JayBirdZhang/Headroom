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
        case .grok: return isXAIIncident(data)
        default: return isIncident(data)
        }
    }

    static func isIncident(_ data: Data) -> Bool {
        struct Page: Decodable {
            struct Status: Decodable { var indicator: String }
            var status: Status
        }
        guard let indicator = (try? JSONDecoder().decode(Page.self, from: data))?.status.indicator else { return false }
        return ["minor", "major", "critical"].contains(indicator)
    }

    static func isCopilotIncident(_ data: Data) -> Bool {
        struct Summary: Decodable {
            struct Component: Decodable {
                var name: String
                var status: String
            }
            struct Incident: Decodable {
                var status: String?
                var impact: String?
                var components: [Component]?
            }
            var components: [Component]?
            var incidents: [Incident]?
        }
        guard let summary = try? JSONDecoder().decode(Summary.self, from: data) else { return false }
        let badStatuses: Set<String> = ["degraded_performance", "partial_outage", "major_outage", "full_outage"]
        if summary.components?.contains(where: { $0.name.contains("Copilot") && badStatuses.contains($0.status) }) == true {
            return true
        }
        for incident in summary.incidents ?? [] where incident.status != "resolved" {
            let listed = incident.components ?? []
            if listed.contains(where: { $0.name.contains("Copilot") && badStatuses.contains($0.status) }) {
                return true
            }
            if listed.isEmpty, let impact = incident.impact, ["minor", "major", "critical"].contains(impact) {
                return true
            }
        }
        return false
    }

    static func isXAIIncident(_ data: Data) -> Bool {
        struct StatusPage: Decodable {
            struct Product: Decodable {
                var id: String?
                var components: [Component]?
            }
            struct Component: Decodable {
                var id: String?
                var status: String?
            }
            var products: [Product]?
        }
        guard let page = try? JSONDecoder().decode(StatusPage.self, from: data),
              let grok = page.products?.first(where: { $0.id == "grok" }),
              let site = grok.components?.first(where: { $0.id == "grok-com" }),
              let status = site.status?.lowercased()
        else { return false }
        if status == "available" || status == "operational" || status.contains("maintenance") {
            return false
        }
        return ["degraded", "partial", "outage", "unavailable", "down"].contains { status.contains($0) }
    }
}
