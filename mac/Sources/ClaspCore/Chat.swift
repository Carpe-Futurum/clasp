import Foundation

/// /api/chat: one chat turn to an external model, streamed back as NDJSON lines in the shape
/// index.html reads ({"message": {"thinking"|"content"}}, {"tool_calls", "native"}, {"no_tools"},
/// {"error"}, {"done", "model"}). A port of server.py's stream_anthropic and stream_openai.
/// The page has already replaced protected names; nothing here is stored.
public struct ChatRequest {
    public let provider: String
    public let model: String
    public let system: String
    public let messages: [[String: Any]]
    public let tools: [[String: Any]]
    public let key: String
    public let baseUrl: String
    public let effort: String
    public let showThinking: Bool

    static let toolName = try! NSRegularExpression(pattern: "^[a-z_]{1,64}$")

    /// Validates the page's request like server.py does; nil means 400.
    public init?(json data: Data) {
        guard let r = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let provider = r["provider"] as? String, ["anthropic", "openai"].contains(provider),
              let model = r["model"] as? String, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let system = r["system"] as? String,
              let raw = r["messages"] as? [[String: Any]], !raw.isEmpty
        else { return nil }
        var msgs: [[String: Any]] = []
        for m in raw {
            var out: [String: Any] = [:]
            for k in ["role", "content", "tool_calls", "tool_call_id"] where m[k] != nil { out[k] = m[k] }
            guard let role = out["role"] as? String, ["user", "assistant", "tool"].contains(role) else { return nil }
            if let c = out["content"], !(c is NSNull), !(c is String), !((c as? [Any])?.allSatisfy { $0 is [String: Any] } ?? false) { return nil }
            if let tc = out["tool_calls"], !(tc is [Any]) { return nil }
            if let id = out["tool_call_id"], !(id is String) { return nil }
            if provider == "anthropic" {  // tool results travel inside user turns there
                guard role != "tool", let c = out["content"], !(c is NSNull) else { return nil }
            }
            msgs.append(out)
        }
        var tools: [[String: Any]] = []
        if let t = r["tools"], !(t is NSNull) {
            if let arr = t as? [Any], arr.isEmpty {
                // no tools
            } else {
                guard let arr = t as? [[String: Any]], arr.count <= 8 else { return nil }
                for d in arr {
                    guard let name = d["name"] as? String,
                          Self.toolName.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil,
                          let desc = d["description"] as? String, let params = d["parameters"] as? [String: Any]
                    else { return nil }
                    tools.append(["name": name, "description": desc, "parameters": params])
                }
            }
        }
        let key = r["key"] ?? ""
        let base = r["baseUrl"] ?? ""
        guard let key = (key is NSNull ? "" : key) as? String, let base = (base is NSNull ? "" : base) as? String else { return nil }
        self.provider = provider
        self.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.system = system
        self.messages = msgs
        self.tools = tools
        self.key = key
        self.baseUrl = base
        let e = r["effort"] as? String ?? ""
        self.effort = ["low", "medium", "high"].contains(e) ? e : "medium"
        self.showThinking = (r["showThinking"] as? Bool) ?? false
    }
}

/// Writes one NDJSON line to the page. Returns false once the page has stopped listening.
public typealias Emit = ([String: Any]) async -> Bool

