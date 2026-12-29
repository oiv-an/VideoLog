import Foundation

/// Paths of one recording inside <root>/<YYYY-MM-DD>/<base>/, every file prefixed with <base>_
/// base example: D01_R02_2026-11-16_11-13-06_NhaTrang_VN
struct LogPaths {
    let dir: URL
    var base: String = ""
    private func f(_ name: String) -> URL {
        dir.appendingPathComponent(base.isEmpty ? name : "\(base)_\(name)")
    }
    var original: URL { f("original.mov") }
    var video: URL { f("video.mp4") }
    var videoHUD: URL { f("video_hud.mp4") }
    var hudTemp: URL { dir.appendingPathComponent(".hud") }
    var audioRaw: URL { f("audio_raw.wav") }
    var audioClean: URL { f("audio_clean.wav") }
    var sttTemp: URL { dir.appendingPathComponent(".stt.m4a") }
    var mp3: URL { f("audio.mp3") }
    var transcript: URL { f("transcript.txt") }
    var transcriptJSON: URL { f("transcript.json") }
    var meta: URL { f("meta.json") }
    var details: URL { f("details.md") }
    var timed: URL { f("transcript_timed.txt") }
    var srt: URL { f("subtitles.srt") }
    var log: URL { f("processing.log") }
}

enum StepState: Equatable {
    case pending, running, done
    case failed(String)
    case skipped(String)
}

struct Step: Identifiable, Equatable {
    let id: String
    let title: String
    var state: StepState = .pending
}

/// Post-processing after Stop: split raw audio, clean audio (RNNoise + compressor + loudnorm),
/// final mp4 with clean audio, transcription (GigaAM -> Groq fallback), meta.json.
final class Processor: ObservableObject {
    @Published var steps: [Step] = []
    @Published var busy = false {
        didSet { if oldValue, !busy { finishedAt = Date() } }
    }
    /// When the last processing / retry ended; nil = nothing to show.
    private(set) var finishedAt: Date?
    @Published var lastDir: URL?
    var lastPaths: LogPaths?
    @Published var lastTranscript: String = ""
    @Published var sttProvider: String = ""
    @Published var uploadInfo: String = ""

    /// Forgets the finished record in the UI only; its files are not touched.
    func clearResult() {
        guard !busy else { return }
        steps = []
        lastDir = nil
        lastPaths = nil
        lastTranscript = ""
        sttProvider = ""
        uploadInfo = ""
        finishedAt = nil
    }

    private let queue = DispatchQueue(label: "videodiary.processor")

    /// Step titles. Upload/subtitles are named after the configured service (Ivan: LifeTrend,
    /// Gemini — exactly as before), neutral for everyone else.
    static func stepDefs(_ c: AppConfig) -> [(String, String)] {
        let host = URL(string: c.lifetrend.url)?.host ?? ""
        let uploadName =
            host.contains("lifetrend") ? "LIFETREND" : (host.isEmpty ? "UPLOAD" : host.uppercased())
        let mp3For = host.contains("lifetrend") ? "LifeTrend" : T("для отправки", "for upload")
        let subsModel = c.subtitles.model.lowercased().contains("gemini") ? "Gemini" : "LLM"
        return [
            ("raw", T("AUDIO RAW · извлечение", "AUDIO RAW · extract")),
            ("clean", T("AUDIO CLEAN · шумодав + уровень", "AUDIO CLEAN · denoise + loudness")),
            ("video", T("VIDEO · сборка mp4", "VIDEO · mp4")),
            ("hud", T("VIDEO HUD · версия с интерфейсом", "VIDEO HUD · overlay version")),
            (
                "mp3",
                "AUDIO MP3 · " + (host.contains("lifetrend") ? T("для ", "for ") + mp3For : mp3For)
            ),
            ("upload", uploadName + T(" · отправка", " · upload")),
            ("subs", "SUBTITLES · " + subsModel + T(", тайм-коды", ", timecodes")),
            ("stt", T("TRANSCRIPT · локально", "TRANSCRIPT · local")),
        ]
    }

    /// ffmpeg command file that moves the crop along the recorded path; nil = static crop.
    static func writeCropCommands(_ track: [CropPoint]) -> URL? {
        guard track.count > 1 else { return nil }
        // Temp path without characters that need escaping inside an ffmpeg filter.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("crop-\(UUID().uuidString).txt")
        let text = track.map {
            String(format: "%.3f crop x %d, crop y %d;", $0.t, $0.x, $0.y)
        }.joined(separator: "\n")
        do { try text.write(to: url, atomically: true, encoding: .utf8) } catch { return nil }
        return url
    }

