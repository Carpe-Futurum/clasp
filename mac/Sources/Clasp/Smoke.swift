#if DEBUG
import AppKit
import WebKit

/// Debug builds only: CLASP_SMOKE=<file.js> runs that script in the page once it has loaded
/// (an async function body; its return value is printed as JSON), then quits. Release builds
/// have no way to run outside script in the page.
/// CLASP_SMOKE_HOLD=1 keeps the app open after the script, until killed (for screenshots);
/// CLASP_SMOKE_SETTINGS=<tab index> also opens Settings at that tab.
@MainActor
enum Smoke {
    private static var script: String?
    private static var observer: NSKeyValueObservation?

    /// Progress lines from the script: window.webkit.messageHandlers.smoke.postMessage(text).
    final class Log: NSObject, WKScriptMessageHandler {
        func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
            print("SMOKE-LOG \(m.body)")
            fflush(stdout)
        }
    }

    static func runIfAsked(web: WKWebView) {
        guard let path = ProcessInfo.processInfo.environment["CLASP_SMOKE"],
              let js = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        script = js
        web.configuration.userContentController.add(Log(), name: "smoke")
        observer = web.observe(\.isLoading, options: [.new]) { web, _ in
            Task { @MainActor in
                guard !web.isLoading, let js = script else { return }
                script = nil
                do {
                    let result = try await web.callAsyncJavaScript(js, contentWorld: .page)
                    let out = (result.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) })
                        .flatMap { String(data: $0, encoding: .utf8) } ?? "null"
                    print("SMOKE-RESULT " + out)
                    fflush(stdout)
                    // CLASP_SMOKE_SETTINGS=<tab index> then opens Settings at that tab (for screenshots).
                    if let tab = ProcessInfo.processInfo.environment["CLASP_SMOKE_SETTINGS"], let app = NSApp.delegate as? AppDelegate {
                        app.showSettings(nil)
                        app.settings?.tabs.selectedTabViewItemIndex = Int(tab) ?? 0
                    }
                    if ProcessInfo.processInfo.environment["CLASP_SMOKE_HOLD"] == nil { NSApp.terminate(nil) }
                } catch {
                    print("SMOKE-ERROR \(error)")
                    fflush(stdout)
                    exit(2)
                }
            }
        }
    }
}
#endif
