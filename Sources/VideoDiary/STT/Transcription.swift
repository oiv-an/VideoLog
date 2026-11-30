import Foundation

/// Speech-to-text settings. One URL field covers everything OpenAI-compatible:
/// local VoiceCapture server (`http://127.0.0.1:8791/v1`, any key), own server, OpenAI itself.
/// Local models run inside the app (GigaAM v4/v3, Fluid Speech Pro), shared with VoiceCapture.
struct TranscriptionConfig: Codable {
    /// "auto"   — server if reachable, else local model if downloaded, else skip.
    /// "server" — only the URL below.   "local" — only local models.   "off".
    var mode: String
    /// OpenAI-compatible base URL (with or without /v1).
    var serverURL: String
    /// Bearer token. VoiceCapture accepts any string; empty -> "local" is sent.
    var serverKey: String
    /// Model for the server; "" = auto (from /v1/models: gigaam-v4 → gigaam-v3 → fluid-speech-pro).
    var serverModel: String
    /// Local model: "auto" | "gigaam-v4" | "gigaam-v3" | "fluid-speech-pro".
    var localModel: String
    /// "ru", "en", … or "" (auto). GigaAM is Russian-only.
    var language: String
    var timeoutSec: Double

    static let defaultServerURL = "http://127.0.0.1:8791/v1"
    static let preferredServerModels = ["gigaam-v4", "gigaam-v3", "fluid-speech-pro"]

    static let defaults = TranscriptionConfig(
        mode: "auto", serverURL: defaultServerURL, serverKey: "", serverModel: "",
        localModel: "auto", language: Lang.isRussian ? "ru" : "", timeoutSec: 600)

    init(
        mode: String, serverURL: String, serverKey: String, serverModel: String,
        localModel: String, language: String, timeoutSec: Double
    ) {
        self.mode = mode
        self.serverURL = serverURL
        self.serverKey = serverKey
        self.serverModel = serverModel
        self.localModel = localModel
        self.language = language
        self.timeoutSec = timeoutSec
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = TranscriptionConfig.defaults
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? d.mode
        serverURL = try c.decodeIfPresent(String.self, forKey: .serverURL) ?? d.serverURL
        serverKey = try c.decodeIfPresent(String.self, forKey: .serverKey) ?? d.serverKey
        serverModel = try c.decodeIfPresent(String.self, forKey: .serverModel) ?? d.serverModel
        localModel = try c.decodeIfPresent(String.self, forKey: .localModel) ?? d.localModel
        language = try c.decodeIfPresent(String.self, forKey: .language) ?? d.language
        timeoutSec = try c.decodeIfPresent(Double.self, forKey: .timeoutSec) ?? d.timeoutSec
    }
}

enum LocalModel: String, CaseIterable {
    case gigaamV4 = "gigaam-v4"
    case gigaamV3 = "gigaam-v3"
    case fluidSpeechPro = "fluid-speech-pro"

    var title: String {
        switch self {
        case .gigaamV4: return GigaAMModelStore.v4.title
        case .gigaamV3: return GigaAMModelStore.v3.title
        case .fluidSpeechPro: return FluidSpeechProStore.title
        }
    }
    var approxSize: String {
        switch self {
        case .gigaamV4: return GigaAMModelStore.v4.approxSize
        case .gigaamV3: return GigaAMModelStore.v3.approxSize
        case .fluidSpeechPro: return FluidSpeechProStore.approxSize
        }
    }
    var supported: Bool {
        switch self {
        case .gigaamV4: return GigaAMModelStore.v4.supported
        case .gigaamV3: return GigaAMModelStore.v3.supported
        case .fluidSpeechPro: return FluidSpeechProStore.supported
        }
    }
    var isDownloaded: Bool {
        switch self {
        case .gigaamV4: return GigaAMModelStore.v4.isDownloaded
        case .gigaamV3: return GigaAMModelStore.v3.isDownloaded
        case .fluidSpeechPro: return FluidSpeechProStore.isDownloaded
        }
    }
    var sharedWithVoiceCapture: Bool {
        switch self {
        case .gigaamV4: return GigaAMModelStore.v4.isSharedWithVoiceCapture
        case .gigaamV3: return GigaAMModelStore.v3.isSharedWithVoiceCapture
        case .fluidSpeechPro: return FluidSpeechProStore.isSharedWithVoiceCapture
        }
    }
    /// GigaAM handles Russian only; other languages go to Fluid Speech Pro (25 languages).
    var russianOnly: Bool { self != .fluidSpeechPro }

    func download(progress: @escaping @Sendable (Double, String) -> Void) async throws {
        switch self {
        case .gigaamV4: try await GigaAMModelStore.v4.download(progress: progress)
        case .gigaamV3: try await GigaAMModelStore.v3.download(progress: progress)
        case .fluidSpeechPro: try await FluidSpeechProStore.download(progress: progress)
        }
    }

    /// Model to use for "auto": best downloaded one for the language.
    static func pick(_ setting: String, language: String) -> LocalModel? {
        if let m = LocalModel(rawValue: setting) {
            return m.supported && m.isDownloaded ? m : nil
        }
        let ru = language.isEmpty || language.hasPrefix("ru")
        let order: [LocalModel] = ru ? [.gigaamV4, .gigaamV3, .fluidSpeechPro] : [.fluidSpeechPro]
        return order.first { $0.supported && $0.isDownloaded }
    }

    /// Recommended model to download first on this Mac.
    static var recommended: LocalModel {
        if LocalModel.gigaamV4.supported && Lang.isRussian { return .gigaamV4 }
        return Lang.isRussian ? .gigaamV3 : .fluidSpeechPro
    }
}

enum Transcriber {
    // MARK: Server (OpenAI-compatible)

