import AppKit
import ClaspCore
import WebKit

/// Clasp as a Mac app: one window with the same page as the web version, served from clasp://app/.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKUIDelegate, NSMenuDelegate {
    /// The vaults Clasp knows; tests (CLASP_DATA_DIR) keep their list in a file there, not in the app's settings.
    lazy var library: VaultLibrary = {
        let base = DataDir()
        let env = ProcessInfo.processInfo.environment
        let testing = env["CLASP_DATA_DIR"] != nil
        let library = VaultLibrary(defaultFolder: base.root,
                                   store: testing ? FileStore(url: base.root.appendingPathComponent(".vault-library.json")) : DefaultsStore())
        // Coming from a version before 0.4, which kept the vault in the real ~/Library/Application Support/Clasp:
        // the sandbox puts the default folder inside the app's container, where there is no vault. Point the
        // default vault at the old folder instead, so Clasp asks once to open it there (ensureAccess) rather
        // than greeting you as new. Only while the default is still the empty container folder.
        let legacy = Importer.legacyFolder.standardizedFileURL
        let current = library.vaults.first { $0.id == VaultLibrary.defaultID }
        if !testing || env["CLASP_LEGACY_DIR"] != nil,
           let current, current.bookmark == nil, current.url.standardizedFileURL.path == base.root.standardizedFileURL.path,
           legacy.path != base.root.standardizedFileURL.path,
           Importer.vaultFile(in: base.root) == nil, Importer.vaultFile(in: legacy) != nil {
            library.move(VaultLibrary.defaultID, to: legacy)
        }
        return library
    }()
    var data: DataDir { DataDir(root: library.current.url) }
    var settings: SettingsWindow?
    var vaultPicker: NSPopUpButton?
    var window: NSWindow!
    var web: WKWebView!
    var handler: SchemeHandler!
    var speech: Speech!

    func applicationDidFinishLaunching(_ note: Notification) {
        buildMenu()
        // In the sandbox: reopen the folders you chose before (their bookmarks), so every vault in the list can be read.
        for v in library.vaults { library.access(v.id) }
        speech = Speech(base: DataDir().speechModels) { text in
            Task { @MainActor in (NSApp.delegate as? AppDelegate)?.window.subtitle = text ?? "" }
        }
        handler = SchemeHandler(data: data, speech: speech)

        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(handler, forURLScheme: SchemeHandler.scheme)
        // Tells the page it runs inside the app: Ollama goes through the app, the microphone records MP4.
        cfg.userContentController.addUserScript(WKUserScript(
            source: "window.CLASP_APP = { version: \(Self.jsString(Self.version)) };",
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        cfg.preferences.isElementFullscreenEnabled = false
        cfg.mediaTypesRequiringUserActionForPlayback = []
        web = WKWebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = self
        web.uiDelegate = self
        web.allowsBackForwardNavigationGestures = false
        web.setValue(false, forKey: "drawsBackground")  // no white flash before the dark theme paints
        #if DEBUG
        web.isInspectable = true
        #endif

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 820),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "Clasp"
        addVaultPicker()
        window.minSize = NSSize(width: 520, height: 480)
        window.contentView = web
        window.backgroundColor = NSColor(srgbRed: 0x0f / 255, green: 0x0d / 255, blue: 0x10 / 255, alpha: 1)  // the page's dark background
        window.center()
        window.setFrameAutosaveName("Clasp")
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        updateTitle()
        ensureAccess(library.currentID) { [weak self] in
            guard let self else { return }
            self.handler.use(self.data)
            self.updateTitle()
            Importer(data: self.data, isDefault: self.library.currentID == VaultLibrary.defaultID).offerOnFirstLaunch(window: self.window) { [weak self] in
                self?.load()
            }
        }
        #if DEBUG
        Smoke.runIfAsked(web: web)
        #endif
    }

    func load() {
        web.load(URLRequest(url: SchemeHandler.home))
    }

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    static func jsString(_ s: String) -> String {
        String(data: try! JSONSerialization.data(withJSONObject: [s]), encoding: .utf8)!.dropFirst().dropLast().description
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }

    /// Lets a vault write that is already under way finish (a few seconds at most), so the last
    /// message reaches the disk. Never cancels: a cancelled quit would also stop a log out or restart.
    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard let handler, handler.writesInFlight > 0 else { return .terminateNow }
        var replied = false
        let reply: @MainActor () -> Void = {
            guard !replied else { return }
            replied = true
            app.reply(toApplicationShouldTerminate: true)
        }
        handler.whenWritesDone(reply)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { reply() }
        return .terminateLater
    }

    // MARK: Navigation: the page stays at clasp://app/; links open in the default browser.

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        if url.scheme == SchemeHandler.scheme && url.host == "app" { return decisionHandler(.allow) }
        if ["http", "https", "mailto", "tel"].contains(url.scheme ?? "") && action.navigationType == .linkActivated {
            NSWorkspace.shared.open(url)
        }
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, ["http", "https", "mailto"].contains(url.scheme ?? "") {
            NSWorkspace.shared.open(url)
        }
        return nil
    }

    /// A crashed page holds nothing decrypted any more: start again at the lock screen.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        load()
    }

    // MARK: Microphone and dialogs

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        let ours = origin.protocol == SchemeHandler.scheme && origin.host == "app" && type == .microphone
        if ours { Task { await speech.prepare() } }
        decisionHandler(ours ? .grant : .deny)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        let a = NSAlert()
        a.messageText = message
        a.beginSheetModal(for: window) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        let a = NSAlert()
        a.messageText = message
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: window) { completionHandler($0 == .alertFirstButtonReturn) }
    }

    // MARK: Vaults

    /// Opens another vault: lets saves under way finish, then reloads the page on the new folder,
    /// which drops everything decrypted from the old one, as Lock does.
    func openVault(_ id: String) {
        guard id != library.currentID || data.root.path != handler.data.root.path else { return }
        guard library.access(id) == .ok else {
            return requestAccess(id) { [weak self] granted in
                guard let self else { return }
                self.updateTitle()
                if granted { self.vaultsChanged(); self.openVault(id) }
            }
        }
        Task { @MainActor in
            _ = try? await web.callAsyncJavaScript(
                "if (typeof saveChain !== 'undefined') { try { await saveChain; } catch (e) {} }", contentWorld: .page)
            await withCheckedContinuation { c in handler.whenWritesDone { c.resume() } }
            library.access(id)
            library.select(id)
            handler.use(data)
            updateTitle()
            settings?.model.refresh()
            load()
        }
    }

    // MARK: Folder access in the App Sandbox

    /// Before a vault opens: when the sandbox keeps its folder closed (a vault from before the sandbox,
    /// or a folder added by an older version), asks once to choose it, or to start a new vault instead.
    func ensureAccess(_ id: String, then done: @escaping () -> Void) {
        guard library.access(id) == .needsPermission, let v = library.vaults.first(where: { $0.id == id }) else { return done() }
        let a = NSAlert()
        a.messageText = "Allow Clasp to open your vault"
        a.informativeText = "Clasp now runs in the macOS App Sandbox, which lets it open only folders you choose. "
            + "Your vault is still in \(Self.place(v.url)), and nothing has moved. Choose that folder in the next window to keep using it."
        a.addButton(withTitle: "Choose Folder…")
        a.addButton(withTitle: "Start a New Vault")
        a.beginSheetModal(for: window) { [weak self] resp in
            guard let self else { return }
            if resp == .alertFirstButtonReturn {
                self.requestAccess(id) { granted in
                    if granted { done() } else { self.ensureAccess(id, then: done) }
                }
            } else {
                // A new vault in the app's own container; the old folder and its files stay as they are.
                if id == VaultLibrary.defaultID { self.library.move(id, to: DataDir().root) } else { self.library.select(VaultLibrary.defaultID) }
                self.updateTitle()
                self.settings?.model.refresh()
                self.ensureAccess(self.library.currentID, then: done)
            }
        }
    }

    /// The Open panel on a vault's folder, so one click on Allow gives Clasp access; remembered as a bookmark.
    func requestAccess(_ id: String, then done: @escaping (Bool) -> Void) {
        guard let v = library.vaults.first(where: { $0.id == id }) else { return done(false) }
        let p = NSOpenPanel()
        p.message = "Choose the folder of “\(v.name)” so Clasp can open it: the folder that holds clasp.vault."
        p.prompt = "Allow"
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = false
        p.allowsMultipleSelection = false
        p.directoryURL = v.url
        p.beginSheetModal(for: settings?.window?.isVisible == true ? settings!.window! : window) { [weak self] resp in
            guard let self, resp == .OK, let url = p.url else { return done(false) }
            self.library.move(id, to: url)
            self.settings?.model.refresh()
            done(self.library.access(id) == .ok)
        }
    }

    /// "Application Support › Clasp": where a folder is, in the words Finder uses.
    static func place(_ url: URL) -> String {
        url.standardizedFileURL.pathComponents.suffix(2).joined(separator: " › ")
    }

    func vaultsChanged() {
        updateTitle()
        settings?.model.refresh()
        if handler.data.root.path != data.root.path { openVault(library.currentID) }
    }

    func updateTitle() {
        let many = library.vaults.count > 1
        let name = library.current.name
        window.title = many && name != "Clasp" ? "Clasp — \(name)" : "Clasp"
        guard let p = vaultPicker else { return }
        p.removeAllItems()
        for v in library.vaults {
            p.addItem(withTitle: v.name)
            p.lastItem?.representedObject = v.id
        }
        p.selectItem(at: library.vaults.firstIndex { $0.id == library.currentID } ?? 0)
        p.superview?.isHidden = !many
    }

    /// A vault menu in the title bar, shown once there is more than one vault.
    private func addVaultPicker() {
        let p = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 170, height: 22), pullsDown: false)
        p.controlSize = .small
        p.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        p.target = self
        p.action = #selector(pickVault(_:))
        p.toolTip = "Vault"
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 182, height: 28))
        p.frame.origin = NSPoint(x: 0, y: 3)
        box.addSubview(p)
        let acc = NSTitlebarAccessoryViewController()
        acc.view = box
        acc.layoutAttribute = .trailing
        window.addTitlebarAccessoryViewController(acc)
        vaultPicker = p
    }

    @objc func pickVault(_ sender: NSPopUpButton) {
        if let id = sender.selectedItem?.representedObject as? String { openVault(id) }
    }

    @objc func openVaultItem(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { openVault(id) }
    }

    @objc func addVault(_ sender: Any?) {
        chooseFolder(message: "Choose or create a folder for a vault. If it already holds clasp.vault, that vault opens; otherwise you create a new one there.") { [weak self] url in
            guard let self else { return }
            let e = self.library.add(folder: url)
            self.vaultsChanged()
            self.openVault(e.id)
        }
    }

    func chooseFolder(message: String, then done: @escaping (URL) -> Void) {
        let p = NSOpenPanel()
        p.message = message
        p.prompt = "Choose"
        p.canChooseDirectories = true
        p.canChooseFiles = true  // picking a .vault file means its folder
        p.canCreateDirectories = true
        p.allowsMultipleSelection = false
        p.beginSheetModal(for: settings?.window?.isVisible == true ? settings!.window! : window) { resp in
            guard resp == .OK, var url = p.url else { return }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue { url.deleteLastPathComponent() }
            done(url)
        }
    }

    @objc func showSettings(_ sender: Any?) {
        if settings == nil { settings = SettingsWindow(app: self) }
        settings?.model.refresh()
        settings?.showWindow(nil)
        settings?.window?.makeKeyAndOrderFront(nil)
    }

    private func openVaultMenu() -> NSMenuItem {
        let m = NSMenu(title: "Open Vault")
        m.delegate = self
        let host = NSMenuItem(title: "Open Vault", action: nil, keyEquivalent: "")
        host.submenu = m
        return host
    }

    // MARK: Menu

    @objc func lock(_ sender: Any?) {
        web.evaluateJavaScript("typeof lockNow === 'function' && state ? lockNow() : location.reload()", completionHandler: nil)
    }

    @objc func importVault(_ sender: Any?) {
        Importer(data: data, isDefault: library.currentID == VaultLibrary.defaultID).chooseAndImport(window: window) { [weak self] in self?.load() }
    }

    @objc func showData(_ sender: Any?) {
        NSWorkspace.shared.activateFileViewerSelecting([data.root])
    }

    @objc func zoomIn(_ sender: Any?) { web.pageZoom = min(web.pageZoom + 0.1, 2.5) }
    @objc func zoomOut(_ sender: Any?) { web.pageZoom = max(web.pageZoom - 0.1, 0.6) }
    @objc func zoomReset(_ sender: Any?) { web.pageZoom = 1 }

    /// File → Open Vault lists the vaults each time it opens, with a check at the open one.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu.title == "Open Vault" else { return }
        menu.removeAllItems()
        for (i, v) in library.vaults.enumerated() {
            let it = NSMenuItem(title: v.name, action: #selector(openVaultItem(_:)), keyEquivalent: i < 9 ? "\(i + 1)" : "")
            it.keyEquivalentModifierMask = [.command, .option]
            it.representedObject = v.id
            it.state = v.id == library.currentID ? .on : .off
            it.toolTip = v.path
            menu.addItem(it)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Manage Vaults…", action: #selector(showSettings(_:)), keyEquivalent: ""))
    }

    private func buildMenu() {
        let main = NSMenu()
        func menu(_ title: String, _ items: [NSMenuItem]) {
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            let host = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            host.submenu = m
            main.addItem(host)
        }
        func item(_ t: String, _ a: Selector?, _ k: String = "", _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: k)
            i.keyEquivalentModifierMask = mods
            return i
        }
        menu("Clasp", [
            item("About Clasp", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            item("Settings…", #selector(showSettings(_:)), ","),
            .separator(),
            item("Hide Clasp", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit Clasp", #selector(NSApplication.terminate(_:)), "q"),
        ])
        menu("File", [
            item("Lock", #selector(lock(_:)), "l"),
            .separator(),
            openVaultMenu(),
            item("Add Vault…", #selector(addVault(_:))),
            item("Import Vault…", #selector(importVault(_:))),
            item("Show Vault Folder in Finder", #selector(showData(_:))),
            .separator(),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w"),
        ])
        menu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "Z"),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        menu("View", [
            item("Actual Size", #selector(zoomReset(_:)), "0"),
            item("Zoom In", #selector(zoomIn(_:)), "+"),
            item("Zoom Out", #selector(zoomOut(_:)), "-"),
            .separator(),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ])
        let win = NSMenu(title: "Window")
        win.addItem(item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"))
        win.addItem(item("Zoom", #selector(NSWindow.performZoom(_:))))
        let winHost = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        winHost.submenu = win
        main.addItem(winHost)
        NSApp.windowsMenu = win
        NSApp.mainMenu = main
    }
}
