import Foundation
import XCTest
@testable import ClaspCore

final class VaultTests: XCTestCase {
    var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("clasp-test-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    func blob(_ ct: String) -> Data {
        try! JSONSerialization.data(withJSONObject: ["v": 1, "kdf": "PBKDF2-SHA256", "iter": 600000, "salt": "c2FsdA==", "iv": "aXY=", "ct": ct])
    }

    func files() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    func testCreateReadWriteAndConflict() async throws {
        let v = VaultStore(dir: dir)
        let none = await v.read()
        XCTAssertNil(none)
        let a = blob("one")
        let tagA = try await v.write(a, ifMatch: "none", rekey: false)
        XCTAssertEqual(tagA, VaultStore.etag(a))
        let read = await v.read()
        XCTAssertEqual(read?.data, a)
        XCTAssertEqual(files(), ["clasp.vault"])
        // A stale version is refused and changes nothing.
        do {
            try await v.write(blob("x"), ifMatch: "none", rekey: false)
            XCTFail("expected a conflict")
        } catch VaultStore.WriteError.conflict {}
        // The quoted ETag form is accepted, as the page sends it back.
        try await v.write(blob("two"), ifMatch: "\"\(tagA)\"", rekey: false)
        let bak = try Data(contentsOf: dir.appendingPathComponent("clasp.vault.bak"))
        XCTAssertEqual(bak, a)
        let snaps = await v.snapshotFiles()
        XCTAssertEqual(snaps.count, 1)
        XCTAssertEqual(try Data(contentsOf: snaps[0]), a)  // the state before today's first save
        let perms = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("clasp.vault").path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o600)
    }

    func testRejectsInvalid() async throws {
        let v = VaultStore(dir: dir)
        for bad in [Data("{}".utf8), Data("not json".utf8), try! JSONSerialization.data(withJSONObject: ["v": 2, "salt": "", "iv": "", "ct": ""])] {
            do {
                try await v.write(bad, ifMatch: "none", rekey: false)
                XCTFail("accepted \(String(decoding: bad, as: UTF8.self))")
            } catch VaultStore.WriteError.invalid {}
        }
    }

    func testDailyCopiesAndRekey() async throws {
        var day = Date(timeIntervalSince1970: 1_780_000_000)
        let v = VaultStore(dir: dir, today: { day })
        var tag = try await v.write(blob("0"), ifMatch: "none", rekey: false)
        for i in 1...20 {
            day = day.addingTimeInterval(86400)
            tag = try await v.write(blob("\(i)"), ifMatch: tag, rekey: false)
        }
        let snaps = await v.snapshotFiles()
        XCTAssertEqual(snaps.count, VaultStore.snapshots)
        // Password changed: the older copies would still open with the old one.
        tag = try await v.write(blob("rekeyed"), ifMatch: tag, rekey: true)
        XCTAssertEqual(files(), ["clasp.vault"])
    }

    func testFolderAndEnvMadePrivate() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let env = dir.appendingPathComponent(".env")
        XCTAssertTrue(fm.createFile(atPath: env.path, contents: Data("OPENAI_API_KEY=sk-test\n".utf8), attributes: [.posixPermissions: 0o644]))
        _ = VaultStore(dir: dir)
        let e = Env(file: env, process: [:])
        XCTAssertEqual(e["OPENAI_API_KEY"], "sk-test")
        XCTAssertEqual((try fm.attributesOfItem(atPath: dir.path))[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual((try fm.attributesOfItem(atPath: env.path))[.posixPermissions] as? Int, 0o600)
    }

    func testKeepsCouchName() async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let old = blob("old")
        try old.write(to: dir.appendingPathComponent("couch.vault"))
        let v = VaultStore(dir: dir)
        let name = await v.name
        XCTAssertEqual(name, "couch.vault")
        try await v.write(blob("new"), ifMatch: VaultStore.etag(old), rekey: false)
        XCTAssertTrue(files().contains("couch.vault.bak"))
        XCTAssertFalse(files().contains("clasp.vault"))
    }
}

