import AVFoundation
import AppKit
import Combine
import SwiftUI

// MARK: - Pandora HUD palette (Avatar / Jake Sully video log style)

enum HUD {
    static let cyan = Color(red: 0.35, green: 0.92, blue: 1.0)
    static let cyanDim = Color(red: 0.35, green: 0.92, blue: 1.0).opacity(0.35)
    static let bg = Color(red: 0.02, green: 0.07, blue: 0.11).opacity(0.86)
    static let red = Color(red: 1.0, green: 0.27, blue: 0.3)
    static let amber = Color(red: 1.0, green: 0.75, blue: 0.3)
    static func mono(_ s: CGFloat, _ w: Font.Weight = .regular) -> Font {
        .system(size: s, weight: w, design: .monospaced)
    }
}

func fmtTime(_ t: TimeInterval) -> String {
    let s = Int(t)
    return String(format: "%02d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
}

/// Native window drag area: an AppKit view placed BEHIND the header. Any mouse-down that no
/// button takes (empty space, labels with hit testing off) starts `performDrag` — the same
/// drag macOS uses for title bars: no lost clicks, follows the cursor exactly (Ivan 06:51).
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ v: DragView, context: Context) {}
}

/// Moves a window by dragging, without breaking taps on SwiftUI content.
struct WindowDrag: ViewModifier {
    // Window is captured once at drag start; looking it up by cursor position lost it
    // whenever the cursor moved faster than the window (the "freeze" Ivan saw).
    @State private var start: (NSWindow, NSPoint, NSPoint)?
    func body(content: Content) -> some View {
        content.gesture(
            DragGesture(minimumDistance: 3, coordinateSpace: .global)
                .onChanged { _ in
                    let mouse = NSEvent.mouseLocation
                    if start == nil {
                        guard
                            let win = NSApp.keyWindow
                                ?? NSApp.windows.first(where: {
                                    $0.isVisible && $0.frame.contains(mouse)
                                })
                        else { return }
                        start = (win, win.frame.origin, mouse)
                    }
                    guard let (win, o, m) = start else { return }
                    win.setFrameOrigin(NSPoint(x: o.x + mouse.x - m.x, y: o.y + mouse.y - m.y))
                }
                .onEnded { _ in start = nil }
        )
    }
}

// MARK: - Floating orb

struct OrbView: View {
    /// Transparent window side around the 72 px orb (room for the glow).
    static let canvas: CGFloat = 120
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var capture: CaptureManager
    @EnvironmentObject var processor: Processor
    @State private var pulse = false
    @State private var spin = 0.0

    var body: some View {
        let color = capture.isRecording ? HUD.red : (processor.busy ? HUD.amber : HUD.cyan)
        ZStack {
            Circle().fill(HUD.bg)
            Circle().stroke(color.opacity(0.25), lineWidth: 1).padding(4)
            Circle().trim(from: 0, to: 0.7)
                .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [6, 4]))
                .rotationEffect(.degrees(spin)).padding(8)
            Circle().stroke(color.opacity(pulse ? 0.0 : 0.6), lineWidth: 2)
                .scaleEffect(pulse ? 1.0 : 0.7).padding(2)
            if capture.isRecording {
                VStack(spacing: 1) {
                    Circle().fill(HUD.red).frame(width: 10, height: 10)
                    ElapsedText(meter: capture.meter, short: true, size: 10)
                }
            } else if processor.busy {
                Text("PROC").font(HUD.mono(10, .bold)).foregroundColor(HUD.amber)
            } else {
                VStack(spacing: 0) {
                    Image(systemName: "video.fill").font(.system(size: 16)).foregroundColor(
                        HUD.cyan)
                    Text("LOG").font(HUD.mono(9, .bold)).foregroundColor(HUD.cyan)
                }
            }
        }
        .frame(width: 72, height: 72)
        // Soft two-layer glow; the window is larger than the orb (OrbView.canvas) so the glow
        // fades out fully instead of being clipped into a visible square.
        .shadow(color: color.opacity(0.45), radius: 6)
        .shadow(color: color.opacity(0.25), radius: 14)
        .frame(width: OrbView.canvas, height: OrbView.canvas)
        .contentShape(Circle())
        // click + drag handled natively in OrbHostingView (AppDelegate.swift)
        .onAppear {
            withAnimation(.easeOut(duration: 1.8).repeatForever(autoreverses: false)) {
                pulse = true
            }
            withAnimation(.linear(duration: 8).repeatForever(autoreverses: false)) { spin = 360 }
        }
    }
}

