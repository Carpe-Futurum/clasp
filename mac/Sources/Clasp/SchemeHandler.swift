import AppKit
import ClaspCore
import Foundation
import WebKit

/// Serves the page and its API at clasp://app/ inside the web view: the work server.py does in the
/// web version, without opening a network port. Only this app's own web view can reach it, so the
/// web version's access token, Host and Origin checks have nothing left to guard.
@MainActor
final class SchemeHandler: NSObject, WKURLSchemeHandler {
    nonisolated static let scheme = "clasp"
    nonisolated static let home = URL(string: "clasp://app/")!

    /// The open vault's folder. Changed only by AppDelegate.openVault, between page loads.
    private(set) var data: DataDir
    private(set) var vault: VaultStore
    let speech: Speech
    let ollama = Streamer(timeout: 900)  // a large model can take minutes to load
    private var live: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// Vault writes under way, so quitting can wait for them.
    private(set) var writesInFlight = 0
    private var writesDone: [() -> Void] = []

    func whenWritesDone(_ f: @escaping () -> Void) {
        if writesInFlight == 0 { f() } else { writesDone.append(f) }
    }

    init(data: DataDir, speech: Speech) {
        self.data = data
        self.vault = VaultStore(dir: data.vault)
        self.speech = speech
    }

    func use(_ data: DataDir) {
        self.data = data
        self.vault = VaultStore(dir: data.vault)
    }

    /// One response, ended once. Every call is a no-op after the page has cancelled the request:
    /// WebKit raises an exception when a stopped task is written to.
    final class Reply {
        let task: WKURLSchemeTask
        let url: URL
        weak var handler: SchemeHandler?
        private var done = false
        private var started = false
        init(_ task: WKURLSchemeTask, _ handler: SchemeHandler) {
            self.task = task
            self.url = task.request.url ?? SchemeHandler.home
            self.handler = handler
        }

        @MainActor var alive: Bool { !done && handler?.live[ObjectIdentifier(task)] != nil }

        @MainActor func head(_ status: Int, _ type: String? = nil, _ extra: [String: String] = [:]) {
            guard alive, !started else { return }
            started = true
            var h = ["Cache-Control": "no-store", "X-Content-Type-Options": "nosniff"]
            if let type { h["Content-Type"] = type }
            h.merge(extra) { $1 }
            task.didReceive(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: h)!)
        }

        @MainActor @discardableResult func body(_ d: Data) -> Bool {
            guard alive else { return false }
            if !d.isEmpty { task.didReceive(d) }
            return true
        }

        @MainActor func finish() {
            guard alive else { return }
            done = true
            task.didFinish()
            handler?.live[ObjectIdentifier(task)] = nil
        }

        @MainActor func send(_ status: Int, _ d: Data = Data(), _ type: String = "application/octet-stream", _ extra: [String: String] = [:]) {
            head(status, type, extra.merging(["Content-Length": String(d.count)]) { $1 })
            body(d)
            finish()
        }

        @MainActor func error(_ status: Int, _ message: String) {
            if started { return finish() }
            send(status, try! JSONSerialization.data(withJSONObject: ["error": message]), "application/json")
        }
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let reply = Reply(task, self)
        let req = task.request
        let id = ObjectIdentifier(task)
        live[id] = Task { @MainActor [weak self] in
            await self?.route(req, reply)
            reply.finish()
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        live.removeValue(forKey: ObjectIdentifier(task))?.cancel()
    }

