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
    private var faceOn = false  // read on visionQueue; benign race
    /// Smoothed face center, normalized, top-left origin, in VIDEO (not mirrored) coords.
    @Published var faceCenter: CGPoint?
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
            applyInputs()
        }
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

    /// EXPERIMENTAL: keep the face centered inside the crop. Picks a camera format with spare
    /// room (4:3 / 3:4) so the crop can move; Vision finds the face ~4 times per second.
    func setFaceFraming(_ on: Bool) {
        guard on != faceFraming else { return }
        faceFraming = on
        faceCenter = nil
        if on { startFaceAlign() } else { stopFaceAlign() }
        reselectFormat()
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
        faceAlignLeft = Self.faceAlignSeconds
        faceOn = true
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
            self.selectBestFormat(dev)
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
                if let dev = self.videoInput?.device { self.selectBestFormat(dev) }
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
        queue.async { self.applyInputsSync() }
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
    private func selectBestFormat(_ dev: AVCaptureDevice) {
        let r = Double(targetRatio)
        let candidates = dev.formats.filter { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return d.width <= 3840
                && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 29 }
        }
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
            dev.activeFormat = best
            if let r = best.videoSupportedFrameRateRanges.first(where: {
                $0.maxFrameRate >= 29 && $0.minFrameRate <= 30
            }) {
                let fps = min(30, r.maxFrameRate)
                dev.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
                dev.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
            }
            dev.unlockForConfiguration()
        } catch {}
        let d = CMVideoFormatDescriptionGetDimensions(best.formatDescription)
        DispatchQueue.main.async {
            self.videoInfo = "\(d.width)×\(d.height) · 30 FPS"
            self.frameSize = CGSize(width: Int(d.width), height: Int(d.height))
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
    /// Smoothed face box height (normalized to the frame height).
    private var faceHeight: CGFloat = 0.3

    func cropRect() -> CGRect {
        if isRecording, let f = frozenCrop { return f }
        let W = max(frameSize.width, 1)
        let H = max(frameSize.height, 1)
        let zoom: CGFloat = faceFraming ? Self.faceZoom : 1
        let cw = min(W, H * targetRatio) * zoom
        let ch = cw / targetRatio
        let c = faceFraming ? (faceCenter ?? CGPoint(x: 0.5, y: 0.5)) : CGPoint(x: 0.5, y: 0.5)
        let x = min(max(c.x * W - cw / 2, 0), W - cw)
        var y = (H - ch) / 2
        if faceFraming, faceCenter != nil {
            // Anchor by the TOP OF THE HEAD, not the face center (Ivan 04:41: «причёску
            // съедает»). Vision's face box ≈ brows…chin; hair adds ~55% of its height on top.
            // Head top sits at `headTopMargin` of the crop height → constant air above the head.
            let headTop = (c.y - faceHeight / 2 - faceHeight * 0.55) * H
            y = headTop - ch * Self.headTopMargin
        }
        y = min(max(y, 0), H - ch)
        return CGRect(x: x / W, y: y / H, width: cw / W, height: ch / H)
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
        guard faceOn, Date().timeIntervalSince(lastVision) >= 0.25,
            let px = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }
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
            guard self.faceOn, !self.isRecording else { return }
            guard let old = self.faceCenter else {
                self.faceHeight = fh
                self.faceCenter = p
                return
            }
            self.faceHeight += (fh - self.faceHeight) * 0.35
            // Dead zone against jitter, then smooth follow.
            if hypot(p.x - old.x, p.y - old.y) < 0.03 { return }
            self.faceCenter = CGPoint(
                x: old.x + (p.x - old.x) * 0.35, y: old.y + (p.y - old.y) * 0.35)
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
        frozenCrop = cropRect()
        if faceFraming { lockFace() }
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