// MARK: - Camera preview

struct PreviewView: NSViewRepresentable {
    let session: AVCaptureSession
    /// Normalized crop (top-left origin, video coords) to show; nil = centered aspect fill.
    var crop: CGRect? = nil
    /// Crop movement at 60 Hz, past SwiftUI: the HUD is not re-rendered for it.
    let cropMoved: PassthroughSubject<CGRect, Never>

    func makeNSView(context: Context) -> CropPreviewNSView {
        CropPreviewNSView(session: session, cropMoved: cropMoved)
    }
    func updateNSView(_ v: CropPreviewNSView, context: Context) {
        v.crop = crop
    }
}

/// Preview layer as a sublayer: centered aspect fill, or (face framing) the exact crop region
/// scaled to fill the view — the same region ffmpeg cuts out later.
final class CropPreviewNSView: NSView {
    let preview: AVCaptureVideoPreviewLayer
    var crop: CGRect? {
        didSet { if crop != oldValue { placePreview() } }
    }
    private var moves: AnyCancellable?

    init(session: AVCaptureSession, cropMoved: PassthroughSubject<CGRect, Never>) {
        preview = AVCaptureVideoPreviewLayer(session: session)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(preview)
        moves = cropMoved.sink { [weak self] r in
            guard let self, self.crop != nil else { return }
            self.crop = r
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        placePreview()
    }

    private func placePreview() {
        CATransaction.begin()
        // No layer animation: the smooth movement comes from CaptureManager.motionTick, and a
        // resize must follow the window edge at once.
        CATransaction.setDisableActions(true)
        if let c = crop, c.width > 0, c.height > 0 {
            preview.videoGravity = .resize
            let W = bounds.width / c.width
            let H = bounds.height / c.height
            // Preview of the built-in camera is mirrored; layer coords are bottom-left.
            let mirrored = preview.connection?.isVideoMirrored ?? true
            let x = mirrored ? -(1 - c.maxX) * W : -c.minX * W
            let y = -(1 - c.maxY) * H
            preview.frame = CGRect(x: x, y: y, width: W, height: H)
        } else {
            preview.videoGravity = .resizeAspectFill
            preview.frame = bounds
        }
        CATransaction.commit()
    }
}

// MARK: - HUD decoration

struct CornerBrackets: Shape {
    var len: CGFloat = 18
    func path(in r: CGRect) -> Path {
        var p = Path()
        for (x, y, dx, dy) in [
            (r.minX, r.minY, 1.0, 1.0), (r.maxX, r.minY, -1.0, 1.0),
            (r.minX, r.maxY, 1.0, -1.0), (r.maxX, r.maxY, -1.0, -1.0),
        ] {
            p.move(to: CGPoint(x: x + dx * len, y: y))
            p.addLine(to: CGPoint(x: x, y: y))
            p.addLine(to: CGPoint(x: x, y: y + dy * len))
        }
        return p
    }
}

struct Scanlines: View {
    var body: some View {
        Canvas { ctx, size in
            var y: CGFloat = 0
            while y < size.height {
                ctx.fill(
                    Path(CGRect(x: 0, y: y, width: size.width, height: 1)),
                    with: .color(.black.opacity(0.18)))
                y += 3
            }
        }
        .allowsHitTesting(false)
    }
}

struct Reticle: View {
    var body: some View {
        GeometryReader { g in
            let c = CGPoint(x: g.size.width / 2, y: g.size.height / 2)
            Path { p in
                p.move(to: CGPoint(x: c.x - 26, y: c.y))
                p.addLine(to: CGPoint(x: c.x - 8, y: c.y))
                p.move(to: CGPoint(x: c.x + 8, y: c.y))
                p.addLine(to: CGPoint(x: c.x + 26, y: c.y))
                p.move(to: CGPoint(x: c.x, y: c.y - 26))
                p.addLine(to: CGPoint(x: c.x, y: c.y - 8))
                p.move(to: CGPoint(x: c.x, y: c.y + 8))
                p.addLine(to: CGPoint(x: c.x, y: c.y + 26))
            }
            .stroke(HUD.cyan.opacity(0.35), lineWidth: 1)
        }
        .allowsHitTesting(false)
    }
}

/// Record timer: observes only CaptureMeter, so a tick redraws just this text.
struct ElapsedText: View {
    @ObservedObject var meter: CaptureMeter
    var short = false
    var size: CGFloat = 14
    var body: some View {
        let t = fmtTime(meter.elapsed)
        Text(short ? String(t.dropFirst(3)) : "REC  " + t).font(HUD.mono(size, .bold))
            .foregroundColor(HUD.red)
    }
}

/// Rule of thirds: 2 vertical + 2 horizontal lines; the upper line is brighter (eye line).
struct ThirdsGrid: View {
    var body: some View {
        GeometryReader { g in
            let w = g.size.width
            let h = g.size.height
            Path { p in
                for i in 1...2 {
                    let x = w * CGFloat(i) / 3
                    p.move(to: CGPoint(x: x, y: 0))
                    p.addLine(to: CGPoint(x: x, y: h))
                }
                p.move(to: CGPoint(x: 0, y: h * 2 / 3))
                p.addLine(to: CGPoint(x: w, y: h * 2 / 3))
            }
            .stroke(HUD.cyan.opacity(0.35), lineWidth: 1)
            Path { p in
                p.move(to: CGPoint(x: 0, y: h / 3))
                p.addLine(to: CGPoint(x: w, y: h / 3))
            }
            .stroke(HUD.cyan.opacity(0.75), style: StrokeStyle(lineWidth: 1.5, dash: [8, 5]))
            Text(T("ГЛАЗА", "EYES")).font(HUD.mono(9, .bold)).foregroundColor(HUD.cyan)
                .position(x: w - 40, y: h / 3 - 9)
        }
        .allowsHitTesting(false)
    }
}

struct LevelMeter: View {
    @ObservedObject var meter: CaptureMeter
    var body: some View {
        let level = meter.level
        HStack(spacing: 2) {
            ForEach(0..<24, id: \.self) { i in
                let on = Float(i) / 24 < level
                Rectangle()
                    .fill(
                        on
                            ? (i > 20 ? HUD.red : (i > 16 ? HUD.amber : HUD.cyan))
                            : HUD.cyanDim.opacity(0.3)
                    )
                    .frame(width: 5, height: 12)
            }
        }
    }
}

struct HUDButton: View {
    let title: String
    var color: Color = HUD.cyan
    var active = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(HUD.mono(11, .bold)).foregroundColor(active ? .black : color)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(active ? color : color.opacity(0.08))
                .overlay(Rectangle().stroke(color.opacity(0.7), lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct DevicePicker: View {
    let label: String
    let icon: String
    let items: [DeviceItem]
    @Binding var selection: String
    var disabled: Bool
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).foregroundColor(HUD.cyan).frame(width: 16)
            Text(label).font(HUD.mono(10)).foregroundColor(HUD.cyanDim)
            Picker("", selection: $selection) {
                ForEach(items) { Text($0.name).tag($0.id) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: 230)
            .disabled(disabled)
        }
    }
}

// MARK: - Main HUD panel

struct HUDView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var capture: CaptureManager
    @EnvironmentObject var processor: Processor
    @EnvironmentObject var context: ContextService
    @State private var blink = false
    @ObservedObject private var ffmpeg = FFmpeg.shared
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        VStack(spacing: 10) {
            header.fixedSize(horizontal: false, vertical: true)  // header never grows in height
                // whole header strip (except buttons) drags the window natively
                .padding(.vertical, 4)
                .background(WindowDragArea())
            // Preview has the same aspect as the output crop (WYSIWYG): the layer fills
            // (aspectFill) = exactly the centered crop ffmpeg makes.
            ZStack {
                PreviewView(
                    session: capture.session,
                    crop: capture.faceFraming ? capture.cropRect() : nil,
                    cropMoved: capture.cropMoved
                )
                .background(Color.black)
                Scanlines()
                // Grid = SwiftUI overlay above the preview layer: it never reaches the camera
                // stream, the .mov or the HUD render (HUDRender draws its own overlay).
                if model.gridLeft > 0 {
                    ThirdsGrid()
                } else {
                    Reticle()
                }
                CornerBrackets().stroke(HUD.cyan, lineWidth: 2).padding(10)
                overlayText
                if !capture.isRunning {
                    Text("CAMERA OFFLINE").font(HUD.mono(14, .bold)).foregroundColor(HUD.cyanDim)
                }
            }
            .clipShape(Rectangle())
            .overlay(Rectangle().stroke(capture.isRecording ? HUD.red : HUD.cyanDim, lineWidth: 1))
            .aspectRatio(FrameCrop.from(model.config.frame).ratio, contentMode: .fit)
            // The user sets the window size freely; the preview area takes all spare room and
            // the video is fitted inside it.
            .frame(maxWidth: .infinity, minHeight: 200, maxHeight: .infinity)
            // NO .id(frame) here: recreating AVCaptureVideoPreviewLayer on the main thread while
            // the capture queue reconfigures the session deadlocks the app. The layer just resizes.

            if ffmpeg.path == nil { ffmpegBanner }
            controls
            if !processor.steps.isEmpty { pipeline }
            footer
        }
        // REQUIRED: NSHostingView derives the window's minimum height from the minimum width.
        // Without a floor the texts wrap into a one-word column and the minimum height becomes
        // 1060+ pt: the window could not be made smaller and grew back after every correction.
        // max = infinity: the background fills the whole window, no transparent rest around it.
        .frame(minWidth: 592, maxWidth: .infinity, maxHeight: .infinity)  // + padding = 620
        .padding(14)
        .background(HUD.bg)
        .overlay(CornerBrackets(len: 26).stroke(HUD.cyan.opacity(0.8), lineWidth: 2))
        .overlay(Rectangle().stroke(HUD.cyanDim, lineWidth: 1))
        // Never taller than the screen, so the header and the record button stay reachable.
        .frame(maxHeight: model.hudMaxHeight)
        .focusEffectDisabled()  // no blue focus ring on the header buttons
        .onAppear {
            withAnimation(.easeInOut(duration: 0.6).repeatForever()) { blink = true }
            ffmpeg.refresh(model.config.ffmpegPath)
        }
    }