    private func route(_ req: URLRequest, _ r: Reply) async {
        guard let url = req.url, url.host == "app" else { return r.send(404) }
        let method = req.httpMethod ?? "GET"
        let path = url.path.isEmpty ? "/" : url.path
        switch (method, path) {
        case ("GET", "/"), ("GET", "/index.html"):
            guard let page = Self.page() else { return r.send(500) }
            r.send(200, page, "text/html; charset=utf-8")
        case ("GET", "/vault"):
            if let v = await vault.read() {
                r.send(200, v.data, "application/json", ["ETag": "\"\(v.etag)\""])
            } else {
                r.send(404)
            }
        case ("PUT", "/vault"):
            guard let body = req.httpBody, !body.isEmpty, body.count <= VaultStore.maxBytes else { return r.send(413) }
            writesInFlight += 1
            defer {
                writesInFlight -= 1
                if writesInFlight == 0 { writesDone.forEach { $0() }; writesDone = [] }
            }
            do {
                let tag = try await vault.write(body, ifMatch: req.value(forHTTPHeaderField: "If-Match") ?? "",
                                                rekey: req.value(forHTTPHeaderField: "X-Couch-Rekey") == "1")
                r.send(204, Data(), "application/octet-stream", ["ETag": "\"\(tag)\""])
                PlainCopies.shared.didSaveVault()
            } catch VaultStore.WriteError.conflict {
                r.send(409)
            } catch VaultStore.WriteError.invalid {
                r.send(400)
            } catch VaultStore.WriteError.tooLarge {
                r.send(413)
            } catch {
                r.error(500, "The vault could not be written: \(error.localizedDescription)")
            }
        case ("GET", "/local-names"), ("GET", "/local-settings"):
            // Personal defaults: name-filter rules and settings, kept outside the vault.
            let (file, type) = path == "/local-names" ? (data.localNames, "text/plain; charset=utf-8") : (data.localSettings, "application/json")
            if let d = try? Data(contentsOf: file) {
                PlainCopies.shared.didServe(file)
                r.send(200, d, type)
            } else {
                r.send(404)
            }
        case ("POST", "/api/chat"):
            await chat(req, r)
        case ("POST", "/api/transcribe"):
            await transcribe(req, r)
        case (_, let p) where p.hasPrefix("/ollama/"):
            await proxyOllama(req, String(p.dropFirst("/ollama".count)), r)
        default:
            r.send(404)
        }
    }

    /// The page: index.html from the app bundle (CLASP_PAGE points a debug build at a working copy).
    static func page() -> Data? {
        #if DEBUG
        if let p = ProcessInfo.processInfo.environment["CLASP_PAGE"], let d = try? Data(contentsOf: URL(fileURLWithPath: p)) { return d }
        #endif
        return Bundle.main.url(forResource: "index", withExtension: "html").flatMap { try? Data(contentsOf: $0) }
    }

    private func chat(_ req: URLRequest, _ r: Reply) async {
        guard let body = req.httpBody, body.count <= VaultStore.maxBytes, let chat = ChatRequest(json: body) else { return r.send(400) }
        // Read .env on every turn, like a restart of server.py would, so an edited key applies at once.
        let env = Env(file: data.env)
        // Nothing goes to a cloud provider before you have allowed that provider once.
        if let target = ProviderConsent.target(provider: chat.provider, baseUrl: chat.baseUrl, env: env),
           !(await ProviderConsent.shared.ask(target, window: (NSApp.delegate as? AppDelegate)?.window)) {
            r.head(200, "application/x-ndjson")
            let line = try! JSONSerialization.data(withJSONObject: ["error": "Not sent: you haven't allowed Clasp to send to \(target.name). You can allow it the next time Clasp asks; it asks again with your next message."])
            r.body(line + Data("\n".utf8))
            return r.finish()
        }
        let proxy = ChatProxy(env: env)
        r.head(200, "application/x-ndjson")
        await proxy.run(chat) { obj in
            guard let line = try? JSONSerialization.data(withJSONObject: obj) else { return true }
            return await MainActor.run { r.body(line + Data("\n".utf8)) }
        }
    }

    private func transcribe(_ req: URLRequest, _ r: Reply) async {
        guard let audio = req.httpBody, !audio.isEmpty else { return r.send(413) }
        guard audio.count <= Speech.maxBytes else { return r.send(413) }
        do {
            let (text, language) = try await speech.transcribe(audio)
            r.send(200, try! JSONSerialization.data(withJSONObject: ["text": text, "language": language]), "application/json")
        } catch let e as Speech.Failure {
            r.error(e.status, e.message)
        } catch is CancellationError {
            return
        } catch {
            r.error(500, "Speech could not be turned into text (\(error.localizedDescription)).")
        }
    }

    /// Ollama, through the app: the page cannot reach http://localhost:11434 from clasp:// itself.
    private func proxyOllama(_ req: URLRequest, _ path: String, _ r: Reply) async {
        guard path.hasPrefix("/api/"), var comps = URLComponents(string: "http://127.0.0.1:11434" + path) else { return r.send(404) }
        comps.query = req.url?.query
        var out = URLRequest(url: comps.url!)
        out.httpMethod = req.httpMethod
        out.httpBody = req.httpBody
        out.setValue(req.value(forHTTPHeaderField: "Content-Type") ?? "application/json", forHTTPHeaderField: "Content-Type")
        do {
            for try await ev in ollama.stream(out) {
                switch ev {
                case .response(let h):
                    r.head(h.statusCode, h.value(forHTTPHeaderField: "Content-Type") ?? "application/json")
                case .data(let d):
                    if !r.body(d) { return }
                }
            }
        } catch {
            if r.alive { r.error(502, "Ollama is not reachable at localhost:11434.") }
        }
    }
}
