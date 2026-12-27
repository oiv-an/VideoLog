import Foundation

/// One speech-to-text provider (OpenAI-compatible /audio/transcriptions endpoint).
struct STTProvider: Codable {
    var name: String
    var enabled: Bool
    var url: String
    var apiKey: String
    var model: String
    var language: String?
}

/// Upload of the finished MP3 to LifeTrend (same endpoint as DJI Osmo Loader). LifeTrend transcribes itself.
struct LifeTrendConfig: Codable {
    var enabled: Bool
    var url: String
    var apiKey: String
    var timeoutSec: Double
    /// Sent as multipart field `source`: lets LifeTrend tell this app apart from the DJI Osmo loader.
    var source: String
    /// Sent as multipart field `tag`: LifeTrend puts it at the very start of the diary note.
    var tag: String

    /// Public defaults: OFF. Ivan's existing config.json keeps his own values.
    static let defaults = LifeTrendConfig(
        enabled: false, url: "",
        apiKey: "", timeoutSec: 300, source: "videolog", tag: "")

    init(
        enabled: Bool, url: String, apiKey: String, timeoutSec: Double, source: String, tag: String
    ) {
        self.enabled = enabled
        self.url = url
        self.apiKey = apiKey
        self.timeoutSec = timeoutSec
        self.source = source
        self.tag = tag
    }

    /// Tolerant decoding: an existing config.json without `source`/`tag` must keep working
    /// (a throw here would reset the whole AppConfig and wipe the stored API keys).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = LifeTrendConfig.defaults
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? d.url
        apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? d.apiKey
        timeoutSec = try c.decodeIfPresent(Double.self, forKey: .timeoutSec) ?? d.timeoutSec
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? d.source
        tag = try c.decodeIfPresent(String.self, forKey: .tag) ?? d.tag
    }
}

/// Timed transcript (subtitles) via LLM proxy (OpenAI-compatible chat with input_audio), e.g. Gemini Flash.
struct SubtitlesConfig: Codable {
    var enabled: Bool
    var url: String
    var apiKey: String
    var model: String
    var timeoutSec: Double

    /// Public defaults: OFF. Ivan's existing config.json keeps his own values.
    static let defaults = SubtitlesConfig(
        enabled: false, url: "https://api.openai.com/v1/chat/completions",
        apiKey: "", model: "gpt-4o-audio-preview", timeoutSec: 300)
}

/// App configuration. Lives outside the repo: ~/.config/videodiary/config.json (chmod 600, contains keys).
struct AppConfig: Codable {
    var lifetrend: LifeTrendConfig = .defaults
    /// HEVC bitrate of the HUD version (hardware encoder). 3M ≈ 22 MB per minute at 1080p.
    var hudBitrate: String = "3M"
    var subtitles: SubtitlesConfig = .defaults
    /// TRANSCRIPT step: server URL (VoiceCapture / own / OpenAI) and/or local models.
    var transcription: TranscriptionConfig = .defaults
    /// Output framing: "landscape" (full 16:9 frame, stream copy) | "square" | "vertical" (center crop).
    var frame: String = FrameCrop.landscape.rawValue
    /// EXPERIMENTAL: crop follows the face (Vision), position locked at record start.
    var faceFraming: Bool = false
    /// With faceFraming: follow the face all the time, also while recording (no lock after 15 s).
    var faceFollow: Bool = false
    /// Rule-of-thirds grid over the recorder preview (preview only, never recorded).
    var showGrid: Bool = false
    /// First-run wizard finished. Existing configs (Ivan) count as done.
    var setupDone: Bool = false
    /// Start at login (+ restart after crash) via the bundled LaunchAgent.
    var launchAtLogin: Bool = true
    var outputRoot: String
    var fallbackRoot: String
    var ffmpegPath: String
    var keepOriginalMov: Bool
    /// ffmpeg -af chain for the clean track. "{MODEL}" is replaced by the RNNoise model path.
    var audioFilter: String
    var sttTimeoutSec: Double
    var stt: [STTProvider]

    static let defaultFilter =
        "highpass=f=80,aresample=48000,arnndn=m='{MODEL}':mix=0.95,"
        + "acompressor=threshold=0.1:ratio=3:attack=5:release=150:makeup=1.5,"
        + "loudnorm=I=-16:TP=-1.5:LRA=9"

    static let defaultRoot = NSHomeDirectory() + "/Movies/VideoLog"

    /// Defaults for a NEW user (no config file yet). Ivan's file overrides every field.
    static let defaults = AppConfig(
        outputRoot: defaultRoot,
        fallbackRoot: defaultRoot,
        ffmpegPath: "",
        keepOriginalMov: false,
        audioFilter: defaultFilter,
        sttTimeoutSec: 600,
        stt: []  // legacy extra cloud providers (fallback after `transcription`)
    )