    func process(
        paths: LogPaths, meta: [String: Any], config: AppConfig, modelPath: String,
        cropTrack: [CropPoint] = []
    ) {
        busy = true
        lastDir = paths.dir
        lastPaths = paths
        lastTranscript = ""
        sttProvider = ""
        uploadInfo = ""
        steps = Self.stepDefs(config).map { Step(id: $0.0, title: $0.1) }

        queue.async {
            var meta = meta
            let duration = meta["duration_sec"] as? Double ?? 60
            let ffTimeout = 120 + duration * 3
            let ff = FFmpeg.resolve(config.ffmpegPath) ?? config.ffmpegPath
            var log = ""

            func run(_ id: String, _ args: [String]) -> Bool {
                self.set(id, .running)
                let r = Shell.run(ff, args, timeout: ffTimeout)
                log +=
                    "$ ffmpeg \(args.joined(separator: " "))\nexit=\(r.status)\n\(r.stderrTail)\n\n"
                if r.status == 0 {
                    self.set(id, .done)
                    return true
                }
                self.set(
                    id, .failed(r.timedOut ? T("таймаут", "timeout") : "ffmpeg exit \(r.status)"))
                return false
            }

            let src = paths.original.path
            // 1. Raw audio exactly as recorded (24-bit PCM, untouched)
            let rawOK = run(
                "raw",
                ["-y", "-hide_banner", "-i", src, "-vn", "-c:a", "pcm_s24le", paths.audioRaw.path])

            // 2. Clean voice track: mono, highpass, RNNoise, compressor, EBU R128 loudness
            let filter = config.audioFilter.replacingOccurrences(of: "{MODEL}", with: modelPath)
            let cleanOK =
                rawOK
                && run(
                    "clean",
                    [
                        "-y", "-hide_banner", "-i", paths.audioRaw.path,
                        "-af", filter, "-ac", "1", "-ar", "48000", "-c:a", "pcm_s24le",
                        paths.audioClean.path,
                    ])
            if !rawOK { self.set("clean", .skipped(T("нет raw", "no raw"))) }

            // 3. Final mp4 + clean audio in AAC. Landscape: original video stream (copy, no
            //    re-encode). Square / vertical: centered crop, hardware H.264 re-encode.
            let audioForVideo = cleanOK ? paths.audioClean.path : paths.audioRaw.path
            // Face framing (experimental): exact pixel crop frozen at record start, or moving
            // along the path recorded in follow mode.
            let cropCommands = Self.writeCropCommands(cropTrack)
            defer { cropCommands.map { try? FileManager.default.removeItem(at: $0) } }
            let faceCrop: String? = (meta["crop"] as? [String: Int]).flatMap { c in
                guard let w = c["w"], let h = c["h"], let x = c["x"], let y = c["y"], w > 0, h > 0
                else { return nil }
                let first = cropTrack.first
                let crop = "crop=\(w):\(h):\(first?.x ?? x):\(first?.y ?? y)"
                return (cropCommands.map { "sendcmd=f=\($0.path)," } ?? "") + crop
            }
            let videoCodec: [String] =
                (faceCrop ?? FrameCrop.from(config.frame).ffmpegCrop).map {
                    ["-vf", $0, "-c:v", "h264_videotoolbox", "-b:v", "12M", "-tag:v", "avc1"]
                } ?? ["-c:v", "copy"]
            let videoOK =
                rawOK
                && run(
                    "video",
                    [
                        "-y", "-hide_banner", "-i", src, "-i", audioForVideo, "-map", "0:v:0",
                        "-map", "1:a:0",
                    ] + videoCodec
                        + [
                            "-c:a", "aac", "-b:a", "256k",
                            "-movflags", "+faststart", "-shortest", paths.video.path,
                        ])
            if !rawOK { self.set("video", .skipped(T("нет raw", "no raw"))) }
            if videoOK && !config.keepOriginalMov {
                try? FileManager.default.removeItem(at: paths.original)
            }

            // 3b. HUD version (see renderHUD)
            var hudOK = false
            if videoOK {
                self.set("hud", .running)
                let r = Self.renderHUD(
                    video: paths.video, out: paths.videoHUD, tempDir: paths.hudTemp, meta: meta,
                    duration: duration, config: config, timeout: ffTimeout)
                log += r.log
                hudOK = r.error == nil
                self.set("hud", hudOK ? .done : .failed(r.error ?? T("ошибка", "error")))
            } else {
                self.set("hud", .skipped(T("нет видео", "no video")))
            }

            // 4. MP3 from clean audio (same format as DJI Osmo Loader) -> LifeTrend, it transcribes itself
            let mp3Src = cleanOK ? paths.audioClean.path : paths.audioRaw.path
            let mp3OK =
                rawOK
                && run(
                    "mp3",
                    [
                        "-y", "-hide_banner", "-i", mp3Src, "-c:a", "libmp3lame", "-b:a", "32k",
                        "-ar", "22050", "-ac", "1", paths.mp3.path,
                    ])
            if !rawOK { self.set("mp3", .skipped(T("нет аудио", "no audio"))) }
            let lt = config.lifetrend
            if !lt.enabled || lt.apiKey.isEmpty {
                self.set(
                    "upload",
                    .skipped(lt.enabled ? T("нет ключа", "no key") : T("выключено", "off")))
            } else if !mp3OK {
                self.set("upload", .skipped(T("нет mp3", "no mp3")))
            } else {
                self.set("upload", .running)
                let name = paths.mp3.lastPathComponent
                let r = Uploader.upload(
                    file: paths.mp3, filename: name, url: lt.url, apiKey: lt.apiKey,
                    timeout: lt.timeoutSec, source: lt.source, tag: lt.tag)
                log += "LIFETREND: \(r.log)\n"
                if let id = r.id {
                    meta["lifetrend_id"] = id
                    meta["lifetrend_sent_at"] = ISO8601DateFormatter().string(from: Date())
                    self.set("upload", .done)
                    DispatchQueue.main.async { self.uploadInfo = "id=\(id)" }
                } else {
                    self.set("upload", .failed(r.log))
                }
            }

            // 4b. Timed transcript + SRT via LLM proxy (for the AI editing agent)
            let sc = config.subtitles
            if !sc.enabled || sc.apiKey.isEmpty {
                self.set(
                    "subs", .skipped(sc.enabled ? T("нет ключа", "no key") : T("выключено", "off")))
            } else if !mp3OK {
                self.set("subs", .skipped(T("нет mp3", "no mp3")))
            } else {
                self.set("subs", .running)
                let r = Subtitles.make(
                    mp3: paths.mp3, timed: paths.timed, srt: paths.srt, duration: duration,
                    config: sc)
                log += "SUBTITLES: \(r.log)\n"
                if r.ok {
                    meta["subtitles_model"] = sc.model
                    self.set("subs", .done)
                } else {
                    self.set("subs", .failed(r.log))
                }
            }

            // 5. Transcription (see Transcription.swift): server URL (VoiceCapture / own /
            //    OpenAI) or local model (GigaAM v4/v3, Fluid Speech Pro), then legacy providers.
            if cleanOK || rawOK {
                let sttSrc = cleanOK ? paths.audioClean.path : paths.audioRaw.path
                let r = Self.transcribe(
                    src: sttSrc, paths: paths, config: config, ff: ff, timeout: ffTimeout,
                    onStart: { self.set("stt", .running) })
                log += "STT: \(r.log)\n"
                if let text = r.text {
                    meta["stt_provider"] = r.provider
                    DispatchQueue.main.async {
                        self.lastTranscript = text
                        self.sttProvider = r.provider ?? ""
                    }
                    self.set("stt", .done)
                } else if let skip = r.skipped {
                    self.set("stt", .skipped(skip))
                } else {
                    self.set("stt", .failed(r.error ?? T("ошибка", "error")))
                }
            } else {
                self.set("stt", .skipped(T("нет аудио", "no audio")))
            }

            let fm = FileManager.default
            meta["files"] = [
                "audio_mp3": mp3OK ? paths.mp3.lastPathComponent : nil,
                "video": videoOK ? paths.video.lastPathComponent : nil,
                "video_hud": hudOK ? paths.videoHUD.lastPathComponent : nil,
                "audio_raw": rawOK ? paths.audioRaw.lastPathComponent : nil,
                "audio_clean": cleanOK ? paths.audioClean.lastPathComponent : nil,
                "transcript": fm.fileExists(atPath: paths.transcript.path)
                    ? paths.transcript.lastPathComponent : nil,
                "details": paths.details.lastPathComponent,
                "transcript_timed": fm.fileExists(atPath: paths.timed.path)
                    ? paths.timed.lastPathComponent : nil,
                "subtitles_srt": fm.fileExists(atPath: paths.srt.path)
                    ? paths.srt.lastPathComponent : nil,
                "original": fm.fileExists(atPath: paths.original.path)
                    ? paths.original.lastPathComponent : nil,
            ].compactMapValues { $0 }
            meta["audio_filter"] = config.audioFilter
            meta["processed_at"] = ISO8601DateFormatter().string(from: Date())
            meta["status"] = (rawOK && cleanOK && videoOK) ? "ready" : "partial"
            if let data = try? JSONSerialization.data(
                withJSONObject: meta,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            {
                try? data.write(to: paths.meta)
            }
            try? Self.detailsMarkdown(meta).write(
                to: paths.details, atomically: true, encoding: .utf8)
            try? log.write(to: paths.log, atomically: true, encoding: .utf8)
            DispatchQueue.main.async { self.busy = false }
        }
    }

    /// HUD version: static overlay PNG + 2 fps REC-timer PNG sequence, HEVC hardware encode (small file).
    /// Safe to call from the main thread (CLI) or a background queue (app).
    static func renderHUD(
        video: URL, out: URL, tempDir: URL, meta: [String: Any], duration: Double,
        config: AppConfig, timeout: Double
    ) -> (error: String?, log: String) {
        let fm = FileManager.default
        try? fm.removeItem(at: tempDir)
        try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }
        let size = hudTargetSize(for: video)
        let k = min(size.width, size.height) / 640
        let tSize = CGSize(width: (300 * k).rounded(), height: (40 * k).rounded())
        let overlay = tempDir.appendingPathComponent("overlay.png")
        let frames = Int(duration * 2) + 2
        let draw: () -> Bool = {
            MainActor.assumeIsolated {
                let lines = HUDLines(meta: meta)
                guard
                    HUDRender.png(
                        HUDOverlayStatic(lines: lines, size: size), size: size, to: overlay)
                else { return false }
                for i in 0..<frames {
                    autoreleasepool {
                        let url = tempDir.appendingPathComponent(String(format: "t_%05d.png", i))
                        _ = HUDRender.png(
                            HUDTimer(elapsed: i / 2, dotOn: i % 2 == 0, size: tSize, k: k),
                            size: tSize, to: url)
                    }
                }
                return true
            }
        }
        let rendered = Thread.isMainThread ? draw() : DispatchQueue.main.sync(execute: draw)
        guard rendered else {
            return (T("рендер оверлея", "overlay render"), "HUD: overlay render failed\n")
        }
        let W = Int(size.width)
        let H = Int(size.height)
        let m = Int(30 * k)
        let fc =
            "[0:v]fps=30,scale=\(W):\(H),setsar=1[b];"
            + "[b][1:v]overlay=0:0:shortest=1[o];"
            + "[o][2:v]overlay=x=W-w-\(m):y=\(m):eof_action=pass[v]"
        let args = [
            "-y", "-hide_banner", "-i", video.path,
            "-loop", "1", "-framerate", "30", "-i", overlay.path,
            "-framerate", "2", "-i", tempDir.appendingPathComponent("t_%05d.png").path,
            "-filter_complex", fc, "-map", "[v]", "-map", "0:a?",
            "-c:v", "hevc_videotoolbox", "-b:v", config.hudBitrate,
            "-tag:v", "hvc1", "-c:a", "aac", "-b:a", "128k",
            "-movflags", "+faststart", out.path,
        ]
        let r = Shell.run(
            FFmpeg.resolve(config.ffmpegPath) ?? config.ffmpegPath, args, timeout: timeout)
        let log = "$ ffmpeg \(args.joined(separator: " "))\nexit=\(r.status)\n\(r.stderrTail)\n\n"
        if r.status == 0 { return (nil, log) }
        return (r.timedOut ? T("таймаут", "timeout") : "ffmpeg exit \(r.status)", log)
    }

