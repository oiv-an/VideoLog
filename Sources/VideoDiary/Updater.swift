import AppKit
import Foundation

/// Self-updater backed by GitHub Releases (base: VoiceCapture Updater, same author).
/// - Checks `releases/latest` once a day (and on demand).
/// - Window «Что нового» with release notes.
/// - «Обновить и перезапустить»: download zip → unpack → verify bundle id/version → detached
///   script swaps the .app in place and relaunches (via launchd if our LaunchAgent is loaded).
/// - Never interrupts a recording or processing: install waits until the app is idle.
@MainActor
final class Updater: NSObject, ObservableObject {
    static let shared = Updater()
    /// Newer version on GitHub (drives the «UPDATE x.y.z» button in the recorder header).
    @Published private(set) var availableVersion: String?
    @Published private(set) var checking = false

    /// Public repo (Ivan, 2026-11-30: GitHub repo name `VideoLog`).
    static let repo = "oiv-an/VideoLog"
    static let assetSuffix = "-macOS-arm64.zip"

    struct Release {
        let version: String
        let tag: String
        let notes: String
        let assetURL: URL
        let pageURL: URL
    }

    enum UpdateError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            if case .message(let text) = self { return text }
            return nil
        }
    }

    private static let checkInterval: TimeInterval = 24 * 60 * 60
    private static let lastCheckKey = "UpdaterLastCheck"
    private static let skippedKey = "UpdaterSkippedVersion"
    private static let announcedKey = "UpdaterAnnouncedVersion"

    /// Returns true when the app is recording/processing (update must wait).
    var isBusy: () -> Bool = { false }
    private(set) var available: Release? {
        didSet { availableVersion = available?.version }
    }
    private var timer: Timer?
    private var window: UpdateWindowController?

    nonisolated static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// Header button: show the update window for the known release, or check now.
    func openAvailable() {
        if let r = available { showWindow(for: r) } else { check(userInitiated: true) }
    }

    func start() {
        // Quiet check right after launch (header button appears if a newer release exists),
        // the once-a-day popup logic stays in checkIfDue.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.checkSilently() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.checkIfDue() }
        let t = Timer(timeInterval: 60 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkIfDue() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Only updates `available` (no windows, no alerts).
    private func checkSilently() {
        Task {
            if let r = try? await Self.fetchLatest() {
                available = Self.isNewer(r.version, than: Self.currentVersion) ? r : nil
            }
        }
    }

    private func checkIfDue() {
        let last = UserDefaults.standard.double(forKey: Self.lastCheckKey)
        guard Date().timeIntervalSince1970 - last >= Self.checkInterval else { return }
        check(userInitiated: false)
    }

    func check(userInitiated: Bool) {
        guard !checking else { return }
        checking = true
        Task {
            defer { checking = false }
            do {
                let release = try await Self.fetchLatest()
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCheckKey)
                guard Self.isNewer(release.version, than: Self.currentVersion) else {
                    available = nil
                    if userInitiated { showUpToDate() }
                    return
                }
                available = release
                let d = UserDefaults.standard
                if userInitiated {
                    showWindow(for: release)
                } else if d.string(forKey: Self.skippedKey) != release.version,
                    d.string(forKey: Self.announcedKey) != release.version
                {
                    d.set(release.version, forKey: Self.announcedKey)
                    showWindow(for: release)
                }
            } catch {
                NSLog("[Updater] %@", error.localizedDescription)
                if userInitiated { showError(error) }
            }
        }
    }

    static func fetchLatest() async throws -> Release {
        var request = URLRequest(
            url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("VideoLog/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            throw UpdateError.message(
                code == 404
                    ? T("Релизов пока нет", "No releases yet")
                    : T("GitHub ответил кодом \(code)", "GitHub returned \(code)"))
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let tag = json["tag_name"] as? String,
            let page = (json["html_url"] as? String).flatMap(URL.init(string:)),
            let assets = json["assets"] as? [[String: Any]]
        else {
            throw UpdateError.message(T("Не удалось разобрать ответ GitHub", "Bad GitHub response"))
        }
        let asset = assets.first { ($0["name"] as? String)?.hasSuffix(assetSuffix) == true }
        guard let s = asset?["browser_download_url"] as? String, let assetURL = URL(string: s)
        else {
            throw UpdateError.message(
                T("В релизе \(tag) нет архива", "Release \(tag) has no archive"))
        }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        let latestNotes = json["body"] as? String ?? ""
        let notes = (try? await changesSince(currentVersion)) ?? latestNotes
        return Release(
            version: version, tag: tag, notes: notes.isEmpty ? latestNotes : notes,
            assetURL: assetURL, pageURL: page)
    }

    /// Notes of EVERY release newer than `installed`, newest first, each under its own
    /// "## x.y.z" heading — a user who skipped many versions sees all changes at once.
    static func changesSince(_ installed: String) async throws -> String {
        var request = URLRequest(
            url: URL(string: "https://api.github.com/repos/\(repo)/releases?per_page=100")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("VideoLog/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
            let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return "" }
        let items: [(String, String)] = list.compactMap { r in
            guard r["draft"] as? Bool != true, r["prerelease"] as? Bool != true,
                let tag = r["tag_name"] as? String
            else { return nil }
            let v = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            guard isNewer(v, than: installed) else { return nil }
            return (v, (r["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        }
        .sorted { isNewer($0.0, than: $1.0) }
        guard !items.isEmpty else { return "" }
        let header =
            items.count > 1
            ? T(
                "Изменения с вашей версии \(installed) (\(items.count) обновлений):\n\n",
                "Changes since your version \(installed) (\(items.count) updates):\n\n") : ""
        return header
            + items.map { "## \($0.0)\n\n\($0.1.isEmpty ? "—" : $0.1)" }.joined(separator: "\n\n")
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ s: String) -> [Int] { s.split(separator: ".").map { Int($0) ?? 0 } }
        let x = parts(a)
        let y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0
            let r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    // MARK: Install

    func install(_ release: Release, progress: @escaping (String) -> Void) async throws {
        let target = Bundle.main.bundleURL
        guard target.pathExtension == "app" else {
            throw UpdateError.message(T("Запущено не из .app", "Not running from an .app bundle"))
        }
        let parent = target.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parent.path) else {
            throw UpdateError.message(
                T("Нет прав на запись в \(parent.path)", "No write access to \(parent.path)"))
        }
        progress(T("Скачивание \(release.version)…", "Downloading \(release.version)…"))
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("VideoLogUpdate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let (downloaded, response) = try await URLSession.shared.download(from: release.assetURL)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw UpdateError.message(T("Скачивание не удалось", "Download failed"))
        }
        let zip = work.appendingPathComponent("update.zip")
        try FileManager.default.moveItem(at: downloaded, to: zip)
        progress(T("Распаковка…", "Unpacking…"))
        let unpacked = work.appendingPathComponent("unpacked")
        try Self.run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path])
        let apps = (try? FileManager.default.contentsOfDirectory(atPath: unpacked.path)) ?? []
        guard let appName = apps.first(where: { $0.hasSuffix(".app") }) else {
            throw UpdateError.message(T("В архиве нет приложения", "No app in the archive"))
        }
        let newApp = unpacked.appendingPathComponent(appName)
        guard
            let info = NSDictionary(
                contentsOf: newApp.appendingPathComponent("Contents/Info.plist")),
            info["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
            info["CFBundleShortVersionString"] as? String == release.version
        else {
            throw UpdateError.message(T("Архив не прошёл проверку", "Archive failed verification"))
        }
        try? Self.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", newApp.path])
        while isBusy() {
            progress(T("Жду окончания записи/обработки…", "Waiting for recording/processing…"))
            try await Task.sleep(nanoseconds: 3_000_000_000)
        }
        progress(T("Перезапуск…", "Relaunching…"))
        try Self.launchSwapScript(newApp: newApp, target: target, work: work)
        exit(0)  // SuccessfulExit: launchd does not restart the old binary; the script relaunches.
    }

    private static func launchSwapScript(newApp: URL, target: URL, work: URL) throws {
        let label = Autostart.label
        let script = """
            #!/bin/sh
            PID=\(ProcessInfo.processInfo.processIdentifier)
            NEW=\(q(newApp.path))
            DEST=\(q(target.path))
            WORK=\(q(work.path))
            i=0
            while kill -0 "$PID" 2>/dev/null && [ $i -lt 100 ]; do sleep 0.2; i=$((i+1)); done
            kill -9 "$PID" 2>/dev/null
            rm -rf "$DEST.old"
            if mv "$DEST" "$DEST.old" && /usr/bin/ditto "$NEW" "$DEST"; then
              rm -rf "$DEST.old"
            else
              rm -rf "$DEST"; mv "$DEST.old" "$DEST"
            fi
            /usr/bin/xattr -dr com.apple.quarantine "$DEST" 2>/dev/null
            if /bin/launchctl print "gui/$(id -u)/\(label)" >/dev/null 2>&1; then
              /bin/launchctl kickstart -k "gui/$(id -u)/\(label)"
            else
              /usr/bin/open "$DEST"
            fi
            rm -rf "$WORK"
            """
        let url = work.appendingPathComponent("swap.sh")
        try script.write(to: url, atomically: true, encoding: .utf8)
        try run("/bin/sh", ["-c", "nohup /bin/sh \(q(url.path)) >/dev/null 2>&1 &"])
    }

    private static func q(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    @discardableResult
    private static func run(_ tool: String, _ args: [String]) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw UpdateError.message("\(tool) exit \(p.terminationStatus)")
        }
        return p.terminationStatus
    }

    // MARK: UI

    private func showWindow(for release: Release) {
        if window == nil { window = UpdateWindowController() }
        window?.present(
            release: release, current: Self.currentVersion,
            onInstall: { [weak self] in self?.startInstall(release) },
            onSkip: { [weak self] in
                UserDefaults.standard.set(release.version, forKey: Self.skippedKey)
                self?.window?.close()
            },
            onLater: { [weak self] in self?.window?.close() })
    }

    private func startInstall(_ release: Release) {
        window?.setBusy(true, status: T("Подготовка…", "Preparing…"))
        Task {
            do {
                try await install(release) { [weak self] s in self?.window?.setBusy(true, status: s)
                }
            } catch {
                window?.setBusy(
                    false, status: T("Ошибка: ", "Error: ") + error.localizedDescription)
            }
        }
    }

    private func showUpToDate() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = T("Установлена последняя версия", "You are up to date")
        a.informativeText = "VideoLog \(Self.currentVersion)"
        a.runModal()
    }

    private func showError(_ error: Error) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = T("Не удалось проверить обновления", "Could not check for updates")
        a.informativeText = error.localizedDescription
        a.alertStyle = .warning
        a.runModal()
    }
}

@MainActor
final class UpdateWindowController: NSWindowController {
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let notesView = NSTextView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let installButton = NSButton(
        title: T("Обновить и перезапустить", "Update and relaunch"), target: nil, action: nil)
    private let laterButton = NSButton(title: T("Позже", "Later"), target: nil, action: nil)
    private let skipButton = NSButton(
        title: T("Пропустить версию", "Skip this version"), target: nil, action: nil)
    private var onInstall: (() -> Void)?
    private var onSkip: (() -> Void)?
    private var onLater: (() -> Void)?

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 460),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = T("Обновление VideoLog", "VideoLog update")
        window.isReleasedWhenClosed = false
        window.level = .floating
        super.init(window: window)
        build(in: window.contentView!)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func build(in content: NSView) {
        titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        titleLabel.frame = NSRect(x: 20, y: 412, width: 520, height: 26)
        content.addSubview(titleLabel)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.frame = NSRect(x: 20, y: 390, width: 520, height: 18)
        content.addSubview(subtitleLabel)
        let whatsNew = NSTextField(labelWithString: T("Что нового:", "What's new:"))
        whatsNew.font = .systemFont(ofSize: 13, weight: .medium)
        whatsNew.frame = NSRect(x: 20, y: 362, width: 520, height: 18)
        content.addSubview(whatsNew)
        let scroll = NSScrollView(frame: NSRect(x: 20, y: 80, width: 520, height: 276))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        notesView.isEditable = false
        notesView.textContainerInset = NSSize(width: 8, height: 8)
        notesView.autoresizingMask = [.width]
        notesView.frame = NSRect(origin: .zero, size: scroll.contentSize)
        scroll.documentView = notesView
        content.addSubview(scroll)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.frame = NSRect(x: 20, y: 52, width: 16, height: 16)
        content.addSubview(spinner)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.frame = NSRect(x: 42, y: 51, width: 498, height: 18)
        content.addSubview(statusLabel)
        for (b, x, w, sel) in [
            (skipButton, 14.0, 170.0, #selector(skipTapped)),
            (laterButton, 254.0, 90.0, #selector(laterTapped)),
            (installButton, 346.0, 200.0, #selector(installTapped)),
        ] {
            b.frame = NSRect(x: x, y: 12, width: w, height: 32)
            b.bezelStyle = .rounded
            b.target = self
            b.action = sel
            content.addSubview(b)
        }
        installButton.keyEquivalent = "\r"
    }

    func present(
        release: Updater.Release, current: String,
        onInstall: @escaping () -> Void, onSkip: @escaping () -> Void, onLater: @escaping () -> Void
    ) {
        self.onInstall = onInstall
        self.onSkip = onSkip
        self.onLater = onLater
        titleLabel.stringValue = T(
            "Доступна новая версия VideoLog \(release.version)",
            "VideoLog \(release.version) is available")
        subtitleLabel.stringValue = T(
            "У вас установлена версия \(current).", "You have \(current).")
        notesView.textStorage?.setAttributedString(Self.render(release.notes))
        setBusy(false, status: "")
        window?.center()
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func setBusy(_ busy: Bool, status: String) {
        statusLabel.stringValue = status
        installButton.isEnabled = !busy
        laterButton.isEnabled = !busy
        skipButton.isEnabled = !busy
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }

    private static func render(_ markdown: String) -> NSAttributedString {
        let body = NSMutableAttributedString()
        let baseFont = NSFont.systemFont(ofSize: 13)
        for rawLine in markdown.components(separatedBy: .newlines) {
            var line = rawLine
            var font = baseFont
            if let m = line.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
                line.removeSubrange(m)
                font = .systemFont(ofSize: 14, weight: .semibold)
            } else if let m = line.range(of: #"^\s*[-*]\s+"#, options: .regularExpression) {
                line.replaceSubrange(m, with: "•  ")
            }
            let rendered =
                (try? AttributedString(
                    markdown: line,
                    options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                .map { NSMutableAttributedString($0) } ?? NSMutableAttributedString(string: line)
            let range = NSRange(location: 0, length: rendered.length)
            rendered.addAttribute(.font, value: font, range: range)
            rendered.addAttribute(.foregroundColor, value: NSColor.labelColor, range: range)
            body.append(rendered)
            body.append(NSAttributedString(string: "\n", attributes: [.font: baseFont]))
        }
        return body
    }

    @objc private func installTapped() { onInstall?() }
    @objc private func laterTapped() { onLater?() }
    @objc private func skipTapped() { onSkip?() }
}