    /// ffmpeg is required for processing; not bundled -> one-click install or choose a path.
    private var ffmpegBanner: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(T("⚠ FFMPEG НЕ НАЙДЕН", "⚠ FFMPEG NOT FOUND")).font(HUD.mono(11, .bold))
                    .foregroundColor(HUD.amber)
                Text(
                    ffmpeg.status.isEmpty
                        ? T(
                            "Нужен для шумодава, mp4, HUD и mp3. Запись без него сохранится только как .mov.",
                            "Needed for noise reduction, mp4, HUD and mp3. Without it only the .mov is kept."
                        )
                        : ffmpeg.status
                )
                .font(HUD.mono(9)).foregroundColor(HUD.cyanDim).lineLimit(2)
            }
            Spacer()
            Button(ffmpeg.installing ? T("УСТАНОВКА…", "INSTALLING…") : T("УСТАНОВИТЬ", "INSTALL"))
            {
                ffmpeg.install { p in if let p { saveFFmpeg(p) } }
            }
            .disabled(ffmpeg.installing)
            Button(T("УКАЗАТЬ ПУТЬ", "CHOOSE PATH")) {
                ffmpeg.choose { p in if let p { saveFFmpeg(p) } }
            }
            .disabled(ffmpeg.installing)
        }
        .buttonStyle(.plain)
        .font(HUD.mono(10, .bold))
        .foregroundColor(HUD.cyan)
        .padding(8)
        .overlay(Rectangle().stroke(HUD.amber.opacity(0.7), lineWidth: 1))
    }

    private func saveFFmpeg(_ p: String) {
        model.config.ffmpegPath = p
        ConfigStore.save(model.config)
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 10) {
                    Text("VIDEO LOG · DAY \(model.dayNumber)").font(HUD.mono(18, .bold))
                        .foregroundColor(HUD.cyan)
                    Text(String(format: "RECORD %02d", model.recordNumber))
                        .font(HUD.mono(14, .bold))
                        .foregroundColor(capture.isRecording ? HUD.red : HUD.amber)
                }
                Text(
                    AppModel.dayFmt.string(from: Date())
                        + T("  ·  записей сегодня: ", "  ·  recordings today: ")
                        + "\(model.todayCount)"
                )
                .font(HUD.mono(10)).foregroundColor(HUD.cyanDim)
                if model.missedDays > 0 {
                    Text(
                        model.missedDays == 1
                            ? T("⚠ ВЫ ВЧЕРА ПРОПУСТИЛИ ДЕНЬ", "⚠ YOU MISSED YESTERDAY")
                            : T("⚠ ПРОПУЩЕНО ДНЕЙ ПОДРЯД: ", "⚠ DAYS MISSED IN A ROW: ")
                                + "\(model.missedDays)"
                    )
                    .font(HUD.mono(11, .bold)).foregroundColor(HUD.amber)
                }
            }
            .allowsHitTesting(false)  // clicks fall through to WindowDragArea → drag
            // Spacer (NOT Color.clear): Color is greedy vertically — in 1.0.11/1.0.12 it blew
            // the header up to half the window (Ivan 06:27/06:30).
            Spacer(minLength: 10)
            VStack(alignment: .trailing, spacing: 2) {
                Text(
                    context.place.map { "◎ " + $0.title + ($0.source == "ip" ? " (IP)" : "") }
                        ?? T("◎ поиск локации…", "◎ locating…")
                )
                .font(HUD.mono(10)).foregroundColor(HUD.cyan)
                Text(context.weather.map { "☁ " + $0.short } ?? "PANDORA · RDA LINK")
                    .font(HUD.mono(9)).foregroundColor(HUD.cyanDim)
            }
            if let v = updater.availableVersion {
                Button {
                    updater.openAvailable()
                } label: {
                    Text(T("ОБНОВИТЬ ", "UPDATE ") + v).font(HUD.mono(10, .bold))
                        .foregroundColor(HUD.bg)
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .background(HUD.amber)
                }
                .buttonStyle(.plain)
                .help(T("Доступна новая версия — открыть обновление", "New version available"))
            }
            Button {
                updater.check(userInitiated: true)
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath").foregroundColor(HUD.cyan)
                    .padding(6).overlay(Rectangle().stroke(HUD.cyanDim, lineWidth: 1))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(T("Проверить обновления", "Check for updates"))
            Button {
                model.openSettings()
            } label: {
                Image(systemName: "gearshape").foregroundColor(HUD.cyan)
                    .padding(6).overlay(Rectangle().stroke(HUD.cyanDim, lineWidth: 1))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(T("Настройки (⌘,)", "Settings (⌘,)"))
            // contentShape: without it only the thin ✕ glyph pixels were clickable
            // (Ivan: «нажимаю на крестик — не работает», needed 3–4 clicks).
            Button {
                model.toggleHUD()
            } label: {
                Image(systemName: "xmark").foregroundColor(
                    capture.isRecording ? HUD.cyanDim : HUD.cyan
                )
                .frame(width: 18, height: 18)
                .padding(6).overlay(Rectangle().stroke(HUD.cyanDim, lineWidth: 1))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)  // Esc closes the recorder
            .disabled(capture.isRecording)
            .help(T("Закрыть (Esc)", "Close (Esc)"))
        }
    }

    private var overlayText: some View {
        VStack {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("CAM: \(capture.currentCameraName)")
                    Text("MIC: \(capture.currentMicName)")
                    Text(capture.videoInfo)
                }
                .font(HUD.mono(10)).foregroundColor(HUD.cyan)
                Spacer()
                if capture.isRecording {
                    HStack(spacing: 6) {
                        Circle().fill(HUD.red).frame(width: 10, height: 10).opacity(blink ? 1 : 0.2)
                        ElapsedText(meter: capture.meter)
                    }
                } else {
                    Text("STANDBY").font(HUD.mono(12, .bold)).foregroundColor(HUD.cyan)
                }
            }
            Spacer()
            HStack {
                Text("AUDIO").font(HUD.mono(9)).foregroundColor(HUD.cyanDim)
                LevelMeter(meter: capture.meter)
                Spacer()
                if let e = capture.error {
                    Text(e).font(HUD.mono(10)).foregroundColor(HUD.red).lineLimit(2)
                }
            }
        }
        .padding(22)
        .shadow(color: .black, radius: 2)
    }

    private var controls: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    DevicePicker(
                        label: "CAM", icon: "camera", items: capture.cameras,
                        selection: $capture.cameraID, disabled: capture.isRecording)
                    Picker(
                        "",
                        selection: Binding(
                            get: { capture.formatID }, set: { capture.setFormat($0) })
                    ) {
                        ForEach(capture.formats) { Text($0.name).tag($0.id) }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 120)
                    .disabled(capture.isRecording)
                }
                DevicePicker(
                    label: "MIC", icon: "mic", items: capture.mics,
                    selection: $capture.micID, disabled: capture.isRecording)
                cropButtons
            }
            Spacer()
            Button {
                model.toggleRecord()
            } label: {
                ZStack {
                    Circle().stroke(capture.isRecording ? HUD.red : HUD.cyan, lineWidth: 2).frame(
                        width: 62, height: 62)
                    if capture.isRecording {
                        RoundedRectangle(cornerRadius: 3).fill(HUD.red).frame(width: 22, height: 22)
                    } else {
                        Circle().fill(HUD.red).frame(width: 44, height: 44)
                    }
                }
                .shadow(color: (capture.isRecording ? HUD.red : HUD.cyan).opacity(0.6), radius: 8)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.space, modifiers: [])
            .disabled(!capture.isRunning || (processor.busy && !capture.isRecording))
            .help(T("Пробел — старт/стоп записи", "Space — start/stop recording"))
        }
    }

    /// Quick frame switch right in the recorder: 16:9 / 1:1 / 9:16 (saved to settings).
    private var cropButtons: some View {
        HStack(spacing: 6) {
            Image(systemName: "crop").foregroundColor(HUD.cyan).frame(width: 16)
            Text(T("КАДР", "FRAME")).font(HUD.mono(10)).foregroundColor(HUD.cyanDim)
                .frame(width: 34, alignment: .leading)
            ForEach(FrameCrop.allCases) { f in
                HUDButton(title: f.label, active: model.config.frame == f.rawValue) {
                    model.setFrame(f)
                }
                .help(f.title)
            }
            // Off → «○ ЛИЦО β» (enable). Aligning → «◎ ЛИЦО 12» (click = lock now).
            // Locked → «🔒 ЛИЦО» (click = align again for 15 s). ✕ turns it off.
            HUDButton(
                title: faceTitle, active: model.config.faceFraming && !model.config.faceFollow
            ) {
                if !model.config.faceFraming || model.config.faceFollow {
                    model.setFaceFraming(true)
                } else if capture.faceAlignLeft > 0 {
                    capture.lockFace()
                } else {
                    capture.startFaceAlign()
                }
            }
            .help(
                T(
                    "Экспериментально: 15 секунд кадр выравнивается так, чтобы лицо было по центру, потом замирает. Клик по замку — выровнять заново.",
                    "Experimental: for 15 s the frame centers your face, then it locks. Click the lock to align again."
                ))
            // Third mode: follow all the time, also while recording.
            HUDButton(title: "∞", active: model.config.faceFraming && model.config.faceFollow) {
                model.setFaceFraming(true, follow: true)
            }
            .help(T("Постоянно следить за лицом, и во время записи", "Follow the face all the time, also while recording"))
            if model.config.faceFraming {
                HUDButton(title: "✕") { model.setFaceFraming(false) }
                    .help(T("Выключить «лицо по центру»", "Turn face framing off"))
            }
            HUDButton(
                title: "# " + T("СЕТКА", "GRID") + (model.gridLeft > 0 ? " \(model.gridLeft)" : ""),
                active: model.gridLeft > 0
            ) {
                model.toggleGrid()
            }
            .help(
                T(
                    "Сетка третей на 10 секунд: глаза — на верхнюю линию. Только в превью, в видео не попадает.",
                    "Rule-of-thirds grid for 10 s: eyes on the upper line. Preview only, never in the video."
                ))
        }
        .disabled(capture.isRecording)
        .opacity(capture.isRecording ? 0.5 : 1)
    }

    private var faceTitle: String {
        if !model.config.faceFraming || model.config.faceFollow {
            return "○ " + T("ЛИЦО β", "FACE β")
        }
        if capture.faceAlignLeft > 0 {
            return (capture.faceFound ? "◉ " : "◎ ") + T("ЛИЦО ", "FACE ")
                + "\(capture.faceAlignLeft)"
        }
        return "🔒 " + T("ЛИЦО", "FACE")
    }

    private var pipeline: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(processor.steps) { s in
                HStack(spacing: 8) {
                    Text(stepMark(s.state)).font(HUD.mono(11, .bold)).foregroundColor(
                        stepColor(s.state)
                    )
                    .frame(width: 44, alignment: .leading)
                    Text(s.title).font(HUD.mono(11)).foregroundColor(HUD.cyan)
                    if case .failed = s.state, s.id == "upload" || s.id == "subs" || s.id == "stt",
                        !processor.busy, !capture.isRecording
                    {
                        HUDButton(title: T("↻ ПОВТОРИТЬ", "↻ RETRY"), color: HUD.amber) {
                            processor.retry(s.id, config: model.config)
                        }
                    }
                    if case .failed(let m) = s.state {
                        Text(m).font(HUD.mono(10)).foregroundColor(HUD.red).lineLimit(1)
                    }
                    if case .skipped(let m) = s.state {
                        Text(m).font(HUD.mono(10)).foregroundColor(HUD.cyanDim)
                    }
                    if s.id == "upload", !processor.uploadInfo.isEmpty {
                        Text(processor.uploadInfo).font(HUD.mono(10)).foregroundColor(HUD.cyanDim)
                    }
                    if s.id == "stt", !processor.sttProvider.isEmpty {
                        Text("via \(processor.sttProvider)").font(HUD.mono(10)).foregroundColor(
                            HUD.cyanDim)
                    }
                }
            }
            if !processor.busy, processor.lastDir != nil {
                HStack(spacing: 8) {
                    Text(T("ЗВУК A/B", "AUDIO A/B")).font(HUD.mono(10)).foregroundColor(HUD.cyanDim)
                    HUDButton(
                        title: model.playing == "raw" ? "■ RAW" : "▶ RAW",
                        active: model.playing == "raw"
                    ) {
                        model.play("raw")
                    }
                    .help(
                        T(
                            "Только звук: исходная дорожка как записана (без обработки)",
                            "Audio only: the original track as recorded (unprocessed)"))
                    HUDButton(
                        title: model.playing == "clean" ? "■ CLEAN" : "▶ CLEAN",
                        active: model.playing == "clean"
                    ) {
                        model.play("clean")
                    }
                    .help(
                        T(
                            "Только звук: после шумодава и выравнивания громкости (эта дорожка в mp4)",
                            "Audio only: after noise reduction and loudness (this track is in the mp4)"
                        ))
                    Spacer()
                    HUDButton(title: T("ПАПКА", "FOLDER")) { model.openFolder() }
                }
                .padding(.top, 4)
                if !processor.lastTranscript.isEmpty {
                    ScrollView {
                        Text(processor.lastTranscript).font(HUD.mono(11)).foregroundColor(
                            HUD.cyan.opacity(0.85)
                        )
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                    }
                    .frame(maxHeight: 70)
                }
            }
        }
        .padding(10)
        .overlay(Rectangle().stroke(HUD.cyanDim, lineWidth: 1))
    }

    private var footer: some View {
        HStack {
            Text("ROOT: \(model.rootInUse)").font(HUD.mono(9)).foregroundColor(HUD.cyanDim)
                .lineLimit(1).truncationMode(.middle)
            Spacer()
            Text("SPACE = REC/STOP").font(HUD.mono(9)).foregroundColor(HUD.cyanDim)
            // Barely visible app version (Ivan: «чтобы еле-еле видно было»).
            Text(
                "v"
                    + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
                        as? String ?? "?")
            )
            .font(HUD.mono(8)).foregroundColor(HUD.cyan.opacity(0.22))
        }
    }

    private func stepMark(_ s: StepState) -> String {
        switch s {
        case .pending: return "[ .. ]"
        case .running: return blink ? "[ >> ]" : "[ >  ]"
        case .done: return "[ OK ]"
        case .failed: return "[ ERR]"
        case .skipped: return "[ -- ]"
        }
    }

    private func stepColor(_ s: StepState) -> Color {
        switch s {
        case .done: return HUD.cyan
        case .running: return HUD.amber
        case .failed: return HUD.red
        default: return HUD.cyanDim
        }
    }
}