final class BaseURLTests: XCTestCase {
    func bad(_ s: String) -> String? {
        do { _ = try BaseURL(s); return nil } catch let e as BaseURL.Bad { return e.message } catch { return "\(error)" }
    }

    func testParse() throws {
        XCTAssertEqual(try BaseURL("https://api.openai.com/v1/").string, "https://api.openai.com/v1")
        XCTAssertEqual(try BaseURL("  HTTP://LocalHost:1234/v1 ").string, "http://localhost:1234/v1")
        XCTAssertEqual(try BaseURL("https://example.com:443/x").string, "https://example.com/x")
        XCTAssertEqual(try BaseURL("http://[::1]:8080/v1").string, "http://[::1]:8080/v1")
        XCTAssertEqual(try BaseURL("https://openrouter.ai/api/v1").host, "openrouter.ai")
    }

    func testRejects() {
        XCTAssertNotNil(bad("ftp://example.com"))
        XCTAssertNotNil(bad("example.com/v1"))
        XCTAssertEqual(bad("https://user:pw@example.com/v1"), "The base URL must not contain a user name, \"?\" or \"#\".")
        XCTAssertNotNil(bad("https://example.com/v1?x=1"))
        XCTAssertNotNil(bad("https://example.com/v1#frag"))
        XCTAssertNotNil(bad("https://exa mple.com"))
        XCTAssertNotNil(bad("https://example.com\\@evil"))
        XCTAssertNotNil(bad("https://example.com:99999"))
        XCTAssertNotNil(bad("https://:443"))
    }

    func testTargets() throws {
        XCTAssertNoThrow(try BaseURL("http://127.0.0.1:11434").checkTarget())
        XCTAssertNoThrow(try BaseURL("http://192.168.1.20:1234/v1").checkTarget())
        XCTAssertThrowsError(try BaseURL("http://169.254.169.254/latest").checkTarget())
        XCTAssertThrowsError(try BaseURL("https://[fd00:ec2::254]/").checkTarget())
        XCTAssertThrowsError(try BaseURL("http://8.8.8.8/v1").checkTarget())  // plain http to the internet
        XCTAssertThrowsError(try BaseURL("https://0.0.0.0/v1").checkTarget())
        XCTAssertThrowsError(try BaseURL("https://224.0.0.1/v1").checkTarget())
    }

    func testAddressClasses() {
        XCTAssertTrue(IP("8.8.8.8")!.isGlobal)
        XCTAssertFalse(IP("10.1.2.3")!.isGlobal)
        XCTAssertFalse(IP("100.100.1.1")!.isGlobal)
        XCTAssertFalse(IP("::ffff:192.168.0.1")!.isGlobal)  // IPv4-mapped counts as IPv4
        XCTAssertTrue(IP("2a00:1450::1")!.isGlobal)
        XCTAssertFalse(IP("fd12::1")!.isGlobal)
        XCTAssertTrue(IP("fe80::1")!.isLinkLocal)
        XCTAssertTrue(IP("fd00:ec2::254")!.isEC2Metadata)
    }
}

final class ChatRequestTests: XCTestCase {
    func req(_ j: [String: Any]) -> ChatRequest? {
        ChatRequest(json: try! JSONSerialization.data(withJSONObject: j))
    }

    let base: [String: Any] = ["provider": "anthropic", "model": " claude-opus-5-5 ", "system": "s",
                               "messages": [["role": "user", "content": "hi", "extra": 1]]]

    func testValid() {
        let r = req(base)!
        XCTAssertEqual(r.model, "claude-opus-5-5")
        XCTAssertEqual(r.effort, "medium")
        XCTAssertNil(r.messages[0]["extra"])  // unknown keys are dropped
    }

