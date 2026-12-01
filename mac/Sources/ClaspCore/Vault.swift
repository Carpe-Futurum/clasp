import CryptoKit
import Foundation

/// The encrypted vault on disk, as server.py keeps it: one opaque JSON blob, written atomically,
/// with the previous save in `<name>.bak` and one copy per day (the state before that day's first
/// save) for 14 days. Every write names the version it replaces (`If-Match`), so a second window
/// cannot silently overwrite the first. This code never sees a password or a key.
public actor VaultStore {
    public enum WriteError: Error, Equatable { case invalid, tooLarge, conflict }

    public static let maxBytes = 64 << 20
    public static let snapshots = 14

    public let dir: URL
    /// Couch was this project's earlier name: a vault made then keeps its file name.
    public var name: String {
        FileManager.default.fileExists(atPath: dir.appendingPathComponent("couch.vault").path) ? "couch.vault" : "clasp.vault"
    }
    public var file: URL { dir.appendingPathComponent(name) }
    var backup: URL { dir.appendingPathComponent(name + ".bak") }
    private let today: () -> Date

    public init(dir: URL, today: @escaping () -> Date = Date.init) {
        self.dir = dir
        self.today = today
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)  // also a folder made before
    }

    public static func etag(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public func exists() -> Bool { FileManager.default.fileExists(atPath: file.path) }

    /// The vault and its version, or nil when there is none yet.
    public func read() -> (data: Data, etag: String)? {
        guard let d = try? Data(contentsOf: file) else { return nil }
        return (d, Self.etag(d))
    }

    func rev() -> String { read()?.etag ?? "none" }

    public static func valid(_ body: Data) -> Bool {
        guard let j = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
        return (j["v"] as? Int) == 1 && ["salt", "iv", "ct"].allSatisfy { j[$0] is String }
    }

    /// Replaces the vault. `ifMatch` is the version the page last read or wrote ("none" for a new
    /// vault). `rekey` (password changed) drops the older copies, which still open with the old password.
    @discardableResult
    public func write(_ body: Data, ifMatch: String, rekey: Bool) throws -> String {
        guard !body.isEmpty, body.count <= Self.maxBytes else { throw WriteError.tooLarge }
        guard Self.valid(body) else { throw WriteError.invalid }
        guard ifMatch.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) == rev() else { throw WriteError.conflict }
        let fm = FileManager.default
        let tmp = dir.appendingPathComponent(".tmp-\(UUID().uuidString)")
        guard fm.createFile(atPath: tmp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        do {
            let h = try FileHandle(forWritingTo: tmp)
            try h.write(contentsOf: body)
            try h.synchronize()
            try h.close()
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
        let target = file
        if fm.fileExists(atPath: target.path) && !rekey {
            try copy(target, to: backup)  // previous version, one step back
            let day = dir.appendingPathComponent("\(name).\(Self.day(today()))")
            if !fm.fileExists(atPath: day.path) {  // the state before today's first save
                try copy(target, to: day)
                for old in snapshotFiles().dropLast(Self.snapshots) { try? fm.removeItem(at: old) }
            }
        }
        // rename(2) replaces atomically: the vault is never half-written.
        guard rename(tmp.path, target.path) == 0 else {
            try? fm.removeItem(at: tmp)
            throw CocoaError(.fileWriteUnknown)
        }
        if rekey {
            for old in [backup] + snapshotFiles() { try? fm.removeItem(at: old) }
        }
        return Self.etag(body)
    }

    /// Daily copies, oldest first.
    public func snapshotFiles() -> [URL] {
        let n = name
        let pattern = try! NSRegularExpression(pattern: "^" + NSRegularExpression.escapedPattern(for: n) + "\\.\\d{4}-\\d{2}-\\d{2}$")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { pattern.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }
            .sorted().map { dir.appendingPathComponent($0) }
    }

    private func copy(_ src: URL, to dst: URL) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: dst)
        try fm.copyItem(at: src, to: dst)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
    }

    static func day(_ d: Date) -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }
}
