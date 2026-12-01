import Foundation

/// Where Clasp keeps your files: the same folder the web version (server.py) uses on macOS,
/// ~/Library/Application Support/Clasp, with the vault and .env, names.local.txt and
/// settings.local.json side by side. App and web version share it; every save names the version it
/// replaces, so neither overwrites the other.
public struct DataDir {
    public let root: URL

    /// `CLASP_DATA_DIR` overrides the default (used by tests, never needed otherwise).
    public init(root: URL? = nil) {
        if let root {
            self.root = root
        } else if let env = ProcessInfo.processInfo.environment["CLASP_DATA_DIR"], !env.isEmpty {
            self.root = URL(fileURLWithPath: (env as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            self.root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Clasp", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: self.root.path)  // also a folder made before
    }

    public var vault: URL { root }
    public var env: URL { root.appendingPathComponent(".env") }
    public var localNames: URL { root.appendingPathComponent("names.local.txt") }
    public var localSettings: URL { root.appendingPathComponent("settings.local.json") }
    /// Downloaded speech models: re-creatable, so in Caches (kept out of backups), not next to the vault.
    /// A test data folder gets its own `speech` folder.
    public var speechModels: URL {
        if ProcessInfo.processInfo.environment["CLASP_DATA_DIR"] != nil { return root.appendingPathComponent("speech", isDirectory: true) }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("nl.carpefuturum.clasp/speech", isDirectory: true)
    }
}

/// Fallback API keys from .env; the process environment only fills what .env leaves out.
public struct Env {
    public let values: [String: String]

    public init(file: URL, process: [String: String] = ProcessInfo.processInfo.environment) {
        var out: [String: String] = [:]
        // It holds API keys: readable by you only, also when made by hand.
        if let mode = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.posixPermissions] as? Int, mode & 0o077 != 0 {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        if let text = try? String(contentsOf: file, encoding: .utf8) {
            for line in text.components(separatedBy: .newlines) where line.contains("=") && !line.trimmingCharacters(in: .whitespaces).hasPrefix("#") {
                let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                out[parts[0].trimmingCharacters(in: .whitespaces)] = parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        for k in ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "OPENAI_BASE_URL"] where (out[k] ?? "").isEmpty {
            if let v = process[k], !v.isEmpty { out[k] = v }
        }
        values = out
    }

    public subscript(_ k: String) -> String { values[k] ?? "" }

    public var openAIBase: String { values["OPENAI_BASE_URL"].flatMap { $0.isEmpty ? nil : $0 } ?? "https://api.openai.com/v1" }
    public var openAITarget: BaseURL? { try? BaseURL(openAIBase) }
}
