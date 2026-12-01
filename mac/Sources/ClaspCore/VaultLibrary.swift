import Foundation

/// The vaults Clasp knows about. Each vault is a folder, like `server.py --vault-dir <folder>`:
/// the vault file (clasp.vault, or couch.vault from the Couch days) with its .bak and daily copies,
/// and that vault's own .env, names.local.txt and settings.local.json. The first entry is the default
/// folder, the one server.py also uses when given no --vault-dir.
///
/// The list only points at folders. Removing an entry never deletes anything on disk.
public struct VaultEntry: Codable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var path: String
    public var url: URL { URL(fileURLWithPath: path, isDirectory: true) }

    public init(id: String = UUID().uuidString, name: String, path: String) {
        self.id = id
        self.name = name
        self.path = path
    }
}

/// Where the list is kept: UserDefaults in the app, a JSON file in tests.
public protocol LibraryStore {
    func load() -> Data?
    func save(_ data: Data)
}

public struct DefaultsStore: LibraryStore {
    let key = "vaultLibrary"
    public init() {}
    public func load() -> Data? { UserDefaults.standard.data(forKey: key) }
    public func save(_ data: Data) { UserDefaults.standard.set(data, forKey: key) }
}

public struct FileStore: LibraryStore {
    let url: URL
    public init(url: URL) { self.url = url }
    public func load() -> Data? { try? Data(contentsOf: url) }
    public func save(_ data: Data) { try? data.write(to: url, options: .atomic) }
}

public final class VaultLibrary {
    public static let defaultID = "default"

    private struct Saved: Codable {
        var vaults: [VaultEntry]
        var current: String
    }

    public private(set) var vaults: [VaultEntry]
    public private(set) var currentID: String
    private let store: LibraryStore
    private let defaultFolder: URL

    /// `defaultFolder` is ~/Library/Application Support/Clasp (or CLASP_DATA_DIR in tests). It is always
    /// in the list, first, and cannot be removed; its folder can be changed.
    public init(defaultFolder: URL, store: LibraryStore) {
        self.store = store
        self.defaultFolder = defaultFolder
        var saved = store.load().flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
            ?? Saved(vaults: [], current: Self.defaultID)
        if !saved.vaults.contains(where: { $0.id == Self.defaultID }) {
            saved.vaults.insert(VaultEntry(id: Self.defaultID, name: "Clasp", path: defaultFolder.path), at: 0)
        }
        vaults = saved.vaults
        currentID = saved.vaults.contains { $0.id == saved.current } ? saved.current : Self.defaultID
    }

    public var current: VaultEntry { vaults.first { $0.id == currentID } ?? vaults[0] }

    private func persist() {
        if let d = try? JSONEncoder().encode(Saved(vaults: vaults, current: currentID)) { store.save(d) }
    }

    /// Adds a folder (or returns the entry that already points at it).
    @discardableResult
    public func add(folder: URL, name: String? = nil) -> VaultEntry {
        let path = folder.standardizedFileURL.path
        if let existing = vaults.first(where: { URL(fileURLWithPath: $0.path).standardizedFileURL.path == path }) { return existing }
        let e = VaultEntry(name: Self.uniqueName(name ?? folder.lastPathComponent, in: vaults), path: path)
        vaults.append(e)
        persist()
        return e
    }

    public func rename(_ id: String, to name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, let i = vaults.firstIndex(where: { $0.id == id }) else { return }
        vaults[i].name = n
        persist()
    }

    /// Points an entry at another folder. The files in the old folder stay where they are.
    public func move(_ id: String, to folder: URL) {
        guard let i = vaults.firstIndex(where: { $0.id == id }) else { return }
        vaults[i].path = folder.standardizedFileURL.path
        persist()
    }

    /// Removes an entry from the list. Never touches its files. The default entry stays.
    public func remove(_ id: String) {
        guard id != Self.defaultID else { return }
        vaults.removeAll { $0.id == id }
        if currentID == id { currentID = Self.defaultID }
        persist()
    }

    public func select(_ id: String) {
        guard vaults.contains(where: { $0.id == id }) else { return }
        currentID = id
        persist()
    }

    public var defaultPath: String { defaultFolder.path }

    static func uniqueName(_ base: String, in vaults: [VaultEntry]) -> String {
        let names = Set(vaults.map(\.name))
        if !names.contains(base) { return base }
        var n = 2
        while names.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }
}

extension Env {
    /// The fallback keys Settings edits, in this order.
    public static let editable = ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "OPENAI_BASE_URL"]

    /// Sets or removes (nil or empty) keys in a .env file, keeping every other line as it is.
    /// The file is written atomically with owner-only permissions. Values are never logged.
    public static func update(file: URL, _ changes: [String: String?]) throws {
        var lines = (try? String(contentsOf: file, encoding: .utf8))?.components(separatedBy: "\n") ?? []
        if lines.last == "" { lines.removeLast() }
        var pending = changes
        var out: [String] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.hasPrefix("#"), let eq = line.firstIndex(of: "=") {
                let k = line[..<eq].trimmingCharacters(in: .whitespaces)
                if let change = pending[k] {
                    pending[k] = nil
                    if let v = change?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { out.append("\(k)=\(v)") }
                    continue
                }
            }
            out.append(line)
        }
        for k in editable where pending[k] != nil {
            if let v = pending[k]??.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { out.append("\(k)=\(v)") }
        }
        let text = out.isEmpty ? "" : out.joined(separator: "\n") + "\n"
        let fm = FileManager.default
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tmp = file.deletingLastPathComponent().appendingPathComponent(".tmp-env-\(UUID().uuidString)")
        guard fm.createFile(atPath: tmp.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(tmp.path, file.path) == 0 else {
            try? fm.removeItem(at: tmp)
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
