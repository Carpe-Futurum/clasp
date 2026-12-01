import ClaspCore
import Foundation
import Hub
import WhisperKit

/// Speech to text on this Mac with WhisperKit (Core ML), replacing faster-whisper in server.py.
/// The model (Whisper large-v3-turbo, about 630 MB) is downloaded on first use into Clasp's data
/// folder and kept. The audio stays in memory and is dropped afterwards.
actor Speech {
    struct Failure: Error {
        let status: Int
        let message: String
    }

    static let maxBytes = 25 << 20  // about 25 minutes of compressed speech
    static let defaultModel = "openai_whisper-large-v3-v20240930_626MB"
    static let modelRepo = "argmaxinc/whisperkit-coreml"
    /// The model files as they were at this commit of the repository, so a later change there
    /// does not reach Clasp unseen. Moving on to a newer model means changing this on purpose.
    static let modelRevision = "0f63a7800b00dd0226abd051b906c246e1907482"

    private let base: URL
    private let model: String
    private var loading: Task<WhisperKit, Error>?
    private var tail: Task<Void, Never>?  // one transcription at a time
    /// Shown in the window while the model is fetched or prepared; nil when idle.
    private let status: @Sendable (String?) -> Void

    init(base: URL, status: @escaping @Sendable (String?) -> Void) {
        self.base = base
        self.model = UserDefaults.standard.string(forKey: "speechModel") ?? Self.defaultModel
        self.status = status
    }

    /// Starts fetching and loading the model, so it is ready by the time the first words arrive.
    func prepare() {
        _ = engine()
    }

    private func engine() -> Task<WhisperKit, Error> {
        if let loading { return loading }
        let base = base, model = model, status = status
        let t = Task<WhisperKit, Error> {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            status("Getting the speech model ready (first use only)…")
            defer { status(nil) }
            let snapshot = try await HubApi(downloadBase: base).snapshot(
                from: Hub.Repo(id: Self.modelRepo, type: .models), revision: Self.modelRevision, matching: ["\(model)/*"]) { p in
                status("Downloading the speech model (first use only): \(Int(p.fractionCompleted * 100))%")
            }
            let folder = snapshot.appending(path: model)
            guard FileManager.default.fileExists(atPath: folder.path) else {
                throw Failure(status: 500, message: "The speech model \(model) was not found.")
            }
            status("Preparing the speech model (first use only)…")
            let cfg = WhisperKitConfig(model: model, downloadBase: base, modelFolder: folder.path,
                                       verbose: false, logLevel: .error, prewarm: false, load: true, download: false)
            return try await WhisperKit(cfg)
        }
        loading = t
        return t
    }

    func transcribe(_ audio: Data) async throws -> (String, String) {
        let previous = tail
        let job = Task { () -> (String, String) in
            await previous?.value
            let samples: [Float]
            do {
                samples = try AudioDecode.pcm16k(audio)
            } catch {
                throw Failure(status: 400, message: "This recording could not be read (\(error)).")
            }
            if samples.count < 1600 { return ("", "") }  // under 0.1 s: nothing said yet
            let kit: WhisperKit
            do {
                kit = try await engine().value
            } catch {
                loading = nil  // try again next time
                throw Failure(status: 503, message: "The speech model could not be loaded (\(error.localizedDescription)). Check the internet connection for the one-time download and try again.")
            }
            let opts = DecodingOptions(task: .transcribe, language: nil, temperature: 0, usePrefillPrompt: true,
                                       detectLanguage: true, skipSpecialTokens: true, withoutTimestamps: true,
                                       chunkingStrategy: .vad)
            let results = try await kit.transcribe(audioArray: samples, decodeOptions: opts)
            let text = results.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (text, results.first?.language ?? "")
        }
        tail = Task { _ = try? await job.value }
        return try await job.value
    }
}
