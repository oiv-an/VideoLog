import AVFoundation
import AppKit
import Combine

struct DeviceItem: Identifiable, Hashable {
    let id: String
    let name: String
}

/// Owns the AVCaptureSession: camera + mic selection, preview, recording to a raw .mov
/// (H.264 video + uncompressed LPCM audio, so post-processing gets a lossless source).
final class CaptureManager: NSObject, ObservableObject, AVCaptureFileOutputRecordingDelegate {
    let session = AVCaptureSession()
    private let movieOutput = AVCaptureMovieFileOutput()
    private let queue = DispatchQueue(label: "videodiary.capture")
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
    @Published var elapsed: TimeInterval = 0
    @Published var level: Float = 0  // 0...1 mic level for the meter
    @Published var videoInfo: String = ""
    @Published var error: String?
    /// Output aspect (width / height) from settings: the camera format is chosen to give the
    /// biggest centered crop of this aspect (MacBook camera: 1552×1552 for square/vertical,
    /// 1920×1080 for landscape).
    private(set) var targetRatio: CGFloat = 16.0 / 9.0

    func setTargetRatio(_ r: CGFloat) {
        guard abs(r - targetRatio) > 0.001 else { return }
        targetRatio = r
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
                self.session.commitConfiguration()
                self.applyInputsSync()
                if !self.session.isRunning { self.session.startRunning() }
                DispatchQueue.main.async {
                    self.isRunning = true
                    self.startMeter()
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
                self.level = 0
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
    private func selectBestFormat(_ dev: AVCaptureDevice) {
        let r = targetRatio
        let candidates = dev.formats.filter { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return d.width <= 3840
                && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 29 }
        }
        func score(_ f: AVCaptureDevice.Format) -> (Double, Double, Double) {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let w = Double(d.width)
            let h = Double(d.height)
            let cw = min(w, h * Double(r))
            let crop = cw * (cw / Double(r))
            return (crop, -abs(w / h - Double(r)), w * h)
        }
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
        DispatchQueue.main.async { self.videoInfo = "\(d.width)×\(d.height) · 30 FPS" }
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
            self.level = self.level * 0.6 + v * 0.4
        }
    }

    // MARK: - Recording

    func startRecording(to url: URL, onFinish: @escaping (URL, Error?) -> Void) {
        guard isRunning, !isRecording else { return }
        finishHandler = onFinish
        queue.async {
            self.configureOutputSettings()
            self.movieOutput.startRecording(to: url, recordingDelegate: self)
        }
        isRecording = true
        startedAt = Date()
        elapsed = 0
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self, let s = self.startedAt else { return }
            self.elapsed = Date().timeIntervalSince(s)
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
