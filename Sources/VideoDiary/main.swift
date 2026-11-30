import AVFoundation
import AppKit

/// CLI mode: build the HUD version for an existing recording folder.
/// Usage: VideoDiary --hud "<recording folder>"
func runHUDCommand(_ dirPath: String) -> Int32 {
    let fm = FileManager.default
    let dir = URL(fileURLWithPath: dirPath)
    let files = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
    guard let videoName = files.first(where: { $0.hasSuffix("video.mp4") && !$0.contains("hud") })
    else {
        print("no *video.mp4 in \(dir.path)")
        return 2
    }
    let metaName = files.first(where: { $0.hasSuffix("meta.json") })
    var meta: [String: Any] = [:]
    if let metaName, let d = try? Data(contentsOf: dir.appendingPathComponent(metaName)),
        let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
    {
        meta = o
    }
    let video = dir.appendingPathComponent(videoName)
    let out = dir.appendingPathComponent(
        videoName.replacingOccurrences(of: "video.mp4", with: "video_hud.mp4"))
    let duration = meta["duration_sec"] as? Double ?? 60
    let config = ConfigStore.load()
    let start = Date()
    let r = Processor.renderHUD(
        video: video, out: out, tempDir: dir.appendingPathComponent(".hud"), meta: meta,
        duration: duration, config: config, timeout: 120 + duration * 3)
    if let e = r.error {
        print("HUD failed: \(e)\n\(r.log.suffix(1500))")
        return 1
    }
    // record the new file in meta.json
    if let metaName {
        var files = meta["files"] as? [String: Any] ?? [:]
        files["video_hud"] = out.lastPathComponent
        meta["files"] = files
        if let d = try? JSONSerialization.data(
            withJSONObject: meta, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        {
            try? d.write(to: dir.appendingPathComponent(metaName))
        }
    }
    print(String(format: "OK %@ (%.0f s)", out.path, Date().timeIntervalSince(start)))
    return 0
}

/// CLI mode: timed transcript + SRT for an existing recording folder.
/// Usage: VideoDiary --subs "<recording folder>"
func runSubsCommand(_ dirPath: String) -> Int32 {
    let fm = FileManager.default
    let dir = URL(fileURLWithPath: dirPath)
    let files = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
    guard let mp3Name = files.first(where: { $0.hasSuffix("audio.mp3") }) else {
        print("no *audio.mp3 in \(dir.path)")
        return 2
    }
    let prefix = String(mp3Name.dropLast("audio.mp3".count))  // "" or "<base>_"
    let metaName = files.first(where: { $0.hasSuffix("meta.json") })
    var meta: [String: Any] = [:]
    if let metaName, let d = try? Data(contentsOf: dir.appendingPathComponent(metaName)),
        let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
    {
        meta = o
    }
    let config = ConfigStore.load()
    let timed = dir.appendingPathComponent(prefix + "transcript_timed.txt")
    let srt = dir.appendingPathComponent(prefix + "subtitles.srt")
    let start = Date()
    let r = Subtitles.make(
        mp3: dir.appendingPathComponent(mp3Name), timed: timed, srt: srt,
        duration: meta["duration_sec"] as? Double ?? 0, config: config.subtitles)
    guard r.ok else {
        print("SUBS failed: \(r.log)")
        return 1
    }
    if let metaName {
        var f = meta["files"] as? [String: Any] ?? [:]
        f["transcript_timed"] = timed.lastPathComponent
        f["subtitles_srt"] = srt.lastPathComponent
        meta["files"] = f
        meta["subtitles_model"] = config.subtitles.model
        if let d = try? JSONSerialization.data(
            withJSONObject: meta, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        {
            try? d.write(to: dir.appendingPathComponent(metaName))
        }
    }
    print(String(format: "OK %@ (%.0f s)", r.log, Date().timeIntervalSince(start)))
    return 0
}

/// CLI mode: full post-processing (raw/clean audio, mp4, HUD, mp3, LifeTrend upload, subtitles)
/// for a recording folder that has <base>_original.mov but was never processed
/// (e.g. the app was killed mid-recording and the .mov was remuxed by hand).
/// Usage: VideoDiary --process "<recording folder>"
func runProcessCommand(_ dirPath: String) -> Int32 {
    let dir = URL(fileURLWithPath: dirPath)
    let base = dir.lastPathComponent  // D02_R01_2026-11-17_12-11-27_QuyNhon_VN
    let paths = LogPaths(dir: dir, base: base)
    guard FileManager.default.fileExists(atPath: paths.original.path) else {
        print("no \(paths.original.lastPathComponent) in \(dir.path)")
        return 2
    }
    let parts = base.split(separator: "_").map(String.init)
    guard parts.count >= 4, let day = Int(parts[0].dropFirst()), let rec = Int(parts[1].dropFirst())
    else {
        print("bad folder name: \(base)")
        return 2
    }
    let tz = TimeZone.current
    let pf = DateFormatter()
    pf.dateFormat = "yyyy-MM-dd HH-mm-ss"
    pf.timeZone = tz
    guard let recorded = pf.date(from: parts[2] + " " + parts[3]) else {
        print("bad date in folder name: \(base)")
        return 2
    }
    let localFmt = DateFormatter()
    localFmt.dateFormat = "yyyy-MM-dd HH:mm:ss"

    // Duration / format from the file itself
    let asset = AVURLAsset(url: paths.original)
    let duration = CMTimeGetSeconds(asset.duration)
    var info = ""
    if let t = asset.tracks(withMediaType: .video).first {
        let s = t.naturalSize
        info = String(
            format: "%.0f×%.0f · %.0f FPS", abs(s.width), abs(s.height), t.nominalFrameRate)
    }

    // Location + weather now (same place, minutes later): wait up to 20 s
    let ctx = ContextService()
    ctx.refresh(force: true)
    let deadline = Date().addingTimeInterval(20)
    while (ctx.place == nil || ctx.weather == nil) && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    }
    func dict<T: Encodable>(_ v: T?) -> Any? {
        guard let v, let d = try? JSONEncoder().encode(v) else { return nil }
        return try? JSONSerialization.jsonObject(with: d)
    }
    var meta: [String: Any] = [
        "id": base, "day_number": day, "record_number": rec,
        "recorded_at": ISO8601DateFormatter().string(from: recorded),
        "recorded_local": localFmt.string(from: recorded),
        "timezone": tz.identifier,
        "duration_sec": (duration * 10).rounded() / 10,
        // no AVCaptureDevice access here (would trigger camera/mic permission prompts)
        "camera": "Камера (MacBook Pro)",
        "microphone": "Микрофон MacBook Pro",
        "video_format": info,
        "reprocessed": true,
    ]
    meta["location"] = dict(ctx.place)
    meta["weather"] = dict(ctx.weather)

    let config = ConfigStore.load()
    let modelPath =
        Bundle.main.url(forResource: "cb", withExtension: "rnnn")?.path
        ?? "/Applications/VideoDiary.app/Contents/Resources/cb.rnnn"
    let p = Processor()
    let start = Date()
    p.process(paths: paths, meta: meta, config: config, modelPath: modelPath)
    let hardStop = Date().addingTimeInterval(1800)
    while p.busy && Date() < hardStop {
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    }
    for s in p.steps { print("\(s.id): \(s.state)") }
    print(
        String(
            format: "%@ (%.0f s) upload=%@", p.busy ? "TIMEOUT" : "DONE",
            Date().timeIntervalSince(start), p.uploadInfo))
    return p.busy ? 1 : 0
}

/// CLI mode: resend an already processed recording's mp3 to LifeTrend (after a failed upload).
/// Usage: VideoDiary --upload "<recording folder>"
func runUploadCommand(_ dirPath: String) -> Int32 {
    let dir = URL(fileURLWithPath: dirPath)
    let paths = LogPaths(dir: dir, base: dir.lastPathComponent)
    guard FileManager.default.fileExists(atPath: paths.mp3.path) else {
        print("no \(paths.mp3.lastPathComponent) in \(dir.path)")
        return 2
    }
    var meta: [String: Any] = [:]
    if let d = try? Data(contentsOf: paths.meta),
        let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
    {
        meta = o
    }
    if let id = meta["lifetrend_id"] {
        print("already sent: lifetrend_id=\(id)")
        return 0
    }
    let lt = ConfigStore.load().lifetrend
    let r = Uploader.upload(
        file: paths.mp3, filename: paths.mp3.lastPathComponent, url: lt.url, apiKey: lt.apiKey,
        timeout: lt.timeoutSec, source: lt.source, tag: lt.tag)
    guard let id = r.id else {
        print("UPLOAD failed: \(r.log)")
        return 1
    }
    meta["lifetrend_id"] = id
    meta["lifetrend_sent_at"] = ISO8601DateFormatter().string(from: Date())
    if let d = try? JSONSerialization.data(
        withJSONObject: meta, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    {
        try? d.write(to: paths.meta)
    }
    print("OK lifetrend_id=\(id)")
    return 0
}

/// CLI: transcribe any audio/video file with the configured TRANSCRIPT settings.
/// Usage: VideoDiary --stt <file> [local|server|auto] [model]
func runSTTCommand(_ path: String, mode: String?, model: String?) -> Int32 {
    var config = ConfigStore.load()
    if let mode { config.transcription.mode = mode }
    if let model {
        if config.transcription.mode == "server" {
            config.transcription.serverModel = model
        } else {
            config.transcription.localModel = model
        }
    }
    let src = URL(fileURLWithPath: path)
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("vd-stt-\(UUID())")
    try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let paths = LogPaths(dir: tmp, base: "cli")
    let ff = FFmpeg.resolve(config.ffmpegPath) ?? config.ffmpegPath
    let start = Date()
    let r = Processor.transcribe(
        src: src.path, paths: paths, config: config, ff: ff, timeout: 1800)
    print(r.log)
    guard let text = r.text else {
        print("STT failed: \(r.skipped ?? r.error ?? "?")")
        return 1
    }
    print(
        String(
            format: "OK via %@ (%.1f s)\n%@", r.provider ?? "?", Date().timeIntervalSince(start),
            text))
    return 0
}

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--stt"), i + 1 < args.count {
    _ = NSApplication.shared  // NSSpellChecker in text fixers
    let mode = i + 2 < args.count ? args[i + 2] : nil
    let model = i + 3 < args.count ? args[i + 3] : nil
    exit(runSTTCommand(args[i + 1], mode: mode, model: model))
}
if let i = args.firstIndex(of: "--upload"), i + 1 < args.count {
    exit(runUploadCommand(args[i + 1]))
}
if let i = args.firstIndex(of: "--process"), i + 1 < args.count {
    _ = NSApplication.shared  // AppKit context for HUD rendering
    exit(runProcessCommand(args[i + 1]))
}
if let i = args.firstIndex(of: "--subs"), i + 1 < args.count {
    exit(runSubsCommand(args[i + 1]))
}
if let i = args.firstIndex(of: "--hud"), i + 1 < args.count {
    _ = NSApplication.shared  // AppKit context for SwiftUI ImageRenderer
    exit(runHUDCommand(args[i + 1]))
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)  // no Dock icon, only the floating orb
    app.run()
}