    func testInvalid() {
        var j = base; j["provider"] = "other"; XCTAssertNil(req(j))
        j = base; j["messages"] = []; XCTAssertNil(req(j))
        j = base; j["messages"] = [["role": "tool", "content": "x"]]; XCTAssertNil(req(j))  // not in an Anthropic turn
        j = base; j["provider"] = "openai"; j["messages"] = [["role": "tool", "content": "x", "tool_call_id": "a"]]; XCTAssertNotNil(req(j))
        j = base; j["tools"] = [["name": "Bad-Name", "description": "", "parameters": [:]]]; XCTAssertNil(req(j))
        j = base; j["tools"] = Array(repeating: ["name": "t", "description": "", "parameters": [:]] as [String: Any], count: 9); XCTAssertNil(req(j))
        j = base; j["key"] = 5; XCTAssertNil(req(j))
    }

    func testAnthropicBody() {
        var j = base
        j["effort"] = "high"; j["showThinking"] = true
        j["tools"] = [["name": "search_sessions", "description": "d", "parameters": ["type": "object"]]]
        let b = ChatProxy.anthropicBody(req(j)!)
        XCTAssertEqual(b["max_tokens"] as? Int, 16000)
        XCTAssertEqual((b["thinking"] as? [String: String])?["display"], "summarized")
        XCTAssertEqual((b["output_config"] as? [String: String])?["effort"], "high")
        XCTAssertEqual(b["fallbacks"] as? String, "default")
        XCTAssertEqual(((b["tools"] as? [[String: Any]])?[0]["strict"]) as? Bool, true)
        j["model"] = "claude-haiku-4-5"
        let old = ChatProxy.anthropicBody(req(j)!)
        XCTAssertEqual(old["max_tokens"] as? Int, 4096)
        XCTAssertNil(old["thinking"])
        XCTAssertNil(old["fallbacks"])
    }

    func testDropNulls() {
        let d = ChatProxy.dropNulls(["type": "text", "text": "a", "citations": NSNull(), "x": ["y": NSNull(), "z": 1]])
        XCTAssertNil(d["citations"])
        XCTAssertEqual((d["x"] as? [String: Any])?.count, 1)
    }
}

final class AudioTests: XCTestCase {
    func testDecodesSpeechFromMemory() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clasp-audio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("s.m4a")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-o", file.path, "--file-format=m4af", "--data-format=aac", "Hello there"]
        try p.run()
        p.waitUntilExit()
        let pcm = try AudioDecode.pcm16k(try Data(contentsOf: file))
        XCTAssertGreaterThan(pcm.count, 8000)  // more than half a second at 16 kHz
        XCTAssertGreaterThan(pcm.map(abs).max() ?? 0, 0.01)
        XCTAssertThrowsError(try AudioDecode.pcm16k(Data("not audio".utf8)))
    }
}

final class VaultLibraryTests: XCTestCase {
    var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("clasp-lib-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func lib() -> VaultLibrary {
        VaultLibrary(defaultFolder: dir.appendingPathComponent("default"), store: FileStore(url: dir.appendingPathComponent("lib.json")))
    }

    func testDefaultAlwaysFirstAndKept() {
        let l = lib()
        XCTAssertEqual(l.vaults.map(\.id), [VaultLibrary.defaultID])
        XCTAssertEqual(l.current.path, dir.appendingPathComponent("default").path)
        l.remove(VaultLibrary.defaultID)
        XCTAssertEqual(l.vaults.count, 1)
    }

