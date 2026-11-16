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

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--hud"), i + 1 < args.count {
    _ = NSApplication.shared  // AppKit context for SwiftUI ImageRenderer
    exit(runHUDCommand(args[i + 1]))
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)  // no Dock icon, only the floating orb
app.run()