    static func base(_ url: String) -> String {
        var s = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        if !s.hasSuffix("/v1") { s += "/v1" }
        return s
    }

    private static func key(_ cfg: TranscriptionConfig) -> String {
        cfg.serverKey.isEmpty ? "local" : cfg.serverKey
    }

    /// GET /v1/models. nil = server not reachable; [] = reachable, list unknown.
    static func serverModels(_ cfg: TranscriptionConfig, timeout: TimeInterval = 3) -> [String]? {
        guard let u = URL(string: base(cfg.serverURL) + "/models") else { return nil }
        var req = URLRequest(url: u, timeoutInterval: timeout)
        req.setValue("Bearer \(key(cfg))", forHTTPHeaderField: "Authorization")
        let conf = URLSessionConfiguration.ephemeral
        conf.timeoutIntervalForRequest = timeout
        conf.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: conf)
        let sem = DispatchSemaphore(value: 0)
        var out: [String]?
        session.dataTask(with: req) { d, r, _ in
            let status = (r as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200 {
                let obj = d.flatMap {
                    try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
                }
                out = (obj?["data"] as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? []
            } else if status > 0 {
                out = []  // reachable (e.g. no /models endpoint) — still usable
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + timeout + 1)
        session.finishTasksAndInvalidate()
        return out
    }

    static func pickServerModel(_ cfg: TranscriptionConfig, available: [String]) -> String {
        if !cfg.serverModel.isEmpty { return cfg.serverModel }
        return TranscriptionConfig.preferredServerModels.first(where: available.contains) ?? ""
    }

    static func viaServer(file: URL, model: String, cfg: TranscriptionConfig) -> STTClient.Result {
        guard let audio = try? Data(contentsOf: file) else {
            return STTClient.Result(error: "no file", log: "no file")
        }
        var fields = ["response_format": "json"]
        if !model.isEmpty { fields["model"] = model }
        if !cfg.language.isEmpty { fields["language"] = cfg.language }
        let host = URL(string: cfg.serverURL)?.host ?? cfg.serverURL
        let name =
            (host == "127.0.0.1" || host == "localhost" ? "VoiceCapture" : host)
            + (model.isEmpty ? "" : " · \(model)")
        let (data, status, err) = STTClient.post(
            url: base(cfg.serverURL) + "/audio/transcriptions", key: key(cfg), fields: fields,
            file: audio, filename: "audio.m4a", mime: "audio/mp4", timeout: cfg.timeoutSec)
        if let data, status == 200,
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let text = obj["text"] as? String
        {
            return STTClient.Result(
                text: text.trimmingCharacters(in: .whitespacesAndNewlines), provider: name,
                raw: data, error: nil, log: "[\(name)] ok; ")
        }
        let body = data.map { String(decoding: $0.prefix(300), as: UTF8.self) } ?? ""
        let e = "\(name): \(err ?? "HTTP \(status)") \(body)"
        return STTClient.Result(error: e, log: "[\(name)] fail: \(e); ")
    }

    // MARK: Local models

    /// 16 kHz mono float32 raw file (made by ffmpeg) -> transcript.
    static func viaLocal(pcm: URL, model: LocalModel, language: String) -> STTClient.Result {
        guard let data = try? Data(contentsOf: pcm), data.count >= 4 * 320 else {
            return STTClient.Result(error: "empty audio", log: "local: empty audio; ")
        }
        let samples: [Float] = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let sem = DispatchSemaphore(value: 0)
        var text: String?
        var error: String?
        let start = Date()
        Task.detached {
            do {
                switch model {
                case .gigaamV4, .gigaamV3:
                    let r = GigaAMRecognizer(model: model == .gigaamV4 ? .v4 : .v3)
                    text = try await r.transcribe(samples: samples)
                case .fluidSpeechPro:
                    let r = FluidSpeechProRecognizer()
                    text = try await r.transcribe(
                        samples: samples, russian: language.isEmpty || language.hasPrefix("ru"))
                }
            } catch let e {
                error = e.localizedDescription
            }
            sem.signal()
        }
        sem.wait()
        let name = model.title + (model.sharedWithVoiceCapture ? " (VoiceCapture)" : "")
        if let text {
            let raw = try? JSONSerialization.data(
                withJSONObject: [
                    "text": text, "model": model.rawValue,
                    "duration": Double(samples.count) / 16000,
                    "processing_ms": Int(Date().timeIntervalSince(start) * 1000),
                ], options: [.prettyPrinted, .sortedKeys])
            return STTClient.Result(
                text: text, provider: name, raw: raw, error: nil,
                log: String(format: "[%@] ok %.1f s; ", name, Date().timeIntervalSince(start)))
        }
        return STTClient.Result(
            error: "\(name): \(error ?? "?")", log: "[\(name)] fail: \(error ?? "?"); ")
    }

    // MARK: Plan

    enum Plan {
        case server(model: String)
        case local(LocalModel)
        case none(String)
    }

    /// Decide where to transcribe (blocking: probes the server with a short timeout).
    static func plan(_ cfg: TranscriptionConfig) -> Plan {
        switch cfg.mode {
        case "off":
            return .none(T("выключено", "off"))
        case "server":
            let models = serverModels(cfg) ?? []
            return .server(model: pickServerModel(cfg, available: models))
        case "local":
            if let m = LocalModel.pick(cfg.localModel, language: cfg.language) { return .local(m) }
            return .none(T("модель не скачана", "model not downloaded"))
        default:  // auto
            if let models = serverModels(cfg) {
                return .server(model: pickServerModel(cfg, available: models))
            }
            if let m = LocalModel.pick(cfg.localModel, language: cfg.language) { return .local(m) }
            return .none(T("нет сервера и локальной модели", "no server and no local model"))
        }
    }
}
