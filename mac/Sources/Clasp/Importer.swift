import AppKit
import ClaspCore
import UniformTypeIdentifiers

/// Brings in a vault file from elsewhere: an older copy, another Mac, or a vault/ folder next to
/// server.py where older web versions kept it. The app and the web version normally share one data
/// folder (see DataDir), so this is rarely needed. The source is only read: it is copied.
@MainActor
struct Importer {
    let data: DataDir
    /// The default folder gets the welcome on first launch; a vault folder added later simply shows Create.
    var isDefault = true

    static func vaultFile(in dir: URL) -> URL? {
        ["couch.vault", "clasp.vault"].map { dir.appendingPathComponent($0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Where Clasp kept its data before 0.4, outside the sandbox: the real ~/Library/Application Support/Clasp,
    /// not the one inside the app's container. `CLASP_LEGACY_DIR` points it elsewhere (tests).
    static var legacyFolder: URL {
        if let env = ProcessInfo.processInfo.environment["CLASP_LEGACY_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath, isDirectory: true)
        }
        return URL(fileURLWithPath: realHome, isDirectory: true)
            .appendingPathComponent("Library/Application Support/Clasp", isDirectory: true)
    }

    /// With no vault yet: start a new one, or import an existing one first. A vault from before 0.4 never
    /// gets here: the default vault then points at its old folder (see AppDelegate.library).
    func offerOnFirstLaunch(window: NSWindow, then done: @escaping () -> Void) {
        guard isDefault, Self.vaultFile(in: data.vault) == nil, ProcessInfo.processInfo.environment["CLASP_SMOKE"] == nil else { return done() }
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["CLASP_TEST_IMPORT"] {
            return importPicked(URL(fileURLWithPath: path), window: window, then: done, cancelled: done)
        }
        #endif
        let a = NSAlert()
        a.messageText = "Welcome to Clasp"
        a.informativeText = "Start a new vault, or import one you already have (it is copied; the original is not changed)."
        a.addButton(withTitle: "Start New")
        a.addButton(withTitle: "Import…")
        a.beginSheetModal(for: window) { resp in
            if resp == .alertSecondButtonReturn {
                chooseAndImport(window: window, then: done, cancelled: done)
            } else {
                done()
            }
        }
    }

    /// The user's home folder; in the sandbox NSHomeDirectory() is the app's container instead.
    static var realHome: String { getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory() }

    /// File → Import Vault…: pick a .vault file, or the folder that holds one; the current vault is kept as a .bak copy.
    /// Choosing the folder also brings its API key file (.env) along, which the sandbox would not let a lone file do.
    func chooseAndImport(window: NSWindow, then done: @escaping () -> Void, cancelled: @escaping () -> Void = {}) {
        let p = NSOpenPanel()
        p.message = "Choose the folder that holds your Clasp vault, or the vault file itself (clasp.vault or couch.vault). It is copied; the original is not changed."
        p.prompt = "Copy In"
        p.allowsMultipleSelection = false
        p.canChooseDirectories = true
        p.canChooseFiles = true
        p.beginSheetModal(for: window) { resp in
            guard resp == .OK, let picked = p.url else { return cancelled() }
            importPicked(picked, window: window, then: done, cancelled: cancelled)
        }
    }

    /// The vault file or folder chosen in the panel (or, in a debug build, given in CLASP_TEST_IMPORT).
    func importPicked(_ picked: URL, window: NSWindow, then done: @escaping () -> Void, cancelled: @escaping () -> Void) {
        let isDir = (try? picked.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        guard let src = isDir ? Self.vaultFile(in: picked) : picked,
              let d = try? Data(contentsOf: src), VaultStore.valid(d) else {
            let a = NSAlert()
            a.messageText = isDir ? "There is no Clasp vault in that folder." : "That file is not a Clasp vault."
            a.informativeText = isDir ? "Look for the folder that holds clasp.vault or couch.vault." : ""
            a.beginSheetModal(for: window) { _ in cancelled() }
            return
        }
        let copy = { report(window: window) { try copyIn(vault: src, keysFrom: isDir ? picked : nil) }; done() }
        // Nothing to replace: no need to ask.
        guard Self.vaultFile(in: data.vault) != nil else { return copy() }
        let confirm = NSAlert()
        confirm.messageText = "Replace the vault in Clasp with this one?"
        confirm.informativeText = "The vault Clasp has now is kept next to it as a .bak file. Anything unsaved in the open window is lost."
        confirm.addButton(withTitle: "Replace")
        confirm.addButton(withTitle: "Cancel")
        confirm.beginSheetModal(for: window) { r in
            guard r == .alertFirstButtonReturn else { return cancelled() }
            copy()
        }
    }

    private func copyIn(vault src: URL, keysFrom folder: URL?) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: data.vault, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Keep the file name: a vault from the Couch days stays couch.vault.
        let name = src.lastPathComponent == "couch.vault" ? "couch.vault" : "clasp.vault"
        if let current = Self.vaultFile(in: data.vault) {
            let bak = current.appendingPathExtension("bak")
            try? fm.removeItem(at: bak)
            try fm.moveItem(at: current, to: bak)
        }
        let dst = data.vault.appendingPathComponent(name)
        try fm.copyItem(at: src, to: dst)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
        // The API key file: from the chosen folder, or from beside server.py when the vault came from the vault/
        // folder older web versions used. Never over one this vault folder already has.
        // names.local.txt and settings.local.json are not brought along: that vault read them in when it was
        // last unlocked, and a plain-text copy of the names is better left behind.
        let besideServer = src.deletingLastPathComponent().lastPathComponent == "vault"
            ? src.deletingLastPathComponent().deletingLastPathComponent() : nil
        for dir in [folder, besideServer].compactMap({ $0 }) {
            let f = dir.appendingPathComponent(".env")
            // In the sandbox a lone chosen file opens only itself, so this works for a chosen folder.
            if fm.fileExists(atPath: f.path) && !fm.fileExists(atPath: data.env.path), (try? fm.copyItem(at: f, to: data.env)) != nil {
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: data.env.path)
            }
        }
    }

    private func report(window: NSWindow, _ work: () throws -> Void) {
        do { try work() } catch {
            let a = NSAlert()
            a.messageText = "The vault could not be imported."
            a.informativeText = error.localizedDescription
            a.beginSheetModal(for: window)
        }
    }
}
