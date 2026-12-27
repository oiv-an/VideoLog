import AVFoundation
import AppKit
import Combine
import Vision

struct DeviceItem: Identifiable, Hashable {
    let id: String
    let name: String
}

/// High-frequency values (mic level 20 Hz, record timer) live in their own object so they redraw
/// only the meter / timer, not the whole HUD. Whole-HUD redraws 20×/s (with window min/max size
/// re-measurement) starved the main thread: clicks on ✕ / settings needed several tries.
final class CaptureMeter: ObservableObject {
    @Published var level: Float = 0  // 0...1 mic level for the meter
    @Published var elapsed: TimeInterval = 0
}

/// Crop position at a moment of the recording (face follow): seconds from the first frame, pixels.
struct CropPoint {
    let t: Double
    let x: Int
    let y: Int
}

/// Owns the AVCaptureSession: camera + mic selection, preview, recording to a raw .mov
/// (H.264 video + uncompressed LPCM audio, so post-processing gets a lossless source).
final class CaptureManager: NSObject, ObservableObject, AVCaptureFileOutputRecordingDelegate,
    AVCaptureVideoDataOutputSampleBufferDelegate
{
    let session = AVCaptureSession()
    private let movieOutput = AVCaptureMovieFileOutput()
    private let queue = DispatchQueue(label: "videodiary.capture")
    /// Frames for face detection (experimental face framing).
    private let dataOutput = AVCaptureVideoDataOutput()
    private let visionQueue = DispatchQueue(label: "videodiary.vision", qos: .utility)
    private var lastVision = Date.distantPast
    /// Frame size the camera really delivers (visionQueue only), see syncStreamSize.
    private var streamSize = CGSize.zero
    private var faceOn = false  // read on visionQueue; benign race
    /// Face seen since face framing was turned on (button icon).
    @Published private(set) var faceFound = false
    /// true = keep following the face (also while recording); false = align for 15 s, then lock.
    @Published private(set) var faceFollow = false
    // Virtual camera: center of the crop, normalized, top-left origin, VIDEO (not mirrored)
    // coords. A critically damped spring moves camPos to camTarget 60 times per second. NOT
    // @Published: the preview gets the crop through cropMoved, the HUD is not re-rendered.
    private var camPos = CGPoint(x: 0.5, y: 0.5)
    private var camVel = CGPoint.zero
    private var camTarget = CGPoint(x: 0.5, y: 0.5)
    private var chasing = false
    private var motionTimer: Timer?
    private var lastTick: CFTimeInterval = 0
    let cropMoved = PassthroughSubject<CGRect, Never>()
    /// Crop path of the current / last recording (face follow only), applied by the processor.
    private(set) var cropTrack: [CropPoint] = []
    private var trackStart: CFTimeInterval?
    /// Pixel size of the active camera format (= recorded .mov size).
    @Published var frameSize = CGSize(width: 1920, height: 1080)
    @Published private(set) var faceFraming = false
    /// Crop frozen at record start (recording keeps one static crop).
    private var frozenCrop: CGRect?
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var meterTimer: Timer?
    private var tickTimer: Timer?
    private var startedAt: Date?
    private var finishHandler: ((URL, Error?) -> Void)?

    @Published var cameras: [DeviceItem] = []
    @Published var mics: [DeviceItem] = []
    @Published var cameraID: String = UserDefaults.standard.string(forKey: "cameraID") ?? "" {
        didSet {
            UserDefaults.standard.set(cameraID, forKey: "cameraID")
            refreshFormats()
            applyInputs()
        }
    }
    /// Resolutions of the selected camera for the picker; id "" = auto (best for the frame).
    @Published private(set) var formats: [DeviceItem] = []
    /// Chosen resolution ("3840x2160") or "" = auto. Remembered separately for every camera.
    @Published private(set) var formatID = ""

    private static func formatKey(_ camera: String) -> String { "cameraFormat." + camera }

    func setFormat(_ id: String) {
        guard !isRecording, id != formatID else { return }
        formatID = id
        UserDefaults.standard.set(id, forKey: Self.formatKey(cameraID))
        reselectFormat()
    }

    private func refreshFormats() {
        var sizes: [CMVideoDimensions] = []
        if let dev = videoDevices().first(where: { $0.uniqueID == cameraID }) {
            for f in usableFormats(dev) {
                let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                if !sizes.contains(where: { $0.width == d.width && $0.height == d.height }) {
                    sizes.append(d)
                }
            }
        }
        sizes.sort { Int($0.width) * Int($0.height) > Int($1.width) * Int($1.height) }
        let list =
            [DeviceItem(id: "", name: T("Авто", "Auto"))]
            + sizes.map {
                DeviceItem(id: "\($0.width)x\($0.height)", name: "\($0.width)×\($0.height)")
            }
        let saved = UserDefaults.standard.string(forKey: Self.formatKey(cameraID)) ?? ""
        let id = list.contains { $0.id == saved } ? saved : ""
        if formats != list { formats = list }
        if formatID != id { formatID = id }
    }
    @Published var micID: String = UserDefaults.standard.string(forKey: "micID") ?? "" {
        didSet {
            UserDefaults.standard.set(micID, forKey: "micID")
            applyInputs()
        }
    }
    @Published var isRunning = false
    @Published var isRecording = false
    let meter = CaptureMeter()
    @Published var videoInfo: String = ""
    @Published var error: String?
    /// Output aspect (width / height) from settings: the camera format is chosen to give the
    /// biggest centered crop of this aspect (MacBook camera: 1552×1552 for square/vertical,
    /// 1920×1080 for landscape).
    private(set) var targetRatio: CGFloat = 16.0 / 9.0

    func setTargetRatio(_ r: CGFloat) {
        guard abs(r - targetRatio) > 0.001 else { return }
        targetRatio = r
        reselectFormat()
        // Ivan 05:34: every frame change → align the face again for 15 s, then lock.
        startFaceAlign()
    }

    /// EXPERIMENTAL: keep the face centered inside the crop. `follow` = never lock.
    func setFaceFraming(_ on: Bool, follow: Bool) {
        guard !isRecording, on != faceFraming || follow != faceFollow else { return }
        faceFraming = on
        faceFollow = on && follow
        if on {
            startFaceAlign()
        } else {
            stopFaceAlign()
            stopMotion()
            faceFound = false
            camPos = CGPoint(x: 0.5, y: 0.5)
            camTarget = camPos
        }
    }

    // Ivan 04:43: align for ~15 s, then FREEZE the frame — no constant tracking (a camera that
    // follows every move makes an uncomfortable video).
    static let faceAlignSeconds = 15
    /// Seconds left of the alignment phase; 0 = frame locked.
    @Published private(set) var faceAlignLeft = 0
    private var faceAlignTimer: Timer?

    /// (Re)start the 15 s alignment, then lock. Called on enable, on opening the recorder, and
    /// from the button when locked.
    func startFaceAlign() {
        guard faceFraming, !isRecording else { return }
        faceAlignTimer?.invalidate()
        chasing = true  // aim precisely now, ignore the dead zone
        faceOn = true
        if faceFollow {
            faceAlignTimer = nil
            faceAlignLeft = 0
            return
        }
        faceAlignLeft = Self.faceAlignSeconds
        faceAlignTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
            guard let self else { return t.invalidate() }
            self.faceAlignLeft -= 1
            if self.faceAlignLeft <= 0 { self.lockFace() }
        }
    }

    /// Freeze the current frame now (stop Vision).
    func lockFace() {
        faceAlignTimer?.invalidate()
        faceAlignTimer = nil
        faceAlignLeft = 0
        faceOn = false
    }

    private func stopFaceAlign() {
        lockFace()
    }

    private func reselectFormat() {
        guard isRunning, !isRecording else { return }
        // Device-level lock only (lockForConfiguration inside selectBestFormat). Wrapping this
        // in session begin/commitConfiguration tears the graph down and the movie output then
        // waits synchronously for the main thread → deadlock with UI updates (seen 2026-11-30).
        queue.async {
            guard let dev = self.videoInput?.device else { return }
            self.selectBestFormat(dev, restart: true)
        }
    }

    override init() {
        super.init()
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: .main)
        { [weak self] _ in
            self?.refreshDevices()
        }
        nc.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.refreshDevices()
            self?.applyInputs()
        }
    }

    // MARK: - Devices

    private func videoDevices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
            mediaType: .video, position: .unspecified
        ).devices
    }

    private func audioDevices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio, position: .unspecified
        ).devices
    }

    func refreshDevices() {
        cameras = videoDevices().map { DeviceItem(id: $0.uniqueID, name: $0.localizedName) }
        mics = audioDevices().map { DeviceItem(id: $0.uniqueID, name: $0.localizedName) }
        // Default choice: prefer an external device (e.g. DJI Pocket), else first available.
        if !cameras.contains(where: { $0.id == cameraID }) {
            let ext = videoDevices().first { $0.deviceType == .external }
            cameraID = ext?.uniqueID ?? cameras.first?.id ?? ""
        }
        if !mics.contains(where: { $0.id == micID }) {
            let dji = audioDevices().first { $0.localizedName.lowercased().contains("dji") }
            micID =
                dji?.uniqueID ?? AVCaptureDevice.default(for: .audio)?.uniqueID ?? mics.first?.id
                ?? ""
        }
        refreshFormats()
    }

    // MARK: - Session

    func start() {
        requestAccess { [weak self] ok in
            guard let self else { return }
            guard ok else {
                self.error =
                    T(
                        "Нет доступа к камере/микрофону: Системные настройки → Конфиденциальность",
                        "No camera/microphone access: System Settings → Privacy")
                return
            }
            self.refreshDevices()
            self.queue.async {
                self.session.beginConfiguration()
                if self.session.canAddOutput(self.movieOutput),
                    !self.session.outputs.contains(self.movieOutput)
                {
                    self.session.addOutput(self.movieOutput)
                }
                // Frames for face detection (experimental face framing). Cheap when off.
                if !self.session.outputs.contains(self.dataOutput),
                    self.session.canAddOutput(self.dataOutput)
                {
                    self.dataOutput.alwaysDiscardsLateVideoFrames = true
                    self.dataOutput.setSampleBufferDelegate(self, queue: self.visionQueue)
                    self.session.addOutput(self.dataOutput)
                }
                self.session.commitConfiguration()
                self.applyInputsSync()
                if !self.session.isRunning { self.session.startRunning() }
                // Re-apply the format for the CURRENT frame (1:1 / 9:16) on every open and sync
                // frameSize with the real camera format. Before: frameSize stayed at the default
                // 1920×1080 while the camera ran 1552×1552 → face-crop preview (.resize) was
                // stretched until the user switched frames (Ivan 06:48).
                if let dev = self.videoInput?.device { self.selectBestFormat(dev, restart: true) }
                DispatchQueue.main.async {
                    self.isRunning = true
                    self.startMeter()
                    // Recorder opened: align the face once more for 15 s, then lock.
                    self.startFaceAlign()
                }
            }
        }
    }

    func stop() {
        guard !isRecording else { return }
        meterTimer?.invalidate()
        stopMotion()
        queue.async {
            if self.session.isRunning { self.session.stopRunning() }
            DispatchQueue.main.async {
                self.isRunning = false
                self.meter.level = 0
            }
        }
    }

    private func requestAccess(_ done: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { v in
            AVCaptureDevice.requestAccess(for: .audio) { a in
                DispatchQueue.main.async { done(v && a) }
            }
        }
    }

    private func applyInputs() {
        guard isRunning, !isRecording else { return }
        queue.async {
            self.applyInputsSync()
            // The session may replace the format when the new input is committed.
            if let dev = self.videoInput?.device { self.selectBestFormat(dev, restart: true) }
        }
    }

    private func applyInputsSync() {
        let cams = videoDevices()
        let audios = audioDevices()
        let camID = DispatchQueue.main.sync { cameraID }
        let mID = DispatchQueue.main.sync { micID }
        session.beginConfiguration()
        defer {
            session.commitConfiguration()
            configureOutputSettings()
        }

        if videoInput?.device.uniqueID != camID {
            if let vi = videoInput {
                session.removeInput(vi)
                videoInput = nil
            }
            if let dev = cams.first(where: { $0.uniqueID == camID }),
                let input = try? AVCaptureDeviceInput(device: dev), session.canAddInput(input)
            {
                session.addInput(input)
                videoInput = input
                selectBestFormat(dev)
            }
        }
        if audioInput?.device.uniqueID != mID {
            if let ai = audioInput {
                session.removeInput(ai)
                audioInput = nil
            }
            if let dev = audios.first(where: { $0.uniqueID == mID }),
                let input = try? AVCaptureDeviceInput(device: dev), session.canAddInput(input)
            {
                session.addInput(input)
                audioInput = input
            }
        }
    }

    /// Up to 4K, ~30 fps; maximizes the area of the centered crop with `targetRatio`
    /// (tie → closer native aspect, then bigger frame).
    /// Face framing: among formats giving ≥70% of the best crop, prefer spare room around the
    /// crop (vertical room counts double: webcams usually cut the head / look down).
    /// A resolution chosen by the user wins over all of this.
    /// `restart`: an external camera (OsmoPocket4P) kept streaming the old format when it was
    /// changed on a running session → stop, set, start while holding the device lock.
    private func selectBestFormat(_ dev: AVCaptureDevice, restart: Bool = false) {
        let r = Double(targetRatio)
        var candidates = usableFormats(dev)
        let wanted = UserDefaults.standard.string(forKey: Self.formatKey(dev.uniqueID)) ?? ""
        let chosen = candidates.filter { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return "\(d.width)x\(d.height)" == wanted
        }
        if !chosen.isEmpty { candidates = chosen }
        func cropArea(_ f: AVCaptureDevice.Format) -> Double {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let cw = min(Double(d.width), Double(d.height) * r)
            return cw * cw / r
        }
        func score(_ f: AVCaptureDevice.Format) -> (Double, Double, Double) {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let w = Double(d.width)
            let h = Double(d.height)
            return (cropArea(f), -abs(w / h - r), w * h)
        }
        func room(_ f: AVCaptureDevice.Format) -> (Double, Double) {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let w = Double(d.width)
            let h = Double(d.height)
            let cw = min(w, h * r)
            let ch = cw / r
            return ((1 - ch / h) * 2 + (1 - cw / w), cropArea(f))
        }
        // Face framing does NOT change the format any more: room for moving comes from the
        // zoom in cropRect() (a 9:16 crop of any format has no vertical slack — Ivan 04:37:
        // «по вертикали — нет»).
        _ = room
        guard let best = candidates.max(by: { score($0) < score($1) }) else { return }
        do {
            try dev.lockForConfiguration()
            let relaunch =
                restart && dev.deviceType == .external && session.isRunning
                && dev.activeFormat != best
            if relaunch { session.stopRunning() }
            dev.activeFormat = best
            if let r = best.videoSupportedFrameRateRanges.first(where: {
                $0.maxFrameRate >= 29 && $0.minFrameRate <= 30
            }) {
                let fps = min(30, r.maxFrameRate)
                dev.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
                dev.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
            }
            // Lock held during the start: otherwise macOS may pick its own format again.
            if relaunch { session.startRunning() }
            dev.unlockForConfiguration()
        } catch {}
        let d = CMVideoFormatDescriptionGetDimensions(best.formatDescription)
        DispatchQueue.main.async {
            self.videoInfo = "\(d.width)×\(d.height) · 30 FPS"
            self.frameSize = CGSize(width: Int(d.width), height: Int(d.height))
        }
        // Requested ≠ delivered: let the next frame report the real size again.
        visionQueue.async { self.streamSize = .zero }
    }

    /// Formats the recorder can work with: up to 4K wide, ~30 fps.
    private func usableFormats(_ dev: AVCaptureDevice) -> [AVCaptureDevice.Format] {
        let all = dev.formats.filter { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return d.width <= 3840
                && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 29 }
        }
        // External cameras (OsmoPocket4P) put their horizontal picture into a portrait format
        // with black bars above and below: 1728×3072 holds only 1728×972 of real image. Cut 9:16
        // out of the landscape format instead (1215×2160 of real image from 3840×2160).
        guard dev.deviceType == .external else { return all }
        let landscape = all.filter { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return d.width >= d.height
        }
        return landscape.isEmpty ? all : landscape
    }

    /// The camera may keep streaming the old format after activeFormat was changed. The preview
    /// and the ffmpeg crop must use the real frame size, otherwise the picture is stretched.
    private func syncStreamSize(_ px: CVImageBuffer, _ connection: AVCaptureConnection) {
        let buffer = CGSize(width: CVPixelBufferGetWidth(px), height: CVPixelBufferGetHeight(px))
        guard buffer.width > 0, buffer.height > 0 else { return }
        var size = buffer
        // Buffers may be scaled down; the input port knows the full size (same aspect).
        if let fd = connection.inputPorts.first(where: { $0.mediaType == .video })?
            .formatDescription
        {
            let d = CMVideoFormatDescriptionGetDimensions(fd)
            let port = CGSize(width: Int(d.width), height: Int(d.height))
            if port.height > 0,
                abs(port.width / port.height - buffer.width / buffer.height) < 0.02
            {
                size = port
            }
        }
        guard size != streamSize else { return }
        streamSize = size
        DispatchQueue.main.async {
            guard !self.isRecording, self.frameSize != size else { return }
            self.frameSize = size
            self.videoInfo = "\(Int(size.width))×\(Int(size.height)) · 30 FPS"
        }
    }

    // MARK: - Face framing (experimental)

    /// Normalized crop (top-left origin, video coords) for the current aspect: centered, or
    /// following the face (face at 45% of the crop height). Frozen while recording.
    /// Face framing zoom: crop = 75% of the biggest fitting crop → 25% slack in BOTH axes
    /// (16:9 → 1440×810, 1:1 → 1164², 9:16 → 810×1440 on the MacBook camera).
    static let faceZoom: CGFloat = 0.75
    /// Free space above the head, fraction of the crop height.
    static let headTopMargin: CGFloat = 0.12
    /// Spring stiffness, 1/s: higher = faster. 2.8 → a move takes about 2 s, soft start and stop.
    static let cameraSpeed: Double = 2.8
    /// The face may move this far (fraction of the frame) before the crop starts to follow.
    static let deadZone: CGFloat = 0.025
    /// Smoothed face box height (normalized to the frame height).
    private var faceHeight: CGFloat = 0.3

    func cropRect() -> CGRect {
        if isRecording, let f = frozenCrop { return f }
        let s = cropSize()
        let c = clampCenter(faceFraming ? camPos : CGPoint(x: 0.5, y: 0.5), s)
        return CGRect(
            x: c.x - s.width / 2, y: c.y - s.height / 2, width: s.width, height: s.height)
    }

    /// Crop size, normalized to the frame.
    private func cropSize() -> CGSize {
        let W = max(frameSize.width, 1)
        let H = max(frameSize.height, 1)
        let cw = min(W, H * targetRatio) * (faceFraming ? Self.faceZoom : 1)
        return CGSize(width: cw / W, height: cw / targetRatio / H)
    }

    private func clampCenter(_ c: CGPoint, _ s: CGSize) -> CGPoint {
        CGPoint(
            x: min(max(c.x, s.width / 2), 1 - s.width / 2),
            y: min(max(c.y, s.height / 2), 1 - s.height / 2))
    }

    /// New face position from Vision (~8 per second): moves only the target, never the picture.
    private func faceDetected(_ p: CGPoint, height: CGFloat) {
        faceHeight += (height - faceHeight) * (faceFound ? 0.3 : 1)
        if !faceFound { faceFound = true }
        let s = cropSize()
        // Anchor by the TOP OF THE HEAD, not the face center (Ivan 04:41: «причёску съедает»).
        // Vision's face box ≈ brows…chin; hair adds ~55% of its height on top. Head top sits at
        // `headTopMargin` of the crop height → constant air above the head.
        let headTop = p.y - faceHeight * 1.05
        let want = clampCenter(
            CGPoint(x: p.x, y: headTop + s.height * (0.5 - Self.headTopMargin)), s)
        let off = hypot(want.x - camTarget.x, want.y - camTarget.y)
        if !chasing && off < Self.deadZone { return }
        chasing = off > 0.006
        camTarget.x += (want.x - camTarget.x) * 0.5
        camTarget.y += (want.y - camTarget.y) * 0.5
        startMotion()
    }

    private func startMotion() {
        guard motionTimer == nil else { return }
        lastTick = CACurrentMediaTime()
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.motionTick() }
        RunLoop.main.add(t, forMode: .common)  // keeps moving while the window is dragged
        motionTimer = t
    }

    private func stopMotion() {
        motionTimer?.invalidate()
        motionTimer = nil
        camVel = .zero
    }

    private func motionTick() {
        let now = CACurrentMediaTime()
        let dt = min(now - lastTick, 0.05)
        lastTick = now
        let w = Self.cameraSpeed
        let e = exp(-w * dt)
        // Exact step of a critically damped spring: no overshoot, stable for any dt.
        func step(_ pos: inout CGFloat, _ vel: inout CGFloat, _ target: CGFloat) {
            let d = pos - target
            let k = (vel + w * d) * dt
            vel = (vel - w * k) * e
            pos = target + (d + k) * e
        }
        step(&camPos.x, &camVel.x, camTarget.x)
        step(&camPos.y, &camVel.y, camTarget.y)
        if hypot(camTarget.x - camPos.x, camTarget.y - camPos.y) < 0.0004,
            hypot(camVel.x, camVel.y) < 0.0005
        {
            camPos = camTarget
            stopMotion()
        }
        cropMoved.send(cropRect())
        addTrackPoint(at: now)
    }

    private func addTrackPoint(at now: CFTimeInterval) {
        guard isRecording, let start = trackStart, let c = cropPixels(), let x = c["x"],
            let y = c["y"]
        else { return }
        let t = max(0, now - start)
        if let last = cropTrack.last {
            // ~30 points per second are enough; the resting position is always written
            if last.x == x && last.y == y { return }
            if t - last.t < 0.03 && motionTimer != nil { return }
        }
        cropTrack.append(CropPoint(t: t, x: x, y: y))
    }

    /// Pixel crop for ffmpeg (even numbers), nil when face framing is off.
    func cropPixels() -> [String: Int]? {
        guard faceFraming else { return nil }
        let r = cropRect()
        func even(_ v: CGFloat) -> Int { Int(v) / 2 * 2 }
        return [
            "x": even(r.minX * frameSize.width), "y": even(r.minY * frameSize.height),
            "w": even(r.width * frameSize.width), "h": even(r.height * frameSize.height),
        ]
    }

    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let px = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        syncStreamSize(px, connection)
        guard faceOn, Date().timeIntervalSince(lastVision) >= 0.12 else { return }
        lastVision = Date()
        let req = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cvPixelBuffer: px, orientation: .up).perform([req])
        guard
            let face = req.results?.max(by: {
                $0.boundingBox.width * $0.boundingBox.height
                    < $1.boundingBox.width * $1.boundingBox.height
            })
        else { return }  // no face: keep the last position (no jumping back)
        // Vision: bottom-left origin → top-left.
        let p = CGPoint(x: face.boundingBox.midX, y: 1 - face.boundingBox.midY)
        let fh = face.boundingBox.height
        DispatchQueue.main.async {
            guard self.faceOn, !self.isRecording || self.faceFollow else { return }
            self.faceDetected(p, height: fh)
        }
    }

    private func configureOutputSettings() {
        if let vc = movieOutput.connection(with: .video) {
            movieOutput.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.h264], for: vc)
        }
        if let ac = movieOutput.connection(with: .audio) {
            movieOutput.setOutputSettings(
                [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: 48000,
                    AVNumberOfChannelsKey: 2,
                    AVLinearPCMBitDepthKey: 24,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ], for: ac)
        }
    }

    // MARK: - Meter

    private func startMeter() {
        meterTimer?.invalidate()
        meterTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            let ch = self.movieOutput.connection(with: .audio)?.audioChannels ?? []
            let db = ch.map(\.averagePowerLevel).max() ?? -160
            // -60 dB..0 dB -> 0..1, smoothed
            let v = max(0, min(1, (db + 60) / 60))
            let old = self.meter.level
            let new = old * 0.6 + v * 0.4
            // 24 bars: skip invisible changes (no redraw at all in silence)
            if Int(new * 24) != Int(old * 24) || (new == 0) != (old == 0) {
                self.meter.level = new
            }
        }
    }

    // MARK: - Recording

    func startRecording(to url: URL, onFinish: @escaping (URL, Error?) -> Void) {
        guard isRunning, !isRecording else { return }
        cropTrack = []
        trackStart = nil
        if faceFollow {
            frozenCrop = nil
        } else {
            frozenCrop = cropRect()
            if faceFraming {
                lockFace()
                stopMotion()
                camTarget = camPos
            }
        }
        finishHandler = onFinish
        queue.async {
            self.configureOutputSettings()
            self.movieOutput.startRecording(to: url, recordingDelegate: self)
        }
        isRecording = true
        startedAt = Date()
        meter.elapsed = 0
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self, let s = self.startedAt else { return }
            let e = Date().timeIntervalSince(s)
            // the timer shows whole seconds → publish only when the second changes
            if Int(e) != Int(self.meter.elapsed) { self.meter.elapsed = e }
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        queue.async { self.movieOutput.stopRecording() }
    }

    func fileOutput(
        _ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL,
        from connections: [AVCaptureConnection]
    ) {
        let now = CACurrentMediaTime()
        DispatchQueue.main.async {
            guard self.isRecording, self.faceFollow else { return }
            self.trackStart = now
            self.addTrackPoint(at: now)
        }
    }

    func fileOutput(
        _ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection], error: Error?
    ) {
        DispatchQueue.main.async {
            self.tickTimer?.invalidate()
            self.isRecording = false
            // AVFoundation may report an "error" even though the file finished fine.
            let ok =
                (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool
                ?? (error == nil)
            self.finishHandler?(outputFileURL, ok ? nil : error)
            self.finishHandler = nil
        }
    }

    var currentCameraName: String { cameras.first { $0.id == cameraID }?.name ?? "—" }
    var currentMicName: String { mics.first { $0.id == micID }?.name ?? "—" }
}