    /// Human-readable details file (also good context for the AI editor later).
    static func detailsMarkdown(_ m: [String: Any]) -> String {
        func s(_ k: String) -> String { m[k].map { "\($0)" } ?? "—" }
        let place = m["location"] as? [String: Any]
        let w = m["weather"] as? [String: Any]
        func p(_ k: String) -> String { place?[k].map { "\($0)" } ?? "—" }
        func wv(_ k: String) -> String { w?[k].map { "\($0)" } ?? "—" }
        let dur = Int((m["duration_sec"] as? Double) ?? 0)
        var out = """
            # Video log · Day \(s("day_number")) · Record \(s("record_number"))

            - ID: \(s("id"))
            - Missed days before this one: \(s("missed_days_before"))
            - Recorded: \(s("recorded_local")) (\(s("timezone")))
            - Duration: \(dur / 60) min \(dur % 60) s
            - Camera: \(s("camera")) · \(s("video_format"))
            - Microphone: \(s("microphone"))

            ## Location
            - Place: \(p("city")), \(p("region")), \(p("country")) (\(p("countryCode")))
            - Coordinates: \(p("lat")), \(p("lon")) · source: \(p("source"))

            """
        if w != nil {
            out += """
                ## Weather (Open-Meteo)
                - \(wv("text")), \(wv("tempC")) °C (feels like \(wv("feelsC")) °C)
                - Humidity: \(wv("humidity")) % · Wind: \(wv("windKmh")) km/h · Clouds: \(wv("cloudPct")) %
                - Precipitation: \(wv("precipMm")) mm · Sunrise \(wv("sunrise")) · Sunset \(wv("sunset"))

                """
        }
        out += "\n## Pipeline\n- Status: \(s("status"))\n- LifeTrend id: \(s("lifetrend_id"))\n"
        return out
    }

