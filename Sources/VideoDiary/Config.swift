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

    static let defaults = LifeTrendConfig(
        enabled: true, url: "https://lifetrend.ivol.pro/v1/api/dji/audio",
        apiKey: "", timeoutSec: 300, source: "videodiary", tag: "#видеодневник")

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

    static let defaults = SubtitlesConfig(
        enabled: true, url: "https://prox.ivol.pro/v1/chat/completions",
        apiKey: "", model: "gemini-3.8-flash", timeoutSec: 300)
}

/// App configuration. Lives outside the repo: ~/.config/videodiary/config.json (chmod 600, contains keys).
struct AppConfig: Codable {
    var lifetrend: LifeTrendConfig = .defaults
    /// HEVC bitrate of the HUD version (hardware encoder). 3M ≈ 22 MB per minute at 1080p.
    var hudBitrate: String = "3M"
    var subtitles: SubtitlesConfig = .defaults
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

    static let defaults = AppConfig(
        outputRoot: "/Volumes/ACASIS RAID0/YandexDisk/VIDEO/VideoDiary",
        fallbackRoot: NSHomeDirectory() + "/Movies/VideoDiary",
        ffmpegPath: "/opt/homebrew/bin/ffmpeg",
        keepOriginalMov: false,
        audioFilter: defaultFilter,
        sttTimeoutSec: 600,
        stt: [
            STTProvider(
                name: "GigaAM", enabled: true,
                url: "http://127.0.0.1:8790/v1/audio/transcriptions",
                apiKey: "",  // set in ~/.config/videodiary/config.json, never in source
                model: "gigaam-int8", language: nil),
            STTProvider(
                name: "Groq", enabled: true,
                url: "https://api.groq.com/openai/v1/audio/transcriptions",
                apiKey: "",
                model: "whisper-large-v3-turbo", language: "ru"),
        ]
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
    }
}

enum ConfigStore {
    static let dir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(
        ".config/videodiary")
    static let file = dir.appendingPathComponent("config.json")

    static func load() -> AppConfig {
        let fm = FileManager.default
        if let data = try? Data(contentsOf: file),
            let cfg = try? JSONDecoder().decode(AppConfig.self, from: data)
        {
            return cfg
        }
        let cfg = AppConfig.defaults
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? enc.encode(cfg) {
            try? data.write(to: file)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        return cfg
    }
}
