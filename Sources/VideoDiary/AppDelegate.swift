import AVFoundation
import AppKit
import ServiceManagement
import SwiftUI

/// Borderless panel that can still become key (needed for pickers / keyboard in the HUD).
final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Hosting view for the orb: native drag (window follows the cursor exactly) + click to toggle.
/// SwiftUI gestures are not used here because they lose the window when the cursor outruns it.
final class OrbHostingView<V: View>: NSHostingView<V> {
    var onClick: () -> Void = {}
    var onMoved: () -> Void = {}

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }

    override func mouseDown(with event: NSEvent) {
        guard let win = window else { return }
        let startMouse = NSEvent.mouseLocation
        let startOrigin = win.frame.origin
        var dragged = false
        // Local tracking loop: runs until mouse up, no lag, no lost events.
        while let e = win.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let m = NSEvent.mouseLocation
            let dx = m.x - startMouse.x
            let dy = m.y - startMouse.y
            if e.type == .leftMouseUp { break }
            if !dragged && hypot(dx, dy) < 4 { continue }
            dragged = true
            win.setFrameOrigin(NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
        }
        if dragged { onMoved() } else { onClick() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let capture = CaptureManager()
    let processor = Processor()
    let model = AppModel()
    let context = ContextService()
    var orbPanel: NSPanel!
    var hudPanel: KeyPanel!

    /// Autostart + restart-on-crash is done by the LaunchAgent
    /// ~/Library/LaunchAgents/pro.ivol.videodiary.plist (installed by build.sh, KeepAlive).
    /// The old SMAppService login item would start a second copy at login -> remove it.
    private func registerLoginItem() {
        let svc = SMAppService.mainApp
        if svc.status == .enabled {
            do { try svc.unregister() } catch {
                NSLog("VideoDiary login item unregister: \(error)")
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Single instance: launchd (KeepAlive) + manual `open` must not give two orbs.
        // Exit code 0 => launchd does not restart this duplicate (SuccessfulExit=false).
        let me = ProcessInfo.processInfo.processIdentifier
        if NSRunningApplication.runningApplications(withBundleIdentifier: "pro.ivol.videodiary")
            .contains(where: { $0.processIdentifier != me && !$0.isTerminated })
        {
            exit(0)
        }
        ProcessInfo.processInfo.disableAutomaticTermination("VideoDiary always on")
        ProcessInfo.processInfo.disableSuddenTermination()
        registerLoginItem()
        model.config = ConfigStore.load()
        model.capture = capture
        model.processor = processor
        model.context = context
        context.refresh()
        model.toggleHUD = { [weak self] in self?.toggleHUD() }
        model.refreshDay()
        buildOrb()
        buildHUD()
    }

    // MARK: Orb (always on top, every Space, draggable)

    private func buildOrb() {
        let size: CGFloat = 76
        let screen = NSScreen.main?.visibleFrame ?? .init(x: 0, y: 0, width: 1440, height: 900)
        let saved = UserDefaults.standard.string(forKey: "orbOrigin").map(NSPointFromString)
        let origin = saved ?? NSPoint(x: screen.maxX - size - 24, y: screen.midY)
        orbPanel = NSPanel(
            contentRect: NSRect(origin: origin, size: .init(width: size, height: size)),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        orbPanel.level = .statusBar
        orbPanel.hidesOnDeactivate = false
        orbPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        orbPanel.isOpaque = false
        orbPanel.backgroundColor = .clear
        orbPanel.hasShadow = false
        orbPanel.isMovableByWindowBackground = false
        let host = OrbHostingView(
            rootView: OrbView().environmentObject(model)
                .environmentObject(capture).environmentObject(processor))
        host.onClick = { [weak self] in self?.toggleHUD() }
        host.onMoved = { [weak self] in
            guard let f = self?.orbPanel.frame else { return }
            UserDefaults.standard.set(NSStringFromPoint(f.origin), forKey: "orbOrigin")
        }
        orbPanel.contentView = host
        orbPanel.orderFrontRegardless()
    }

    // MARK: HUD

    private func buildHUD() {
        hudPanel = KeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 640),
            styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
        hudPanel.level = .floating
        hudPanel.hidesOnDeactivate = false  // NSPanel hides on app deactivation by default
        hudPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hudPanel.isOpaque = false
        hudPanel.backgroundColor = .clear
        hudPanel.hasShadow = true
        hudPanel.isMovableByWindowBackground = true
        hudPanel.minSize = NSSize(width: 620, height: 540)
        hudPanel.contentView = NSHostingView(
            rootView: HUDView().environmentObject(model)
                .environmentObject(capture).environmentObject(processor)
                .environmentObject(context))
        hudPanel.setFrameAutosaveName("VideoDiaryHUD")
        if !hudPanel.setFrameUsingName("VideoDiaryHUD") { hudPanel.center() }
    }

    func toggleHUD() {
        if hudPanel.isVisible {
            if capture.isRecording { return }  // never hide controls mid-recording
            hudPanel.orderOut(nil)
            capture.stop()
        } else {
            model.refreshDay()
            context.refresh()
            NSApp.activate(ignoringOtherApps: true)
            hudPanel.makeKeyAndOrderFront(nil)
            capture.start()
        }
    }
}

/// Glue between UI, capture and processing.
final class AppModel: ObservableObject {
    @Published var config = AppConfig.defaults
    @Published var dayNumber = 1
    @Published var todayCount = 0
    @Published var rootInUse = ""
    @Published var player: AVAudioPlayer?
    @Published var playing: String = ""  // "raw" | "clean" | ""
    weak var capture: CaptureManager?
    weak var processor: Processor?
    weak var context: ContextService?
    var recordNumber: Int { todayCount + 1 }
    var toggleHUD: () -> Void = {}
    private var currentPaths: LogPaths?
    private var startDate = Date()

    var modelPath: String {
        Bundle.main.url(forResource: "cb", withExtension: "rnnn")?.path
            ?? (FileManager.default.currentDirectoryPath + "/Resources/models/cb.rnnn")
    }

    /// Configured root if its volume is mounted, else local fallback.
    func root() -> URL {
        let fm = FileManager.default
        let primary = URL(fileURLWithPath: config.outputRoot)
        let parent = primary.deletingLastPathComponent().path
        if fm.fileExists(atPath: parent) {
            try? fm.createDirectory(at: primary, withIntermediateDirectories: true)
            if fm.isWritableFile(atPath: primary.path) {
                rootInUse = primary.path
                return primary
            }
        }
        let fb = URL(fileURLWithPath: config.fallbackRoot)
        try? fm.createDirectory(at: fb, withIntermediateDirectories: true)
        rootInUse = fb.path + "  (диск RAID не найден)"
        return fb
    }

    static let dayFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
    static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH-mm-ss"
        return f
    }()

    /// "Video log, day N": N = number of date folders (including today).
    func refreshDay() {
        let r = root()
        let fm = FileManager.default
        let today = Self.dayFmt.string(from: Date())
        let days = ((try? fm.contentsOfDirectory(atPath: r.path)) ?? [])
            .filter { $0.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil }
        dayNumber = days.contains(today) ? days.count : days.count + 1
        let todayDir = r.appendingPathComponent(today).path
        todayCount =
            ((try? fm.contentsOfDirectory(atPath: todayDir)) ?? []).filter { !$0.hasPrefix(".") }
            .count
    }

    func toggleRecord() {
        guard let capture, let processor else { return }
        if capture.isRecording {
            capture.stopRecording()
            return
        }
        guard !processor.busy else { return }
        stopPlayback()
        refreshDay()
        let now = Date()
        let day = dayNumber
        let rec = recordNumber
        let place = context?.place
        let weather = context?.weather
        // D01_R02_2026-11-16_11-13-06_NhaTrang_VN  (ASCII only)
        var parts = [
            String(format: "D%02d", day), String(format: "R%02d", rec),
            Self.dayFmt.string(from: now), Self.timeFmt.string(from: now),
        ]
        let city = ContextService.slug(place?.city)
        if !city.isEmpty { parts.append(city) }
        if let cc = place?.countryCode, !cc.isEmpty { parts.append(cc.uppercased()) }
        let base = parts.joined(separator: "_")
        let dir = root().appendingPathComponent(Self.dayFmt.string(from: now))
            .appendingPathComponent(base)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            capture.error = "Не могу создать папку: \(error.localizedDescription)"
            return
        }
        let paths = LogPaths(dir: dir, base: base)
        currentPaths = paths
        startDate = now
        let cam = capture.currentCameraName
        let mic = capture.currentMicName
        let info = capture.videoInfo
        let localFmt = DateFormatter()
        localFmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        func dict<T: Encodable>(_ v: T?) -> Any? {
            guard let v, let d = try? JSONEncoder().encode(v) else { return nil }
            return try? JSONSerialization.jsonObject(with: d)
        }
        capture.startRecording(to: paths.original) { [weak self] _, err in
            guard let self else { return }
            if let err { capture.error = "Запись: \(err.localizedDescription)" }
            let dur = Date().timeIntervalSince(self.startDate)
            var meta: [String: Any] = [
                "id": base,
                "day_number": day,
                "record_number": rec,
                "recorded_at": ISO8601DateFormatter().string(from: now),
                "recorded_local": localFmt.string(from: now),
                "timezone": TimeZone.current.identifier,
                "duration_sec": (dur * 10).rounded() / 10,
                "camera": cam, "microphone": mic, "video_format": info,
            ]
            meta["location"] = dict(place)
            meta["weather"] = dict(weather)
            processor.process(
                paths: paths, meta: meta, config: self.config, modelPath: self.modelPath)
            self.refreshDay()
        }
    }

    // A/B listening of raw vs clean track
    func play(_ which: String) {
        guard let paths = processor?.lastPaths else { return }
        if playing == which {
            stopPlayback()
            return
        }
        let url = which == "raw" ? paths.audioRaw : paths.audioClean
        let pos = player?.currentTime ?? 0
        player?.stop()
        guard let p = try? AVAudioPlayer(contentsOf: url) else { return }
        p.currentTime = min(pos, p.duration)  // keep position when switching A/B
        p.play()
        player = p
        playing = which
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        playing = ""
    }

    func openFolder() {
        let url = processor?.lastDir ?? root()
        NSWorkspace.shared.open(url)
    }
}

extension LogPaths {
    func `let`<T>(_ f: (LogPaths) -> T) -> T { f(self) }
}