    /// «ПОВТОРИТЬ» in the HUD: rerun one failed network step (LifeTrend upload or subtitles)
    /// for the last recording and update its meta.json / details.md.
    struct STTOutcome {
        var text: String?
        var provider: String?
        var error: String?
        var skipped: String?
        var log: String
    }

    /// Runs the TRANSCRIPT step; writes transcript.txt / transcript.json on success.
    static func transcribe(
        src: String, paths: LogPaths, config: AppConfig, ff: String, timeout: TimeInterval,
        onStart: () -> Void = {}
    ) -> STTOutcome {
        let tc = config.transcription
        let plan = Transcriber.plan(tc)
        let legacy = config.stt.contains(where: { $0.enabled && !$0.apiKey.isEmpty })
        if case .none(let why) = plan, !legacy {
            return STTOutcome(skipped: why, log: "skipped: \(why)")
        }
        onStart()
        var res = STTClient.Result(error: nil, log: "")
        let fm = FileManager.default

        func runServer(_ model: String) {
            let enc = Shell.run(
                ff,
                [
                    "-y", "-hide_banner", "-i", src, "-ac", "1", "-ar", "16000",
                    "-c:a", "aac", "-b:a", "48k", paths.sttTemp.path,
                ], timeout: timeout)
            if enc.status == 0 {
                res = Transcriber.viaServer(file: paths.sttTemp, model: model, cfg: tc)
            } else {
                res = STTClient.Result(error: "ffmpeg exit \(enc.status)", log: "ffmpeg fail; ")
            }
        }
        func runLocal(_ m: LocalModel) {
            let pcm = paths.dir.appendingPathComponent(".stt.f32")
            let enc = Shell.run(
                ff,
                [
                    "-y", "-hide_banner", "-i", src, "-ac", "1", "-ar", "16000",
                    "-f", "f32le", pcm.path,
                ], timeout: timeout)
            let prev = res.log
            if enc.status == 0 {
                res = Transcriber.viaLocal(pcm: pcm, model: m, language: tc.language)
            } else {
                res = STTClient.Result(error: "ffmpeg exit \(enc.status)", log: "ffmpeg fail; ")
            }
            res.log = prev + res.log
            try? fm.removeItem(at: pcm)
        }

        switch plan {
        case .server(let model):
            runServer(model)
            // Server down mid-way (auto mode) -> local model if we have one.
            if res.text == nil, tc.mode == "auto",
                let m = LocalModel.pick(tc.localModel, language: tc.language)
            {
                runLocal(m)
            }
        case .local(let m):
            runLocal(m)
        case .none:
            break
        }
        if res.text == nil && legacy {
            if !fm.fileExists(atPath: paths.sttTemp.path) {
                _ = Shell.run(
                    ff,
                    [
                        "-y", "-hide_banner", "-i", src, "-ac", "1", "-ar", "16000",
                        "-c:a", "aac", "-b:a", "48k", paths.sttTemp.path,
                    ], timeout: timeout)
            }
            let prev = res.log
            res = STTClient.transcribe(
                file: paths.sttTemp, providers: config.stt, timeout: config.sttTimeoutSec)
            res.log = prev + res.log
        }
        try? fm.removeItem(at: paths.sttTemp)
        guard let text = res.text else {
            return STTOutcome(error: res.error, log: res.log)
        }
        try? text.write(to: paths.transcript, atomically: true, encoding: .utf8)
        if let raw = res.raw { try? raw.write(to: paths.transcriptJSON) }
        return STTOutcome(text: text, provider: res.provider, log: res.log)
    }

