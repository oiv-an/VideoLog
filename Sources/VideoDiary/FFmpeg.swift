import AppKit
import Foundation

/// ffmpeg is required (RNNoise clean audio, mp4, HUD, mp3). Not bundled (Ivan, 2026-11-30):
/// we find an existing one or install a static arm64 build with one button.
final class FFmpeg: ObservableObject {
    static let shared = FFmpeg()

    /// Static macOS arm64 build (LGPL-compatible usage: separate executable, not linked).
    static let downloadURL = URL(
        string: "https://ffmpeg.martin-riedl.de/redirect/latest/macos/arm64/release/ffmpeg.zip")!
    /// Our own copy: ~/Library/Application Support/VideoDiary/bin/ffmpeg
    static let ownDir = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("VideoDiary/bin")
    static var ownPath: String { ownDir.appendingPathComponent("ffmpeg").path }

    @Published var path: String?
    @Published var installing = false
    @Published var status = ""

    /// First executable ffmpeg: configured path → own copy → Homebrew → /usr/local.
    static func resolve(_ configured: String) -> String? {
        let fm = FileManager.default
        for p in [configured, ownPath, "/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
        where !p.isEmpty && fm.isExecutableFile(atPath: p) {
            return p
        }
        return nil
    }

    func refresh(_ configured: String) {
        path = Self.resolve(configured)
        if path != nil && !installing { status = "" }
    }

    /// Download → unzip → make runnable → verify `ffmpeg -version`.
    func install(onDone: @escaping (String?) -> Void = { _ in }) {
        guard !installing else { return }
        installing = true
        status = T("Скачиваю ffmpeg…", "Downloading ffmpeg…")
        let task = URLSession.shared.downloadTask(with: Self.downloadURL) { tmp, resp, err in
            var result: String?
            var msg = ""
            defer {
                DispatchQueue.main.async {
                    self.installing = false
                    self.status = result == nil ? msg : ""
                    if let result { self.path = result }
                    onDone(result)
                }
            }
            guard let tmp, (resp as? HTTPURLResponse)?.statusCode == 200 else {
                msg = T("Не удалось скачать ffmpeg: ", "ffmpeg download failed: ") + (err?.localizedDescription ?? "HTTP")
                return
            }
            let fm = FileManager.default
            let zip = fm.temporaryDirectory.appendingPathComponent("vd-ffmpeg-\(UUID()).zip")
            let unz = fm.temporaryDirectory.appendingPathComponent("vd-ffmpeg-\(UUID())")
            defer {
                try? fm.removeItem(at: zip)
                try? fm.removeItem(at: unz)
            }
            do {
                try fm.moveItem(at: tmp, to: zip)
                try fm.createDirectory(at: Self.ownDir, withIntermediateDirectories: true)
            } catch {
                msg = "ffmpeg: \(error.localizedDescription)"
                return
            }
            DispatchQueue.main.async { self.status = T("Распаковываю ffmpeg…", "Unpacking ffmpeg…") }
            let u = Shell.run("/usr/bin/ditto", ["-x", "-k", zip.path, unz.path], timeout: 120)
            let found = (fm.enumerator(atPath: unz.path)?.allObjects as? [String] ?? [])
                .first { ($0 as NSString).lastPathComponent == "ffmpeg" }
            guard u.status == 0, let found else {
                msg = T("ffmpeg: архив не распакован ", "ffmpeg: unpack failed ") + "(\(u.stderrTail.suffix(200)))"
                return
            }
            let dst = Self.ownPath
            try? fm.removeItem(atPath: dst)
            do {
                try fm.moveItem(atPath: unz.appendingPathComponent(found).path, toPath: dst)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dst)
            } catch {
                msg = "ffmpeg: \(error.localizedDescription)"
                return
            }
            _ = Shell.run("/usr/bin/xattr", ["-d", "com.apple.quarantine", dst], timeout: 10)
            // Apple Silicon refuses unsigned binaries: ad-hoc sign if the signature is missing.
            if Shell.run("/usr/bin/codesign", ["-v", dst], timeout: 20).status != 0 {
                _ = Shell.run("/usr/bin/codesign", ["--force", "--sign", "-", dst], timeout: 30)
            }
            let v = Shell.run(dst, ["-hide_banner", "-version"], timeout: 20)
            guard v.status == 0 else {
                msg = T("ffmpeg установлен, но не запускается", "ffmpeg installed but does not run") + " (exit \(v.status))"
                return
            }
            result = dst
        }
        task.resume()
    }

    /// Let the user point to an existing ffmpeg binary.
    func choose(onDone: @escaping (String?) -> Void) {
        let panel = NSOpenPanel()
        panel.title = T("Где лежит ffmpeg?", "Where is ffmpeg?")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/opt/homebrew/bin")
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url,
            FileManager.default.isExecutableFile(atPath: url.path)
        else { return onDone(nil) }
        path = url.path
        status = ""
        onDone(url.path)
    }
}