    init(
        outputRoot: String, fallbackRoot: String, ffmpegPath: String, keepOriginalMov: Bool,
        audioFilter: String, sttTimeoutSec: Double, stt: [STTProvider]
    ) {
        self.outputRoot = outputRoot
        self.fallbackRoot = fallbackRoot
        self.ffmpegPath = ffmpegPath
        self.keepOriginalMov = keepOriginalMov
        self.audioFilter = audioFilter
        self.sttTimeoutSec = sttTimeoutSec
        self.stt = stt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppConfig.defaults
        outputRoot = try c.decodeIfPresent(String.self, forKey: .outputRoot) ?? d.outputRoot
        fallbackRoot = try c.decodeIfPresent(String.self, forKey: .fallbackRoot) ?? d.fallbackRoot
        ffmpegPath = try c.decodeIfPresent(String.self, forKey: .ffmpegPath) ?? d.ffmpegPath
        keepOriginalMov =
            try c.decodeIfPresent(Bool.self, forKey: .keepOriginalMov) ?? d.keepOriginalMov
        audioFilter = try c.decodeIfPresent(String.self, forKey: .audioFilter) ?? d.audioFilter
        sttTimeoutSec =
            try c.decodeIfPresent(Double.self, forKey: .sttTimeoutSec) ?? d.sttTimeoutSec
        stt = try c.decodeIfPresent([STTProvider].self, forKey: .stt) ?? d.stt
        lifetrend =
            try c.decodeIfPresent(LifeTrendConfig.self, forKey: .lifetrend) ?? .defaults
        hudBitrate = try c.decodeIfPresent(String.self, forKey: .hudBitrate) ?? "3M"
        subtitles =
            try c.decodeIfPresent(SubtitlesConfig.self, forKey: .subtitles) ?? .defaults
        transcription =
            try c.decodeIfPresent(TranscriptionConfig.self, forKey: .transcription) ?? .defaults
        // A config file written before the wizard existed = configured user (Ivan).
        setupDone = try c.decodeIfPresent(Bool.self, forKey: .setupDone) ?? true
        launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? true
        frame = try c.decodeIfPresent(String.self, forKey: .frame) ?? FrameCrop.landscape.rawValue
        faceFraming = try c.decodeIfPresent(Bool.self, forKey: .faceFraming) ?? false
        faceFollow = try c.decodeIfPresent(Bool.self, forKey: .faceFollow) ?? false
        showGrid = try c.decodeIfPresent(Bool.self, forKey: .showGrid) ?? false
    }
}

/// Frame crop of the final video. The live preview uses the same aspect, so it is WYSIWYG.
enum FrameCrop: String, CaseIterable, Identifiable {
    case landscape, square, vertical

    var id: String { rawValue }
    static func from(_ s: String) -> FrameCrop { FrameCrop(rawValue: s) ?? .landscape }

    var ratio: CGFloat {
        switch self {
        case .landscape: return 16.0 / 9.0
        case .square: return 1
        case .vertical: return 9.0 / 16.0
        }
    }

    var label: String {
        switch self {
        case .landscape: return "16:9"
        case .square: return "1:1"
        case .vertical: return "9:16"
        }
    }

    var title: String {
        switch self {
        case .landscape: return T("Горизонтальный 16:9 — весь кадр", "Landscape 16:9 — full frame")
        case .square: return T("Квадрат 1:1 — по центру", "Square 1:1 — centered")
        case .vertical: return T("Вертикальный 9:16 — по центру", "Vertical 9:16 — centered")
        }
    }

    /// ffmpeg crop filter (centered, even dimensions); nil = keep the original frame.
    var ffmpegCrop: String? {
        switch self {
        case .landscape: return nil
        case .square: return "crop=w='trunc(min(iw,ih)/2)*2':h='trunc(min(iw,ih)/2)*2'"
        case .vertical:
            return "crop=w='trunc(min(iw,ih*9/16)/2)*2':h='trunc(min(ih,iw*16/9)/2)*2'"
        }
    }
}

enum ConfigStore {
    static let dir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(
        ".config/videodiary")
    static let file = dir.appendingPathComponent("config.json")

    /// Persist the whole config (keeps chmod 600: it contains API keys).
    static func save(_ cfg: AppConfig) {
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? enc.encode(cfg) {
            try? data.write(to: file, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
    }

    /// Never overwrites an existing (possibly unreadable) config: a broken file must not wipe
    /// the stored API keys. New users get defaults in memory; the wizard saves them.
    static func load() -> AppConfig {
        if let data = try? Data(contentsOf: file) {
            if let cfg = try? JSONDecoder().decode(AppConfig.self, from: data) { return cfg }
            NSLog("VideoDiary: config.json unreadable, using defaults without saving")
            var cfg = AppConfig.defaults
            cfg.setupDone = true
            return cfg
        }
        return AppConfig.defaults
    }
}