    func retry(_ id: String, config: AppConfig) {
        guard !busy, let paths = lastPaths else { return }
        busy = true
        set(id, .running)
        queue.async {
            var meta: [String: Any] = [:]
            if let d = try? Data(contentsOf: paths.meta),
                let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
            {
                meta = o
            }
            var line = ""
            switch id {
            case "upload":
                let lt = config.lifetrend
                let r = Uploader.upload(
                    file: paths.mp3, filename: paths.mp3.lastPathComponent, url: lt.url,
                    apiKey: lt.apiKey, timeout: lt.timeoutSec, source: lt.source, tag: lt.tag)
                line = "RETRY LIFETREND: \(r.log)\n"
                if let rid = r.id {
                    meta["lifetrend_id"] = rid
                    meta["lifetrend_sent_at"] = ISO8601DateFormatter().string(from: Date())
                    self.set(id, .done)
                    DispatchQueue.main.async { self.uploadInfo = "id=\(rid)" }
                } else {
                    self.set(id, .failed(r.log))
                }
            case "subs":
                let sc = config.subtitles
                let duration = meta["duration_sec"] as? Double ?? 0
                let r = Subtitles.make(
                    mp3: paths.mp3, timed: paths.timed, srt: paths.srt, duration: duration,
                    config: sc)
                line = "RETRY SUBTITLES: \(r.log)\n"
                if r.ok {
                    meta["subtitles_model"] = sc.model
                    var f = meta["files"] as? [String: Any] ?? [:]
                    f["transcript_timed"] = paths.timed.lastPathComponent
                    f["subtitles_srt"] = paths.srt.lastPathComponent
                    meta["files"] = f
                    self.set(id, .done)
                } else {
                    self.set(id, .failed(r.log))
                }
            case "stt":
                let src =
                    FileManager.default.fileExists(atPath: paths.audioClean.path)
                    ? paths.audioClean.path : paths.audioRaw.path
                let ff = FFmpeg.resolve(config.ffmpegPath) ?? config.ffmpegPath
                let dur = meta["duration_sec"] as? Double ?? 60
                let r = Self.transcribe(
                    src: src, paths: paths, config: config, ff: ff, timeout: 120 + dur * 3)
                line = "RETRY STT: \(r.log)\n"
                if let text = r.text {
                    meta["stt_provider"] = r.provider
                    var f = meta["files"] as? [String: Any] ?? [:]
                    f["transcript"] = paths.transcript.lastPathComponent
                    meta["files"] = f
                    DispatchQueue.main.async {
                        self.lastTranscript = text
                        self.sttProvider = r.provider ?? ""
                    }
                    self.set(id, .done)
                } else if let s = r.skipped {
                    self.set(id, .skipped(s))
                } else {
                    self.set(id, .failed(r.error ?? T("ошибка", "error")))
                }
            default:
                self.set(id, .failed(T("повтор не поддерживается", "retry not supported")))
            }
            if !meta.isEmpty,
                let data = try? JSONSerialization.data(
                    withJSONObject: meta,
                    options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            {
                try? data.write(to: paths.meta)
                try? Self.detailsMarkdown(meta).write(
                    to: paths.details, atomically: true, encoding: .utf8)
            }
            if let h = try? FileHandle(forWritingTo: paths.log) {
                h.seekToEndOfFile()
                h.write(Data(line.utf8))
                try? h.close()
            }
            DispatchQueue.main.async { self.busy = false }
        }
    }

    private func set(_ id: String, _ state: StepState) {
        DispatchQueue.main.async {
            if let i = self.steps.firstIndex(where: { $0.id == id }) { self.steps[i].state = state }
        }
    }
}

// MARK: - Shell with enforced timeout

enum Shell {
    struct Result {
        let status: Int32
        let stderrTail: String
        let timedOut: Bool
    }

