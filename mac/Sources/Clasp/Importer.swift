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

    /// With no vault yet: start a new one, or import an existing one first.
    func offerOnFirstLaunch(window: NSWindow, then done: @escaping () -> Void) {
        guard isDefault, Self.vaultFile(in: data.vault) == nil, ProcessInfo.processInfo.environment["CLASP_SMOKE"] == nil else { return done() }
        let a = NSAlert()
        a.messageText = "Welcome to Clasp"
        a.informativeText = """
            There is no vault in \((data.root.path as NSString).abbreviatingWithTildeInPath) yet. \
            Start a new one, or import a vault you already have (it is copied; the original is not changed).
            """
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

    /// File → Import Vault…: pick any .vault file; the current one is kept as a .bak copy.
    func chooseAndImport(window: NSWindow, then done: @escaping () -> Void, cancelled: @escaping () -> Void = {}) {
        let p = NSOpenPanel()
        p.message = "Choose a Clasp vault file (clasp.vault or couch.vault). It is copied; the original is not changed."
        p.allowsMultipleSelection = false
        p.canChooseDirectories = false
        p.beginSheetModal(for: window) { resp in
            guard resp == .OK, let src = p.url else { return cancelled() }
            guard let d = try? Data(contentsOf: src), VaultStore.valid(d) else {
                let a = NSAlert()
                a.messageText = "That file is not a Clasp vault."
                a.beginSheetModal(for: window) { _ in cancelled() }
                return
            }
            let confirm = NSAlert()
            confirm.messageText = "Replace the vault in Clasp with this one?"
            confirm.informativeText = Self.vaultFile(in: data.vault) == nil ? "" :
                "The vault Clasp has now is kept next to it as a .bak file. Anything unsaved in the open window is lost."
            confirm.addButton(withTitle: "Replace")
            confirm.addButton(withTitle: "Cancel")
            confirm.beginSheetModal(for: window) { r in
                guard r == .alertFirstButtonReturn else { return cancelled() }
                report(window: window) { try copyIn(vault: src) }
                done()
            }
        }
    }

    private func copyIn(vault src: URL) throws {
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
        // From a vault/ folder next to server.py: bring the files older versions kept beside server.py.
        guard src.deletingLastPathComponent().lastPathComponent == "vault" else { return }
        let web = src.deletingLastPathComponent().deletingLastPathComponent()
        // names.local.txt and settings.local.json are not brought along: that vault read them in when it was
        // last unlocked, and a plain-text copy of the names is better left behind.
        for (from, to) in [(".env", data.env)] {
            let f = web.appendingPathComponent(from)
            // In the sandbox only the chosen vault file may be read, so these are brought along where allowed.
            if fm.fileExists(atPath: f.path) && !fm.fileExists(atPath: to.path), (try? fm.copyItem(at: f, to: to)) != nil {
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: to.path)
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
