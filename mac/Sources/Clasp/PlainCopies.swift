import ClaspCore
import Foundation

/// names.local.txt and settings.local.json: defaults that older versions kept as plain text beside the vault.
/// The page reads each into the vault once, when the vault is unlocked. Once the vault has been saved after
/// that, the copy on disk is no longer needed, and Settings offers to move it to the Trash. Clasp never
/// removes one on its own.
final class PlainCopies: @unchecked Sendable {
    static let shared = PlainCopies()
    static let changed = Notification.Name("ClaspPlainCopiesChanged")

    struct Copy: Identifiable {
        let id: String
        let title: String
        let url: URL
        /// Read into the vault in this run, and the vault saved since.
        let inVault: Bool
    }

    private let lock = NSLock()
    private var served = Set<String>()
    private var saved = Set<String>()

    /// The page fetched this file (GET /local-names or /local-settings).
    func didServe(_ url: URL) {
        lock.withLock { _ = served.insert(url.standardizedFileURL.path) }
    }

    /// The vault was written: everything the page read before is in it now.
    func didSaveVault() {
        let grew = lock.withLock {
            let before = saved.count
            saved.formUnion(served)
            return saved.count != before
        }
        if grew { DispatchQueue.main.async { NotificationCenter.default.post(name: Self.changed, object: nil) } }
    }

    func copies(in data: DataDir) -> [Copy] {
        [(data.localNames, "Filtered names"), (data.localSettings, "Crisis contacts")].compactMap { url, title in
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let path = url.standardizedFileURL.path
            return Copy(id: path, title: title, url: url, inVault: lock.withLock { saved.contains(path) })
        }
    }

    func trash(_ copy: Copy) throws {
        try FileManager.default.trashItem(at: copy.url, resultingItemURL: nil)
    }
}