    static func run(_ exe: String, _ args: [String], timeout: TimeInterval) -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let errPipe = Pipe()
        p.standardError = errPipe
        p.standardOutput = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        var errData = Data()
        let lock = NSLock()
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            lock.lock()
            errData.append(d)
            if errData.count > 64_000 { errData = errData.suffix(32_000) }
            lock.unlock()
        }
        do { try p.run() } catch {
            return Result(
                status: -1, stderrTail: "launch failed: \(error.localizedDescription)",
                timedOut: false)
        }
        let deadline = Date().addingTimeInterval(timeout)
        var timedOut = false
        while p.isRunning {
            if Date() > deadline {
                timedOut = true
                p.terminate()
                Thread.sleep(forTimeInterval: 2)
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
                break
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        p.waitUntilExit()
        errPipe.fileHandleForReading.readabilityHandler = nil
        lock.lock()
        let tail = String(decoding: errData.suffix(3000), as: UTF8.self)
        lock.unlock()
        return Result(
            status: timedOut ? -9 : p.terminationStatus, stderrTail: tail, timedOut: timedOut)
    }
}

// MARK: - STT (OpenAI-compatible multipart), providers tried in order

enum STTClient {
    struct Result {
        var text: String?
        var provider: String?
        var raw: Data?
        var error: String?
        var log: String
    }

