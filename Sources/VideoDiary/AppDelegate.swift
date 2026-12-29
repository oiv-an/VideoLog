import AVFoundation
import AppKit
import ServiceManagement
import SwiftUI

/// Borderless panel that can still become key (needed for pickers / keyboard in the HUD).
final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    // AppKit keeps windows below the menu bar and pushes tall ones down; Ivan wants to move
    // the recorder freely («выше не могу поднять окно»). Only keep ~40 px of it on screen.
    override func constrainFrameRect(_ r: NSRect, to screen: NSScreen?) -> NSRect {
        guard let s = (screen ?? self.screen ?? NSScreen.main)?.frame else { return r }
        var f = r
        f.origin.y = min(f.origin.y, s.maxY - 40)  // title strip can't vanish above the screen
        return f
    }
}

/// HUD content: the first click on an inactive panel goes straight to the button
/// (no "click once to focus, click again to press").
final class FirstClickHostingView<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Hosting view for the orb: native drag (window follows the cursor exactly) + click to toggle.
/// SwiftUI gestures are not used here because they lose the window when the cursor outruns it.
final class OrbHostingView<V: View>: NSHostingView<V> {
    var onClick: () -> Void = {}
    var onMoved: () -> Void = {}
    var menuProvider: () -> NSMenu? = { nil }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = menuProvider() else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    // Only the visible 72 px circle reacts; the transparent glow margin passes clicks through.
    override func hitTest(_ point: NSPoint) -> NSView? {
        hypot(point.x - frame.midX, point.y - frame.midY) <= 38 ? self : nil
    }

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

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let capture = CaptureManager()
    let processor = Processor()
    let model = AppModel()
    let context = ContextService()
    var orbPanel: NSPanel!
    var hudPanel: KeyPanel!
    private let settingsHost = WindowHost()
    private let wizardHost = WindowHost()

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
        // Started from the DMG / Downloads → offer to move to Applications and relaunch there.
        if AppMover.moveIfNeeded() { exit(0) }
        ProcessInfo.processInfo.disableAutomaticTermination("VideoDiary always on")
        ProcessInfo.processInfo.disableSuddenTermination()
        registerLoginItem()
        model.config = ConfigStore.load()
        capture.setTargetRatio(FrameCrop.from(model.config.frame).ratio)
        capture.setFaceFraming(model.config.faceFraming, follow: model.config.faceFollow)
        model.capture = capture
        model.processor = processor
        model.context = context
        context.refresh()
        model.toggleHUD = { [weak self] in self?.toggleHUD() }
        model.openSettings = { [weak self] in self?.showSettings() }
        model.refreshDay()
        FFmpeg.shared.refresh(model.config.ffmpegPath)
        buildMainMenu()
        buildOrb()
        buildHUD()
        // Monitors connect/disconnect after reboot -> pull windows back onto a visible screen.
        let nc = NotificationCenter.default
        nc.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil,
            queue: .main
        ) { [weak self] _ in self?.ensureOnScreen() }
        // Window left open overnight: new day → fresh header, no result of yesterday's record.
        nc.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) {
            [weak self] _ in
            guard let self, self.hudPanel.isVisible, !self.capture.isRecording else { return }
            self.model.clearStaleResult()
            self.model.refreshDay()
        }
        nc.addObserver(forName: .showWizard, object: nil, queue: .main) { [weak self] _ in
            self?.showWizard()
        }
        nc.addObserver(forName: .showSettings, object: nil, queue: .main) { [weak self] _ in
            self?.showSettings()
        }
        Updater.shared.isBusy = { [weak self] in
            guard let self else { return false }
            return self.capture.isRecording || self.processor.busy
        }
        Updater.shared.isInUse = { [weak self] in
            guard let self else { return true }
            let windows = [self.hudPanel, self.settingsHost.window, self.wizardHost.window]
            return self.capture.isRecording || self.processor.busy || FFmpeg.shared.installing
                || SettingsModel.modelDownloadRunning
                || NSApp.modalWindow != nil
                || windows.contains { $0.map { $0.isVisible || $0.isMiniaturized } ?? false }
        }
        Updater.shared.start()
        if model.config.setupDone {
            Autostart.apply(enabled: model.config.launchAtLogin)
        } else {
            showWizard()
        }
    }

    // MARK: Settings / wizard / menu

    private func apply(_ cfg: AppConfig) {
        model.config = cfg
        capture.setTargetRatio(FrameCrop.from(cfg.frame).ratio)
        capture.setFaceFraming(cfg.faceFraming, follow: cfg.faceFollow)
        ConfigStore.save(cfg)
        FFmpeg.shared.refresh(cfg.ffmpegPath)
        model.refreshDay()
        Autostart.apply(enabled: cfg.launchAtLogin)
    }

    func showSettings() {
        let s = SettingsModel(cfg: model.config)
        s.onSave = { [weak self] in self?.apply($0) }
        settingsHost.show(
            title: T("Настройки VideoLog", "VideoLog Settings"),
            size: NSSize(width: 680, height: 760),
            view: SettingsView(s: s, close: { [weak self] in self?.settingsHost.close() }))
    }

    func showWizard() {
        let s = SettingsModel(cfg: model.config)
        s.checkServer()
        s.onSave = { [weak self] in self?.apply($0) }
        wizardHost.show(
            title: "VideoLog", size: NSSize(width: 620, height: 520),
            view: WizardView(s: s, finish: { [weak self] in self?.wizardHost.close() }))
    }

    private func orbMenu() -> NSMenu {
        let m = NSMenu()
        func item(_ t: String, _ a: Selector) {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: "")
            i.target = self
            m.addItem(i)
        }
        item(T("Открыть окно записи", "Open recorder"), #selector(menuToggleHUD))
        item(T("Открыть папку записей", "Open recordings folder"), #selector(menuOpenFolder))
        m.addItem(.separator())
        item(T("Настройки…", "Settings…"), #selector(menuSettings))
        item(T("Проверить обновления…", "Check for updates…"), #selector(menuUpdates))
        m.addItem(.separator())
        item(T("Завершить VideoLog", "Quit VideoLog"), #selector(menuQuit))
        return m
    }

    /// Edit menu so ⌘C/⌘V/⌘A work in settings text fields (accessory apps have no menu bar).
    private func buildMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: T("Настройки…", "Settings…"), action: #selector(menuSettings),
            keyEquivalent: ",")
        appMenu.items.last?.target = self
        appItem.submenu = appMenu
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(
            withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    @objc private func menuToggleHUD() { toggleHUD() }
    @objc private func menuOpenFolder() { NSWorkspace.shared.open(model.root()) }
    @objc private func menuSettings() { showSettings() }
    @objc private func menuUpdates() { Updater.shared.checkNow() }
    @objc private func menuQuit() {
        if capture.isRecording || processor.busy {
            let a = NSAlert()
            a.messageText = T("Идёт запись или обработка", "Recording or processing in progress")
            a.informativeText = T(
                "Дождитесь окончания, иначе файл будет испорчен.",
                "Wait until it finishes, otherwise the file will be broken.")
            NSApp.activate(ignoringOtherApps: true)
            a.runModal()
            return
        }
        // Exit 0 = launchd (SuccessfulExit=false) does not restart us until next login.
        exit(0)
    }

    /// Screen closest to the window center (works for hidden / off-screen windows too).
    private func nearestScreen(_ win: NSWindow) -> NSScreen? {
        let center = NSPoint(x: win.frame.midX, y: win.frame.midY)
        func dist(_ s: NSScreen) -> CGFloat {
            let v = s.visibleFrame
            let dx = max(v.minX - center.x, 0, center.x - v.maxX)
            let dy = max(v.minY - center.y, 0, center.y - v.maxY)
            return hypot(dx, dy)
        }
        return NSScreen.screens.min(by: { dist($0) < dist($1) })
    }

    /// Moves a window onto the nearest screen if its header or most of it is off-screen.
    /// `fully` = every edge must be visible.
    private func clamp(_ win: NSWindow?, fully: Bool = false) {
        guard let win, let screen = nearestScreen(win) else { return }
        let v = screen.visibleFrame
        // Taller than the screen (old autosaved 9:16 frame): shrink first, otherwise either the
        // header or the record button stays outside.
        if win.frame.height > v.height {
            var r = win.frame
            r.size.height = v.height - 16
            r.origin.y = v.minY + 8
            win.setFrame(r, display: win.isVisible)
        }
        let f = win.frame
        // A recorder pushed partly above / below by the user stays where he put it, as long as
        // the header (✕, drag strip) can still be reached.
        let headerReachable = f.maxY <= screen.frame.maxY + 20
        let mostlyVisible = screen.frame.intersection(f).height >= min(120, f.height)
        if fully ? v.contains(f) : (headerReachable && mostlyVisible) { return }
        let x = min(max(f.minX, v.minX), v.maxX - f.width)
        let y = min(max(f.minY, v.minY), v.maxY - f.height)
        win.setFrameOrigin(NSPoint(x: x, y: y))
    }

    /// The recorder may never be taller than its screen: a 9:16 preview at full window width
    /// needs ~1300 pt and pushed the header with ✕ above the screen.
    private func updateHUDCap() {
        guard let hudPanel, let screen = nearestScreen(hudPanel) else { return }
        let h = screen.visibleFrame.height - 16
        if model.hudMaxHeight != h { model.hudMaxHeight = h }
    }

    private var lastHUDHeight: CGFloat = 0
    private var settling = false
    private var screenChanged = false
    /// Call after any resize or screen change. Waits for the layout and for the mouse button to
    /// be released (never fights the cursor), then brings the window back if it does not fit.
    /// The size itself belongs to the user: no snapping to the content, the video adapts.
    private func settleHUD() {
        if settling { return }
        settling = true
        settleLater(byUser: false)
    }

    private func settleLater(byUser: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            if NSEvent.pressedMouseButtons != 0 { return self.settleLater(byUser: true) }
            self.settling = false
            guard let win = self.hudPanel else { return }
            // Grown by its own content (pipeline steps) or moved to another screen → keep every
            // edge visible. Resized / dragged by the user within one screen → only make sure it
            // fits and the header is reachable.
            let grew = win.frame.height > self.lastHUDHeight + 1
            self.clamp(win, fully: self.screenChanged || (grew && !byUser))
            self.screenChanged = false
            self.updateHUDCap()
            self.lastHUDHeight = win.frame.height
        }
    }

    private func ensureOnScreen() {
        orbPanel?.setFrameOrigin(orbHome())
        updateHUDCap()
        clamp(hudPanel)
        orbPanel?.orderFrontRegardless()
    }

    /// Ivan: orb always hangs on the right edge, vertical middle, of the PRIMARY screen
    /// (the one with the menu bar = NSScreen.screens[0]). Saved positions are ignored.
    /// Window = orb (72) + transparent glow margin (24 each side), see OrbView.canvas.
    private let orbSize: CGFloat = OrbView.canvas
    private func orbHome() -> NSPoint {
        let v =
            NSScreen.screens.first?.visibleFrame ?? .init(x: 0, y: 0, width: 1440, height: 900)
        // glow margin already gives ~24 px between the circle and the screen edge
        return NSPoint(x: v.maxX - orbSize, y: v.midY - orbSize / 2)
    }

    // MARK: Orb (always on top, every Space, draggable)

    private func buildOrb() {
        let size = orbSize
        UserDefaults.standard.removeObject(forKey: "orbOrigin")
        orbPanel = NSPanel(
            contentRect: NSRect(origin: orbHome(), size: .init(width: size, height: size)),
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
        host.onMoved = {}  // dragging is temporary: launch / screen change returns it home
        host.menuProvider = { [weak self] in self?.orbMenu() }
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
        // false: with true AppKit may take a mouse-down on SwiftUI buttons as the start of a
        // window drag and swallow the click (✕ needed several clicks). The header has its own
        // drag (WindowDrag).
        hudPanel.isMovableByWindowBackground = false
        hudPanel.minSize = NSSize(width: 620, height: 540)
        // Default sizingOptions are REQUIRED here: they cap the window at the SwiftUI content
        // size. With `sizingOptions = []` (v1.0.9–1.0.11) the borderless window grew to its old
        // autosaved size → huge semi-transparent frame around the recorder (Ivan, 06:27).
        // The lag fix is CaptureMeter (meter/timer no longer re-render the whole HUD).
        let host = FirstClickHostingView(
            rootView: HUDView().environmentObject(model)
                .environmentObject(capture).environmentObject(processor)
                .environmentObject(context))
        hudPanel.contentView = host
        hudPanel.setFrameAutosaveName("VideoDiaryHUD")
        if !hudPanel.setFrameUsingName("VideoDiaryHUD") { hudPanel.center() }
        updateHUDCap()
        clamp(hudPanel)
        lastHUDHeight = hudPanel.frame.height
        let nc = NotificationCenter.default
        nc.addObserver(
            forName: NSWindow.didResizeNotification, object: hudPanel, queue: .main
        ) { [weak self] _ in
            // Next runloop turn: never move the window from inside its own layout pass.
            DispatchQueue.main.async { self?.settleHUD() }
        }
        nc.addObserver(
            forName: NSWindow.didChangeScreenNotification, object: hudPanel, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async {
                self?.screenChanged = true
                self?.settleHUD()
            }
        }
    }

    func toggleHUD() {
        if hudPanel.isVisible {
            if capture.isRecording { return }  // never hide controls mid-recording
            hudPanel.orderOut(nil)
            capture.stop()
            model.clearResult()  // seen → the next open starts clean
        } else {
            model.clearStaleResult()
            model.refreshDay()
            context.refresh()
            NSApp.activate(ignoringOtherApps: true)
            updateHUDCap()
            clamp(hudPanel)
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
    /// Consecutive calendar days without recordings right before today (0 = yesterday recorded).
    @Published var missedDays = 0
    /// Recorder height limit = visible height of the screen it is on (set by AppDelegate).
    @Published var hudMaxHeight: CGFloat = 800
    @Published var rootInUse = ""
    @Published var player: AVAudioPlayer?
    @Published var playing: String = ""  // "raw" | "clean" | ""
    weak var capture: CaptureManager?
    weak var processor: Processor?
    weak var context: ContextService?
    var recordNumber: Int { todayCount + 1 }
    var toggleHUD: () -> Void = {}
    var openSettings: () -> Void = {}

    /// Frame crop chosen from the recorder buttons: persists to config.json and re-picks the
    /// camera format for the new aspect (only while not recording).
    func setFrame(_ f: FrameCrop) {
        guard capture?.isRecording != true, config.frame != f.rawValue else { return }
        config.frame = f.rawValue
        ConfigStore.save(config)
        capture?.setTargetRatio(f.ratio)
    }

    /// Rule-of-thirds grid over the LIVE PREVIEW only (never in the processed video / HUD
    /// render). Ivan: click → shows for 10 s with a countdown, then disappears by itself.
    static let gridSeconds = 10
    @Published var gridLeft = 0  // > 0 = grid visible, seconds left
    private var gridTimer: Timer?

    func toggleGrid() {
        if gridLeft > 0 { return hideGrid() }  // click while visible = hide now
        gridLeft = Self.gridSeconds
        gridTimer?.invalidate()
        gridTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.gridLeft -= 1
            if self.gridLeft <= 0 { self.hideGrid() }
        }
    }

    func hideGrid() {
        gridTimer?.invalidate()
        gridTimer = nil
        gridLeft = 0
    }

    /// EXPERIMENTAL face framing toggle from the recorder.
    func setFaceFraming(_ on: Bool, follow: Bool = false) {
        guard capture?.isRecording != true else { return }
        config.faceFraming = on
        config.faceFollow = on && follow
        ConfigStore.save(config)
        capture?.setFaceFraming(on, follow: follow)
    }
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
        rootInUse = fb.path + T("  (основной диск не найден)", "  (main drive not found)")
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

    /// Non-empty "yyyy-MM-dd" folders in BOTH roots (RAID + local fallback), so a day recorded
    /// while the RAID was unmounted still counts.
    private func recordedDays() -> Set<String> {
        let fm = FileManager.default
        var out = Set<String>()
        for root in [config.outputRoot, config.fallbackRoot] {
            for name in (try? fm.contentsOfDirectory(atPath: root)) ?? []
            where name.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
                let items = (try? fm.contentsOfDirectory(atPath: root + "/" + name)) ?? []
                if items.contains(where: { !$0.hasPrefix(".") }) { out.insert(name) }
            }
        }
        return out
    }

    /// "Video log, day N": N = calendar days since the first recorded day (day 1), skipped days
    /// included. missedDays = how many days right before today have no recordings.
    func refreshDay() {
        let r = root()
        let fm = FileManager.default
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: Date())
        let today = Self.dayFmt.string(from: todayStart)
        let days = recordedDays()
        let first =
            days.compactMap { Self.dayFmt.date(from: $0) }.min().map { cal.startOfDay(for: $0) }
            ?? todayStart
        let start = min(first, todayStart)
        dayNumber = (cal.dateComponents([.day], from: start, to: todayStart).day ?? 0) + 1
        var missed = 0
        var d = cal.date(byAdding: .day, value: -1, to: todayStart) ?? todayStart
        while d >= start, !days.contains(Self.dayFmt.string(from: d)) {
            missed += 1
            d = cal.date(byAdding: .day, value: -1, to: d) ?? start.addingTimeInterval(-1)
        }
        missedDays = missed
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
        hideGrid()  // alignment aid only — gone once recording starts
        stopPlayback()
        refreshDay()
        let now = Date()
        let day = dayNumber
        let rec = recordNumber
        let missed = missedDays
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
            capture.error =
                T("Не могу создать папку: ", "Cannot create folder: ") + error.localizedDescription
            return
        }
        let paths = LogPaths(dir: dir, base: base)
        currentPaths = paths
        startDate = now
        let cam = capture.currentCameraName
        let mic = capture.currentMicName
        let crop = FrameCrop.from(config.frame)
        // Face framing: crop region at this moment. Aligned mode keeps it for the whole recording,
        // follow mode adds the recorded path (capture.cropTrack).
        let faceCrop = config.faceFraming ? capture.cropPixels() : nil
        let info =
            capture.videoInfo + (crop == .landscape && faceCrop == nil ? "" : " · " + crop.label)
            + (faceCrop == nil ? "" : " · face")
        let localFmt = DateFormatter()
        localFmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        func dict<T: Encodable>(_ v: T?) -> Any? {
            guard let v, let d = try? JSONEncoder().encode(v) else { return nil }
            return try? JSONSerialization.jsonObject(with: d)
        }
        capture.startRecording(to: paths.original) { [weak self] _, err in
            guard let self else { return }
            if let err { capture.error = T("Запись: ", "Recording: ") + err.localizedDescription }
            let dur = Date().timeIntervalSince(self.startDate)
            var meta: [String: Any] = [
                "id": base,
                "day_number": day,
                "record_number": rec,
                "missed_days_before": missed,
                "recorded_at": ISO8601DateFormatter().string(from: now),
                "recorded_local": localFmt.string(from: now),
                "timezone": TimeZone.current.identifier,
                "duration_sec": (dur * 10).rounded() / 10,
                "camera": cam, "microphone": mic, "video_format": info,
            ]
            meta["location"] = dict(place)
            meta["weather"] = dict(weather)
            if let faceCrop { meta["crop"] = faceCrop }
            let track = faceCrop == nil ? [] : capture.cropTrack
            if !track.isEmpty { meta["crop_follow"] = true }
            processor.process(
                paths: paths, meta: meta, config: self.config, modelPath: self.modelPath,
                cropTrack: track)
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

    /// How long a result that finished while the recorder was closed waits to be seen.
    static let resultLifetime: TimeInterval = 3600

    /// Removes the finished record (steps, A/B, transcript) from the recorder. Files stay.
    /// Does nothing while recording or processing.
    func clearResult() {
        guard let processor, !processor.busy, capture?.isRecording != true else { return }
        stopPlayback()
        processor.clearResult()
    }

    func clearStaleResult() {
        guard let done = processor?.finishedAt,
            Date().timeIntervalSince(done) > Self.resultLifetime
        else { return }
        clearResult()
    }

    func openFolder() {
        let url = processor?.lastDir ?? root()
        NSWorkspace.shared.open(url)
    }
}

extension LogPaths {
    func `let`<T>(_ f: (LogPaths) -> T) -> T { f(self) }
}
