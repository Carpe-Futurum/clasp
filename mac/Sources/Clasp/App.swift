import AppKit
import ClaspCore
import WebKit

/// Clasp as a Mac app: one window with the same page as the web version, served from clasp://app/.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKUIDelegate {
    let data = DataDir()
    var window: NSWindow!
    var web: WKWebView!
    var handler: SchemeHandler!
    var speech: Speech!

    func applicationDidFinishLaunching(_ note: Notification) {
        buildMenu()
        speech = Speech(base: data.speechModels) { text in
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
        window.minSize = NSSize(width: 520, height: 480)
        window.contentView = web
        window.backgroundColor = NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.1, alpha: 1)
        window.center()
        window.setFrameAutosaveName("Clasp")
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        Importer(data: data).offerOnFirstLaunch(window: window) { [weak self] in
            self?.load()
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

    private var readyToQuit = false

    /// Waits (a few seconds at most) for saves still in flight, so the last message reaches the vault.
    /// The first request is cancelled and repeated once the page is done: waiting inside
    /// .terminateLater would block the run loop that the page's answer needs.
    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        if readyToQuit || web == nil { return .terminateNow }
        Task { @MainActor in
            for _ in 0..<25 {
                let pending = (try? await web.evaluateJavaScript("typeof pendingSaves === 'number' ? pendingSaves : 0")) as? Int ?? 0
                if pending == 0 { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            readyToQuit = true
            app.terminate(nil)
        }
        return .terminateCancel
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

    // MARK: Menu

    @objc func lock(_ sender: Any?) {
        web.evaluateJavaScript("typeof lockNow === 'function' && state ? lockNow() : location.reload()", completionHandler: nil)
    }

    @objc func importVault(_ sender: Any?) {
        Importer(data: data).chooseAndImport(window: window) { [weak self] in self?.load() }
    }

    @objc func showData(_ sender: Any?) {
        NSWorkspace.shared.activateFileViewerSelecting([data.root])
    }

    @objc func zoomIn(_ sender: Any?) { web.pageZoom = min(web.pageZoom + 0.1, 2.5) }
    @objc func zoomOut(_ sender: Any?) { web.pageZoom = max(web.pageZoom - 0.1, 0.6) }
    @objc func zoomReset(_ sender: Any?) { web.pageZoom = 1 }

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
            item("Hide Clasp", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit Clasp", #selector(NSApplication.terminate(_:)), "q"),
        ])
        menu("File", [
            item("Lock", #selector(lock(_:)), "l"),
            .separator(),
            item("Import Vault…", #selector(importVault(_:))),
            item("Show Data Folder in Finder", #selector(showData(_:))),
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
