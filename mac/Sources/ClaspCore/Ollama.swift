import Foundation

/// What Settings says about local models: is Ollama there, how many chat models does it have
/// on this Mac, and is the embedding model for search by meaning installed.
public struct OllamaStatus: Equatable {
    public static let embedModel = "nomic-embed-text"

    public let chatModels: Int
    public let hasEmbedModel: Bool

    /// Reads Ollama's `/api/tags`. Cloud models (run on ollama.com) are not counted, the same
    /// rule the page uses to keep them out of its Local list.
    public static func parse(_ data: Data) -> OllamaStatus? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = obj["models"] as? [[String: Any]] else { return nil }
        let local = models.filter { !isCloud($0) }.compactMap { $0["name"] as? String }
        return OllamaStatus(
            chatModels: local.filter { $0.range(of: "embed", options: .caseInsensitive) == nil }.count,
            hasEmbedModel: local.contains { $0 == embedModel || $0.hasPrefix(embedModel + ":") })
    }

    public static func isCloud(_ m: [String: Any]) -> Bool {
        if m["remote_host"] != nil || m["remote_model"] != nil { return true }
        let name = (m["name"] as? String ?? "").lowercased()
        return name.hasSuffix("-cloud") || name.hasSuffix(":cloud")
    }

    /// Asks the Ollama on this Mac; nil when it does not answer.
    public static func check(timeout: TimeInterval = 2) async -> OllamaStatus? {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:11434/api/tags")!)
        req.timeoutInterval = timeout
        guard let (data, res) = try? await URLSession.shared.data(for: req),
              (res as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return parse(data)
    }
}
