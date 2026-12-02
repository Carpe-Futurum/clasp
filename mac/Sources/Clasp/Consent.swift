import AppKit
import ClaspCore

/// Asks once per cloud provider before anything from a session is sent there (App Review 5.1.2(i)):
/// Anthropic, or the host of an OpenAI-compatible address. A model on this Mac (Ollama, or a server on
/// this Mac's loopback address) never asks. The answer is kept in the app's preferences and can be
/// withdrawn under Settings → Models & Keys.
@MainActor
final class ProviderConsent {
    static let shared = ProviderConsent()
    private let key = "allowedProviders"
    /// Requests waiting for the same question, so two at once show one sheet.
    private var waiting: [String: [(Bool) -> Void]] = [:]

    /// What a request is about to reach, or nil when it stays on this Mac.
    struct Target: Equatable {
        let id: String    // "anthropic" or "openai:<host>"
        let name: String  // as shown: "Anthropic" or the host
    }

    static func target(provider: String, baseUrl: String, env: Env) -> Target? {
        if provider == "anthropic" { return Target(id: "anthropic", name: "Anthropic") }
        let raw = baseUrl.isEmpty ? env.openAIBase : baseUrl
        guard let host = (try? BaseURL(raw))?.host ?? URL(string: raw)?.host?.lowercased() else { return nil }
        if ["localhost", "127.0.0.1", "::1"].contains(host) { return nil }
        return Target(id: "openai:\(host)", name: host)
    }

    var allowed: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }

    /// Names to show for the allowed providers, in the order they were allowed.
    var allowedNames: [(id: String, name: String)] {
        allowed.map { ($0, $0 == "anthropic" ? "Anthropic" : String($0.dropFirst("openai:".count))) }
    }

    func withdraw(_ id: String) {
        UserDefaults.standard.set(allowed.filter { $0 != id }, forKey: key)
    }

    /// True when the request may go to `target`; asks with a sheet on `window` the first time.
    func ask(_ target: Target, window: NSWindow?) async -> Bool {
        if allowed.contains(target.id) { return true }
        // Smoke tests and screenshots run without anyone to answer; they use a throwaway vault.
        if ProcessInfo.processInfo.environment["CLASP_SMOKE"] != nil { return true }
        return await withCheckedContinuation { c in
            if waiting[target.id] != nil { waiting[target.id]!.append { c.resume(returning: $0) }; return }
            waiting[target.id] = [{ c.resume(returning: $0) }]
            let a = NSAlert()
            a.messageText = "Send your sessions to \(target.name)?"
            a.informativeText = """
                To reply, Clasp sends what you say in a session to \(target.name) with your API key, together with \
                Clasp's notes and the journal entries it reads. \(target.name)'s terms and privacy policy apply. \
                Names under Filtered names are replaced first. Nothing goes to the makers of Clasp.
                """
            a.addButton(withTitle: "Allow")
            a.addButton(withTitle: "Don't Allow")
            let finish: (NSApplication.ModalResponse) -> Void = { [weak self] r in
                guard let self else { return }
                let ok = r == .alertFirstButtonReturn
                if ok { UserDefaults.standard.set(self.allowed + [target.id], forKey: self.key) }
                let all = self.waiting.removeValue(forKey: target.id) ?? []
                all.forEach { $0(ok) }
            }
            if let window { a.beginSheetModal(for: window, completionHandler: finish) } else { finish(a.runModal()) }
        }
    }
}