    static func transcribe(file: URL, providers: [STTProvider], timeout: TimeInterval) -> Result {
        var log = ""
        var lastErr = T("нет настроенных провайдеров", "no providers configured")
        guard let audio = try? Data(contentsOf: file) else {
            return Result(error: T("нет файла", "no file"), log: "no file")
        }
        for p in providers where p.enabled {
            if p.apiKey.isEmpty || p.url.isEmpty {
                log += "[\(p.name)] skipped: no key/url; "
                continue
            }
            let isGroq = p.url.contains("groq.com")
            var fields = ["model": p.model, "response_format": isGroq ? "verbose_json" : "json"]
            if let lang = p.language, !lang.isEmpty { fields["language"] = lang }
            let (data, status, err) = post(
                url: p.url, key: p.apiKey, fields: fields, file: audio,
                filename: "audio.m4a", mime: "audio/mp4", timeout: timeout)
            if let data, status == 200,
                let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let text = obj["text"] as? String
            {
                log += "[\(p.name)] ok; "
                return Result(
                    text: text.trimmingCharacters(in: .whitespacesAndNewlines), provider: p.name,
                    raw: data, error: nil, log: log)
            }
            let body = data.map { String(decoding: $0.prefix(300), as: UTF8.self) } ?? ""
            lastErr = "\(p.name): \(err ?? "HTTP \(status)") \(body)"
            log += "[\(p.name)] fail: \(lastErr); "
        }
        return Result(error: lastErr, log: log)
    }