/// A URLSession that never follows redirects: a redirect would carry the key to another host.
final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public final class ChatProxy {
    let env: Env
    let session: URLSession
    let anthropicURL: URL

    /// Claude 5 family: adaptive thinking, effort and server-side fallback. Other Claude models get a plain request.
    static let modernClaude = try! NSRegularExpression(pattern: "^claude-(opus|sonnet|haiku|fable|mythos)-5")

    public init(env: Env, anthropicURL: URL = URL(string: "https://api.anthropic.com/v1/messages")!) {
        self.env = env
        self.anthropicURL = anthropicURL
        let cfg = URLSessionConfiguration.ephemeral  // no cache, no cookies, nothing on disk
        cfg.timeoutIntervalForRequest = 300
        cfg.timeoutIntervalForResource = 3600
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        session = URLSession(configuration: cfg, delegate: NoRedirect(), delegateQueue: nil)
    }

    /// Runs one turn. Errors become an {"error"} line: the page never gets a silent, empty reply.
    public func run(_ req: ChatRequest, emit: @escaping Emit) async {
        do {
            if req.provider == "anthropic" {
                try await anthropic(req, emit: emit)
            } else {
                try await openai(req, emit: emit)
            }
        } catch is CancellationError {
            return  // the page stopped the turn
        } catch let e as URLError where e.code == .cancelled {
            return
        } catch {
            _ = await emit(["error": "Clasp error: \(error.localizedDescription)"])
        }
    }

    // MARK: Anthropic

    static func anthropicBody(_ req: ChatRequest) -> [String: Any] {
        var body: [String: Any] = ["model": req.model, "system": req.system, "messages": req.messages, "stream": true]
        if !req.tools.isEmpty {
            // Tool inputs here are a few words, so eager input streaming buys nothing; strict keeps them
            // schema-valid. The page runs the tools: they read the decrypted vault.
            body["tools"] = req.tools.map { ["name": $0["name"]!, "description": $0["description"]!, "input_schema": $0["parameters"]!, "strict": true] }
        }
        let m = req.model
        if modernClaude.firstMatch(in: m, range: NSRange(m.startIndex..., in: m)) != nil {
            body["max_tokens"] = 16000
            body["thinking"] = ["type": "adaptive", "display": req.showThinking ? "summarized" : "omitted"]
            body["output_config"] = ["effort": req.effort]
            body["cache_control"] = ["type": "ephemeral"]
            body["fallbacks"] = "default"
        } else {
            body["max_tokens"] = 4096  // within every older model's output limit, and plenty for a reply or notes
        }
        return body
    }

    func anthropic(_ req: ChatRequest, emit: @escaping Emit) async throws {
        let key = req.key.isEmpty ? env["ANTHROPIC_API_KEY"] : req.key
        if key.isEmpty {
            _ = await emit(["error": "No Anthropic API key: add one under Notes → Models and API keys, or ANTHROPIC_API_KEY in Clasp's .env file."])
            return
        }
        let body = Self.anthropicBody(req)
        var r = URLRequest(url: anthropicURL)
        r.httpMethod = "POST"
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        r.setValue(key, forHTTPHeaderField: "x-api-key")
        r.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        if body["fallbacks"] != nil { r.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta") }

        // Like the SDK: retry twice on overload, rate limits and dropped connections, before anything streamed.
        var attempt = 0
        var bytes: URLSession.AsyncBytes
        var http: HTTPURLResponse
        while true {
            do {
                let (b, resp) = try await session.bytes(for: r)
                bytes = b
                http = resp as! HTTPURLResponse
            } catch let e as URLError where e.code != .cancelled {
                if attempt < 2 { attempt += 1; try await Task.sleep(nanoseconds: UInt64(500_000_000 << attempt)); continue }
                _ = await emit(["error": "Cannot reach the Anthropic API (offline?)."])
                return
            }
            if http.statusCode == 200 { break }
            let text = try await Self.readAll(bytes, limit: 20000)
            let retryable = [408, 409, 429].contains(http.statusCode) || http.statusCode >= 500
            if retryable && attempt < 2 && http.value(forHTTPHeaderField: "x-should-retry") != "false" {
                attempt += 1
                let wait = Double(http.value(forHTTPHeaderField: "retry-after") ?? "").map { min($0, 20) } ?? 0.5 * Double(1 << attempt)
                try await Task.sleep(nanoseconds: UInt64(wait * 1e9))
                continue
            }
            let msg = Self.errorMessage(text)
            switch http.statusCode {
            case 429: _ = await emit(["error": "Anthropic rate limit reached; wait a moment and try again."])
            case 401: _ = await emit(["error": "The Anthropic API key was rejected."])
            default: _ = await emit(["error": "Anthropic API error \(http.statusCode): \(msg)"])
            }
            return
        }

        var blocks: [Int: [String: Any]] = [:]
        var partial: [Int: String] = [:]
        var model = req.model
        var stop: String?
        do {
            for try await line in bytes.lines {
                guard line.hasPrefix("data:") else { continue }
                let data = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                guard let ev = try? JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any] else { continue }
                let i = ev["index"] as? Int ?? 0
                switch ev["type"] as? String {
                case "message_start":
                    if let m = (ev["message"] as? [String: Any])?["model"] as? String { model = m }
                case "content_block_start":
                    blocks[i] = ev["content_block"] as? [String: Any] ?? [:]
                case "content_block_delta":
                    let d = ev["delta"] as? [String: Any] ?? [:]
                    var b = blocks[i] ?? [:]
                    switch d["type"] as? String {
                    case "thinking_delta":
                        let t = d["thinking"] as? String ?? ""
                        b["thinking"] = (b["thinking"] as? String ?? "") + t
                        if !(await emit(["message": ["thinking": t]])) { return }
                    case "text_delta":
                        let t = d["text"] as? String ?? ""
                        b["text"] = (b["text"] as? String ?? "") + t
                        if !(await emit(["message": ["content": t]])) { return }
                    case "signature_delta":
                        b["signature"] = d["signature"]
                    case "input_json_delta":
                        partial[i, default: ""] += d["partial_json"] as? String ?? ""
                    case "citations_delta":
                        if let c = d["citation"] { b["citations"] = ((b["citations"] as? [Any]) ?? []) + [c] }
                    default:
                        break
                    }
                    blocks[i] = b
                case "content_block_stop":
                    if let p = partial.removeValue(forKey: i) {
                        let input = p.isEmpty ? [:] : ((try? JSONSerialization.jsonObject(with: Data(p.utf8))) as? [String: Any] ?? [:])
                        blocks[i]?["input"] = input
                    }
                case "message_delta":
                    if let s = (ev["delta"] as? [String: Any])?["stop_reason"] as? String { stop = s }
                case "error":
                    let err = ev["error"] as? [String: Any] ?? [:]
                    let kind = err["type"] as? String ?? "error"
                    if kind == "overloaded_error" {
                        _ = await emit(["error": "Anthropic is overloaded right now; try again in a moment."])
                    } else {
                        _ = await emit(["error": "Anthropic API error: \(err["message"] as? String ?? kind)"])
                    }
                    return
                default:
                    break
                }
            }
        } catch let e as URLError where e.code != .cancelled {
            _ = await emit(["error": "The connection to the Anthropic API dropped (\(e.localizedDescription))."])
            return
        }
        let content = blocks.keys.sorted().map { Self.dropNulls(blocks[$0]!) }
        switch stop {
        case "refusal": _ = await emit(["error": "The model declined to answer this turn."])
        case "max_tokens": _ = await emit(["error": "The reply hit the length limit and was cut off."])
        case "tool_use":
            // The page runs the tools, then sends this whole assistant turn back unchanged: its
            // thinking blocks are only valid together with the tool calls they led to.
            let calls = content.filter { $0["type"] as? String == "tool_use" }.map {
                ["id": $0["id"] ?? "", "name": $0["name"] ?? "", "input": $0["input"] ?? [String: Any]()] as [String: Any]
            }
            _ = await emit(["tool_calls": calls, "native": content])
        default: break
        }
        _ = await emit(["done": true, "model": model])
    }

    /// The SDK's model_dump(exclude_none=True): drop null values, recursively.
    static func dropNulls(_ v: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (k, x) in v where !(x is NSNull) {
            if let d = x as? [String: Any] { out[k] = dropNulls(d) } else if let a = x as? [Any] {
                out[k] = a.filter { !($0 is NSNull) }.map { ($0 as? [String: Any]).map(dropNulls) ?? $0 }
            } else { out[k] = x }
        }
        return out
    }

    static func errorMessage(_ text: String) -> String {
        guard let j = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return String(text.prefix(500)) }
        if let e = j["error"] as? [String: Any], let m = e["message"] as? String { return m }
        if let e = j["error"] as? String { return e }
        if let m = j["message"] as? String { return m }
        return String(text.prefix(500))
    }

    static func readAll(_ bytes: URLSession.AsyncBytes, limit: Int) async throws -> String {
        var d = Data()
        for try await b in bytes {
            d.append(b)
            if d.count >= limit { break }
        }
        return String(decoding: d, as: UTF8.self)
    }

    // MARK: OpenAI-compatible

    func openai(_ req: ChatRequest, emit: @escaping Emit) async throws {
        let target: BaseURL
        do {
            target = try BaseURL(req.baseUrl)
            try target.checkTarget()
        } catch let e as BaseURL.Bad {
            _ = await emit(["error": e.message])
            return
        }
        let base = target.string
        guard let endpoint = URL(string: base + "/chat/completions") else {
            _ = await emit(["error": "That base URL cannot be used. Check it under Notes → Models and API keys."])
            return
        }
        var key = req.key
        if key.isEmpty && target == env.openAITarget {
            key = env["OPENAI_API_KEY"]  // the .env key only ever goes to its own base URL
        }
        var payload: [String: Any] = ["model": req.model, "stream": true,
                                      "messages": [["role": "system", "content": req.system]] + req.messages]
        if req.effort == "high" { payload["reasoning_effort"] = "high" }  // "Think" on; dropped again if the model rejects it
        if !req.tools.isEmpty { payload["tools"] = req.tools.map { ["type": "function", "function": $0] } }

        var bytes: URLSession.AsyncBytes
        var http: HTTPURLResponse
        while true {
            var r = URLRequest(url: endpoint)
            r.httpMethod = "POST"
            r.httpBody = try JSONSerialization.data(withJSONObject: payload)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            if !key.isEmpty { r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
            do {
                let (b, resp) = try await session.bytes(for: r)
                bytes = b
                http = resp as! HTTPURLResponse
            } catch let e as URLError where e.code != .cancelled {
                _ = await emit(["error": "Cannot reach \(base) (\(e.localizedDescription))."])
                return
            }
            if (200..<300).contains(http.statusCode) { break }
            let text = try await Self.readAll(bytes, limit: 500)
            if [400, 422].contains(http.statusCode) && (payload["reasoning_effort"] != nil || payload["tools"] != nil) {
                if payload["reasoning_effort"] != nil {
                    payload["reasoning_effort"] = nil  // not a reasoning model
                } else {
                    payload["tools"] = nil  // no tool support: the page falls back to plain-text look-ups
                    if !(await emit(["no_tools": true])) { return }
                }
                continue
            }
            var detail = Self.errorMessage(text)
            if (300..<400).contains(http.statusCode) {
                detail = "it redirects elsewhere; enter the final base URL"
            } else if [401, 403].contains(http.statusCode) && key.isEmpty {
                detail = "no API key was sent. Add one under Notes → Models and API keys (the key in .env is only used for \(env.openAIBase))."
            }
            _ = await emit(["error": "\(req.model) at \(base) answered \(http.statusCode): \(detail)"])
            return
        }

        var finish: String?
        var calls: [Int: (id: String, name: String, args: String)] = [:]
        do {
            for try await raw in bytes.lines {
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("data:") else { continue }
                let data = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if data == "[DONE]" { break }
                guard let j = try? JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any] else { continue }
                if let err = j["error"], !(err is NSNull) {
                    let m = (err as? [String: Any])?["message"] as? String ?? "\(err)"
                    _ = await emit(["error": "\(req.model): \(m)"])
                    return
                }
                for ch in j["choices"] as? [[String: Any]] ?? [] {
                    let d = ch["delta"] as? [String: Any] ?? [:]
                    let think = (d["reasoning_content"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (d["reasoning"] as? String)
                    if let t = think, !t.isEmpty, !(await emit(["message": ["thinking": t]])) { return }
                    if let c = d["content"] as? String, !c.isEmpty, !(await emit(["message": ["content": c]])) { return }
                    for tc in d["tool_calls"] as? [[String: Any]] ?? [] {  // arrives in pieces, keyed by index
                        let idx = tc["index"] as? Int ?? 0
                        var c = calls[idx] ?? ("", "", "")
                        let f = tc["function"] as? [String: Any] ?? [:]
                        if let id = tc["id"] as? String, !id.isEmpty { c.id = id }
                        c.name += f["name"] as? String ?? ""
                        c.args += f["arguments"] as? String ?? ""
                        calls[idx] = c
                    }
                    if let f = ch["finish_reason"] as? String { finish = f }
                }
            }
        } catch let e as URLError where e.code != .cancelled {
            _ = await emit(["error": "The connection to \(base) dropped (\(e.localizedDescription))."])
            return
        }
        if finish == "length" {
            _ = await emit(["error": "The reply hit the length limit and was cut off."])
        } else if finish == "content_filter" {
            _ = await emit(["error": "The provider filtered this reply."])
        }
        if !calls.isEmpty {
            let out: [[String: Any]] = calls.keys.sorted().map { i in
                let c = calls[i]!
                let args = (try? JSONSerialization.jsonObject(with: Data((c.args.isEmpty ? "{}" : c.args).utf8))) as? [String: Any] ?? [:]
                return ["id": c.id.isEmpty ? "call_\(i)" : c.id, "name": c.name, "input": args]
            }
            _ = await emit(["tool_calls": out])
        }
        _ = await emit(["done": true, "model": req.model])
    }
}