    func testAddRenameSelectRemovePersist() throws {
        let work = dir.appendingPathComponent("Work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: work.appendingPathComponent("clasp.vault"))
        var l = lib()
        let e = l.add(folder: work)
        XCTAssertEqual(e.name, "Work")
        XCTAssertEqual(l.add(folder: work).id, e.id)  // the same folder is not added twice
        XCTAssertEqual(l.add(folder: dir.appendingPathComponent("x/Work")).name, "Work 2")
        l.rename(e.id, to: "  Job  ")
        l.select(e.id)
        l = lib()  // read back from the store
        XCTAssertEqual(l.current.name, "Job")
        XCTAssertEqual(l.vaults.count, 3)
        l.remove(e.id)
        XCTAssertEqual(l.currentID, VaultLibrary.defaultID)
        // Removing from the list never touches the files.
        XCTAssertEqual(try String(contentsOf: work.appendingPathComponent("clasp.vault"), encoding: .utf8), "keep")
        l.move(VaultLibrary.defaultID, to: work)
        XCTAssertEqual(lib().current.path, work.path)
    }

    func testBookmarkFollowsFolderAndOldListsStillLoad() throws {
        let work = dir.appendingPathComponent("Work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let l = lib()
        let e = l.add(folder: work)
        XCTAssertNotNil(e.bookmark)
        XCTAssertEqual(l.access(e.id), .ok)
        // Renamed in Finder: the bookmark finds it and the entry follows.
        let moved = dir.appendingPathComponent("Work (old)")
        try FileManager.default.moveItem(at: work, to: moved)
        XCTAssertEqual(l.access(e.id), .ok)
        XCTAssertEqual(lib().vaults.first { $0.id == e.id }?.path, moved.path)
        // A list saved before bookmarks existed still loads; its entries have none.
        let old = #"{"vaults":[{"id":"default","name":"Clasp","path":"\#(dir.path)/default"},{"id":"x","name":"Old","path":"/nowhere/old"}],"current":"x"}"#
        try Data(old.utf8).write(to: dir.appendingPathComponent("lib.json"))
        let l2 = lib()
        XCTAssertEqual(l2.vaults.map(\.id), ["default", "x"])
        XCTAssertNil(l2.vaults[1].bookmark)
        XCTAssertEqual(l2.access("default"), .ok)  // not made yet, in a folder that can be written
    }

    func testEnvUpdateKeepsOtherLines() throws {
        let f = dir.appendingPathComponent(".env")
        try "# my keys\nANTHROPIC_API_KEY=old\nOTHER=1\n".write(to: f, atomically: true, encoding: .utf8)
        try Env.update(file: f, ["ANTHROPIC_API_KEY": "new", "OPENAI_BASE_URL": "http://localhost:1234/v1"])
        XCTAssertEqual(try String(contentsOf: f, encoding: .utf8), "# my keys\nANTHROPIC_API_KEY=new\nOTHER=1\nOPENAI_BASE_URL=http://localhost:1234/v1\n")
        try Env.update(file: f, ["ANTHROPIC_API_KEY": nil, "OPENAI_BASE_URL": ""])
        XCTAssertEqual(try String(contentsOf: f, encoding: .utf8), "# my keys\nOTHER=1\n")
        let perms = try FileManager.default.attributesOfItem(atPath: f.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o600)
        XCTAssertEqual(Env(file: f, process: [:])["OTHER"], "1")
    }
}

final class OllamaStatusTests: XCTestCase {
    func testCountsLocalChatModelsOnly() throws {
        let json = """
        {"models":[{"name":"qwen3:8b"},{"name":"gemma3:27b"},{"name":"nomic-embed-text:latest"},
        {"name":"gpt-oss:120b-cloud"},{"name":"deepseek-v3.1:cloud"},{"name":"other:latest","remote_host":"https://ollama.com:443"}]}
        """
        XCTAssertEqual(OllamaStatus.parse(Data(json.utf8)), OllamaStatus(chatModels: 2, hasEmbedModel: true))
        XCTAssertEqual(OllamaStatus.parse(Data(#"{"models":[]}"#.utf8)), OllamaStatus(chatModels: 0, hasEmbedModel: false))
        XCTAssertNil(OllamaStatus.parse(Data("not json".utf8)))
    }
}