    static func post(
        url: String, key: String, fields: [String: String], file: Data,
        filename: String, mime: String, timeout: TimeInterval,
        headers: [String: String]? = nil
    ) -> (Data?, Int, String?) {
        guard let u = URL(string: url) else { return (nil, 0, "bad url") }
        let boundary = "VD-\(UUID().uuidString)"
        var body = Data()
        func add(_ s: String) { body.append(s.data(using: .utf8)!) }
        for (k, v) in fields {
            add("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(v)\r\n")
        }
        add(
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\nContent-Type: \(mime)\r\n\r\n"
        )
        body.append(file)
        add("\r\n--\(boundary)--\r\n")

        var req = URLRequest(url: u, timeoutInterval: timeout)
        req.httpMethod = "POST"
        if let headers {
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        } else {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        req.setValue(
            "multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: cfg)
        let sem = DispatchSemaphore(value: 0)
        var out: (Data?, Int, String?) = (nil, 0, nil)
        session.dataTask(with: req) { d, r, e in
            out = (d, (r as? HTTPURLResponse)?.statusCode ?? 0, e?.localizedDescription)
            sem.signal()
        }.resume()
        if sem.wait(timeout: .now() + timeout + 5) == .timedOut {
            return (nil, 0, T("таймаут", "timeout"))
        }
        session.finishTasksAndInvalidate()
        return out
    }
}

// MARK: - LifeTrend upload (same contract as DJI Osmo Loader `_send_to_webhook`)

// MARK: - Timed transcript via LLM proxy (Gemini Flash accepts mp3 as input_audio)

enum Subtitles {
    static let prompt = T(
        "Транскрибируй это аудио на русском дословно. Разбей на фразы, перед каждой фразой "
            + "поставь метку времени начала в формате [mm:ss]. Каждая фраза с новой строки. "
            + "Ничего не добавляй от себя.",
        "Transcribe this audio verbatim in its original language. Split it into phrases and put "
            + "the start timestamp in [mm:ss] format before each phrase. One phrase per line. "
            + "Do not add anything of your own.")

    /// Sends mp3, writes `[mm:ss] phrase` text + SRT (end = next start, last = audio end).
    static func make(
        mp3: URL, timed: URL, srt: URL, duration: Double, config c: SubtitlesConfig
    ) -> (ok: Bool, log: String) {
        guard let data = try? Data(contentsOf: mp3), let u = URL(string: c.url) else {
            return (false, T("нет mp3/url", "no mp3/url"))
        }
        let body: [String: Any] = [
            "model": c.model,
            "messages": [
                [
                    "role": "user",
                    "content": [
                        ["type": "text", "text": prompt],
                        [
                            "type": "input_audio",
                            "input_audio": ["data": data.base64EncodedString(), "format": "mp3"],
                        ],
                    ],
                ]
            ],
        ]
        var req = URLRequest(url: u, timeoutInterval: c.timeoutSec)
        req.httpMethod = "POST"
        req.setValue("Bearer \(c.apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Default UA got HTTP 403 "error code: 1010" from the upstream provider
        req.setValue("Mozilla/5.0 VideoDiary/0.1", forHTTPHeaderField: "User-Agent")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = c.timeoutSec
        cfg.timeoutIntervalForResource = c.timeoutSec
        let session = URLSession(configuration: cfg)
        let sem = DispatchSemaphore(value: 0)
        var out: (Data?, Int, String?) = (nil, 0, nil)
        session.dataTask(with: req) { d, r, e in
            out = (d, (r as? HTTPURLResponse)?.statusCode ?? 0, e?.localizedDescription)
            sem.signal()
        }.resume()
        if sem.wait(timeout: .now() + c.timeoutSec + 5) == .timedOut {
            return (false, T("таймаут", "timeout"))
        }
        session.finishTasksAndInvalidate()

        guard out.1 == 200, let d = out.0,
            let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
            let msg = ((obj["choices"] as? [[String: Any]])?.first?["message"]) as? [String: Any],
            let text = msg["content"] as? String, !text.isEmpty
        else {
            let b = out.0.map { String(decoding: $0.prefix(300), as: UTF8.self) } ?? ""
            return (false, out.2 ?? "HTTP \(out.1) \(b)")
        }
        try? text.write(to: timed, atomically: true, encoding: .utf8)
        let cues = parse(text)
        try? toSRT(cues, duration: duration).write(to: srt, atomically: true, encoding: .utf8)
        return (true, "ok \(c.model), \(cues.count) cues")
    }

    /// Lines like "[01:05] text" or "[1:02:03] text" → (seconds, text)
    static func parse(_ text: String) -> [(Double, String)] {
        let re = try! NSRegularExpression(
            pattern: #"^\s*\[?(\d{1,2}):(\d{2})(?::(\d{2}))?\]?\s*(.*)$"#)
        var res: [(Double, String)] = []
        for line in text.components(separatedBy: .newlines) {
            let ns = line as NSString
            guard let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length))
            else { continue }
            func g(_ i: Int) -> String? {
                let r = m.range(at: i)
                return r.location == NSNotFound ? nil : ns.substring(with: r)
            }
            let a = Double(g(1) ?? "0") ?? 0
            let b = Double(g(2) ?? "0") ?? 0
            let t = g(3).map { a * 3600 + b * 60 + (Double($0) ?? 0) } ?? (a * 60 + b)
            let s = (g(4) ?? "").trimmingCharacters(in: .whitespaces)
            if !s.isEmpty { res.append((t, s)) }
        }
        return res
    }

    static func toSRT(_ cues: [(Double, String)], duration: Double) -> String {
        func ts(_ t: Double) -> String {
            let ms = Int((t * 1000).rounded())
            return String(
                format: "%02d:%02d:%02d,%03d", ms / 3_600_000, (ms / 60000) % 60, (ms / 1000) % 60,
                ms % 1000)
        }
        var out = ""
        for (i, c) in cues.enumerated() {
            var end = i + 1 < cues.count ? cues[i + 1].0 : max(duration, c.0 + 2)
            if end <= c.0 { end = c.0 + 1 }
            end = min(end, c.0 + 10)  // keep a single cue readable
            out += "\(i + 1)\n\(ts(c.0)) --> \(ts(end))\n\(c.1)\n\n"
        }
        return out
    }
}

enum Uploader {
    struct Result {
        var id: String?
        var log: String
    }

    /// `source`/`tag` are sent as multipart fields; LifeTrend prefixes the diary note with `tag`.
    static func upload(
        file: URL, filename: String, url: String, apiKey: String, timeout: TimeInterval,
        source: String = "", tag: String = ""
    ) -> Result {
        guard let data = try? Data(contentsOf: file) else {
            return Result(id: nil, log: T("нет файла", "no file"))
        }
        var fields: [String: String] = [:]
        if !source.isEmpty { fields["source"] = source }
        if !tag.isEmpty { fields["tag"] = tag }
        let (body, status, err) = STTClient.post(
            url: url, key: apiKey, fields: fields, file: data, filename: filename,
            mime: "audio/mpeg", timeout: timeout,
            headers: ["x-api-key": apiKey, "User-Agent": "Mozilla/5.0 DJI-uploader"])
        let text = body.map { String(decoding: $0.prefix(300), as: UTF8.self) } ?? ""
        if status == 200 || status == 201,
            let b = body,
            let obj = try? JSONSerialization.jsonObject(with: b) as? [String: Any],
            obj["success"] as? Bool == true
        {
            let id = obj["id"].map { "\($0)" } ?? "?"
            return Result(id: id, log: "ok id=\(id)")
        }
        return Result(id: nil, log: err ?? "HTTP \(status) \(text)")
    }
}
