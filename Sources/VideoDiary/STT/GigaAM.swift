import Accelerate
import CoreML
import FluidAudio
import Foundation

// Local GigaAM (Sber) E2E RNNT, Core ML. Ported from VoiceCapture (same author, same models).
// Models are shared: if VoiceCapture already downloaded them, VideoDiary uses that copy
// read-only and downloads nothing.

enum STTError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        if case .message(let text) = self { return text }
        return nil
    }
}

enum ModelDirs {
    /// Our own models: ~/Library/Application Support/VideoDiary/Models
    static let own = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("VideoDiary/Models")
    /// VoiceCapture's models (read-only reuse, never modified).
    static let voiceCapture = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("VoiceCapture/Models")
}

/// Pinned public MIT Core ML ports of GigaAM (v3 and v4). Staged install: a failed download
/// never replaces a working model.
struct GigaAMModelStore: Sendable {
    let id: String
    let title: String
    let repo: String
    let revision: String
    let folder: String
    let names: [String]
    let tokensFile: String
    let extraFiles: [String]
    let minimumMacOS: Int
    let approxSize: String
    let featureFrames: Int
    let isV4: Bool

    static let v3 = GigaAMModelStore(
        id: "gigaam-v3", title: "GigaAM v3 E2E RNNT",
        repo: "smkrv/gigaam-v3-e2e-rnnt-coreml",
        revision: "846833ef075fde2a8e50521d093ddb9ed7b7fd45",
        folder: "gigaam-v3-e2e-rnnt",
        names: ["GigaAMv3Encoder", "GigaAMv3DecoderStep", "GigaAMv3JointStep"],
        tokensFile: "tokens.json", extraFiles: ["LICENSE", "model_info.json"],
        minimumMacOS: 15, approxSize: "~425 MB", featureFrames: 2999, isV4: false)

    static let v4 = GigaAMModelStore(
        id: "gigaam-v4", title: "GigaAM v4 E2E RNNT",
        repo: "vadimsuhanov/gigaam-v4-rnnt-coreml",
        revision: "b15b72b9f6a0d5a742fb4fafd50a2e5359aff2ee",
        folder: "gigaam-v4-e2e-rnnt",
        names: ["encoder", "e2e_predictor", "e2e_joiner"],
        tokensFile: "e2e_tokenizer.json", extraFiles: ["LICENSE", "model-config.json"],
        minimumMacOS: 26, approxSize: "~960 MB", featureFrames: 3000, isV4: true)

    var encoderInputs: (features: String, length: String) {
        isV4 ? ("features", "feature_length") : ("features", "length")
    }
    var encoderOutputs: (encoded: String, length: String) {
        isV4 ? ("encoded", "encoded_length") : ("encoded", "encoded_len")
    }
    var decoderInputs: (token: String, h: String, c: String) {
        isV4 ? ("token", "state_h", "state_c") : ("token", "h_in", "c_in")
    }
    var decoderOutputs: (out: String, h: String, c: String) {
        isV4 ? ("prediction", "next_h", "next_c") : ("dec_out", "h_out", "c_out")
    }
    var jointInputs: (encoder: String, decoder: String) {
        isV4 ? ("encoded_frame", "prediction") : ("enc_t", "dec_t")
    }

    var installDirectory: URL { ModelDirs.own.appendingPathComponent(folder) }

    /// Own copy if complete, else VoiceCapture's copy if complete, else the install location.
    var directory: URL {
        let own = installDirectory
        if isDownloaded(at: own) { return own }
        let vc = ModelDirs.voiceCapture.appendingPathComponent(folder)
        if isDownloaded(at: vc) { return vc }
        return own
    }

    var supported: Bool {
        #if arch(arm64)
            if minimumMacOS >= 26 {
                if #available(macOS 26, *) { return true }
                return false
            }
            return true
        #else
            return false
        #endif
    }

    var unsupportedMessage: String {
        T(
            "\(title) требует Apple Silicon и macOS \(minimumMacOS)+",
            "\(title) requires Apple Silicon and macOS \(minimumMacOS)+")
    }

    var isDownloaded: Bool { isDownloaded(at: directory) }
    var isSharedWithVoiceCapture: Bool {
        directory.path.hasPrefix(ModelDirs.voiceCapture.path)
    }

    func isDownloaded(at dir: URL) -> Bool {
        let marker = try? String(
            contentsOf: dir.appendingPathComponent("revision.txt"), encoding: .utf8)
        let fm = FileManager.default
        return marker?.trimmingCharacters(in: .whitespacesAndNewlines) == revision
            && names.allSatisfy {
                fm.fileExists(atPath: dir.appendingPathComponent($0 + ".mlmodelc").path)
            }
            && fm.fileExists(atPath: dir.appendingPathComponent(tokensFile).path)
    }

    /// v3: plain JSON array; v4: {"pieces": [...]}.
    func loadPieces(from folder: URL? = nil) throws -> [String] {
        let data = try Data(contentsOf: (folder ?? directory).appendingPathComponent(tokensFile))
        let json = try JSONSerialization.jsonObject(with: data)
        let pieces = (json as? [String]) ?? ((json as? [String: Any])?["pieces"] as? [String])
        guard let pieces, pieces.count == 1024 else {
            throw STTError.message("Bad vocabulary \(title)")
        }
        return pieces
    }

    func download(progress: @escaping @Sendable (Double, String) -> Void) async throws {
        guard supported else { throw STTError.message(unsupportedMessage) }
        let fm = FileManager.default
        let target = installDirectory
        try fm.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let stage = target.deletingLastPathComponent().appendingPathComponent(
            "install-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }
        let files =
            names.flatMap { name in
                [
                    "\(name).mlpackage/Manifest.json",
                    "\(name).mlpackage/Data/com.apple.CoreML/model.mlmodel",
                    "\(name).mlpackage/Data/com.apple.CoreML/weights/weight.bin",
                ]
            } + [tokensFile] + extraFiles
        let steps = Double(files.count + names.count)
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            progress(
                Double(index) / steps,
                T(
                    "\(title): файл \(index + 1)/\(files.count)…",
                    "\(title): file \(index + 1)/\(files.count)…"))
            let url = URL(string: "https://huggingface.co/\(repo)/resolve/\(revision)/\(file)")!
            let destination = stage.appendingPathComponent(file)
            try fm.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await Downloader.fetch(url, to: destination) { _ in }
        }
        for (index, name) in names.enumerated() {
            progress(
                Double(files.count + index) / steps,
                T(
                    "Компиляция \(index + 1)/\(names.count)…",
                    "Compiling \(index + 1)/\(names.count)…"))
            let compiled = try await MLModel.compileModel(
                at: stage.appendingPathComponent(name + ".mlpackage"))
            try fm.moveItem(at: compiled, to: stage.appendingPathComponent(name + ".mlmodelc"))
            try fm.removeItem(at: stage.appendingPathComponent(name + ".mlpackage"))
        }
        _ = try loadPieces(from: stage)
        try revision.write(
            to: stage.appendingPathComponent("revision.txt"), atomically: true, encoding: .utf8)
        if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: stage)
        } else {
            try fm.moveItem(at: stage, to: target)
        }
        progress(1, T("\(title) готова", "\(title) ready"))
    }
}

/// Torchaudio-compatible power mel: periodic Hann, HTK, no normalization, center=false.
final class GigaAMFeatures {
    private let fft: OpaquePointer
    private let window: [Float]
    private let filters: [[Float]]

    init() throws {
        guard let setup = vDSP_DFT_zop_CreateSetup(nil, 320, .FORWARD) else {
            throw STTError.message("DFT setup failed")
        }
        fft = setup
        window = (0..<320).map { 0.5 - 0.5 * cos(2 * Float.pi * Float($0) / 320) }
        let maxMel = 2595 * log10(1 + 8000.0 / 700)
        let points = (0..<66).map { 700 * (pow(10, Double($0) * maxMel / 65 / 2595) - 1) }
        filters = (0..<64).map { band in
            (0...160).map { bin in
                let hz = Double(bin) * 50
                return Float(
                    max(
                        0,
                        min(
                            (hz - points[band]) / (points[band + 1] - points[band]),
                            (points[band + 2] - hz) / (points[band + 2] - points[band + 1]))))
            }
        }
    }

    deinit { vDSP_DFT_DestroySetup(fft) }

    func compute(_ samples: [Float], columns: Int = 2999, padding: Float = log(1e-9)) -> (
        values: [Float], frames: Int
    ) {
        let frames = max(1, (samples.count - 320) / 160 + 1)
        let padded = samples + [Float](repeating: 0, count: max(0, 480_320 - samples.count))
        var values = [Float](repeating: padding, count: 64 * columns)
        var input = [Float](repeating: 0, count: 320)
        let zeros = input
        var real = input
        var imaginary = input
        var power = [Float](repeating: 0, count: 161)
        let populated = min(columns, 2999, (samples.count + 159) / 160)
        for frame in 0..<populated {
            for i in 0..<320 { input[i] = padded[frame * 160 + i] * window[i] }
            vDSP_DFT_Execute(fft, input, zeros, &real, &imaginary)
            for i in 0...160 { power[i] = real[i] * real[i] + imaginary[i] * imaginary[i] }
            for band in 0..<64 {
                var sum: Float = 0
                vDSP_dotpr(power, 1, filters[band], 1, &sum, 161)
                values[band * columns + frame] = log(min(1e9, max(1e-9, sum)))
            }
        }
        return (values, frames)
    }
}

/// GigaAM recognizer. Long audio is cut at pauses (VAD) into ≤24 s windows.
actor GigaAMRecognizer {
    let model: GigaAMModelStore
    private var encoder: MLModel?
    private var decoder: MLModel?
    private var joint: MLModel?
    private var frontend: GigaAMFeatures?
    private var pieces: [String] = []
    private var vad: VadManager?

    init(model: GigaAMModelStore) { self.model = model }

    func prepare() throws {
        guard model.supported else { throw STTError.message(model.unsupportedMessage) }
        guard model.isDownloaded else {
            throw STTError.message(
                T("Скачайте \(model.title) в настройках", "Download \(model.title) in Settings"))
        }
        if encoder != nil { return }
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndGPU
        let models = try model.names.map {
            try MLModel(
                contentsOf: model.directory.appendingPathComponent($0 + ".mlmodelc"),
                configuration: config)
        }
        frontend = try GigaAMFeatures()
        pieces = try model.loadPieces()
        encoder = models[0]
        decoder = models[1]
        joint = models[2]
    }

    func transcribe(samples: [Float]) async throws -> String {
        guard samples.count >= 320 else { return "" }
        try prepare()
        var pauses: [Int] = []
        if samples.count > 24 * 16000 {
            do {
                if vad == nil { vad = try await VadManager() }
                if let vad {
                    var config = VadSegmentationConfig.default
                    config.maxSpeechDuration = 22
                    config.minSilenceDuration = 0.25
                    let segments = try await vad.segmentSpeech(samples, config: config)
                    for pair in zip(segments, segments.dropFirst()) {
                        let left = Int(pair.0.endTime * 16000)
                        let right = Int(pair.1.startTime * 16000)
                        if right - left >= 1600 { pauses.append((left + right) / 2) }
                    }
                }
            } catch {
                NSLog("[GigaAM] VAD unavailable, energy cuts: \(error.localizedDescription)")
            }
        }
        var start = 0
        var texts: [String] = []
        while start < samples.count {
            try Task.checkCancellation()
            let end: Int
            if samples.count - start <= 24 * 16000 {
                end = samples.count
            } else {
                let low = start + 15 * 16000
                let high = start + 22 * 16000
                if let pause = pauses.last(where: { $0 >= low && $0 <= high }) {
                    end = pause
                } else {
                    var best = high
                    var energy = Float.greatestFiniteMagnitude
                    for point in stride(from: low, through: high, by: 800) {
                        var sum: Float = 0
                        for i in (point - 800)..<(point + 800) { sum += samples[i] * samples[i] }
                        if sum < energy {
                            energy = sum
                            best = point
                        }
                    }
                    end = best
                }
            }
            let contextStart = max(0, start - 8000)
            let contextEnd = min(samples.count, end + 8000)
            let emissions = try decode(Array(samples[contextStart..<contextEnd]))
            var words: [[Emission]] = []
            for emission in emissions {
                if words.isEmpty || pieces[emission.token].hasPrefix("▁") {
                    words.append([emission])
                } else {
                    words[words.count - 1].append(emission)
                }
            }
            let owned = words.filter { word in
                let centerFrame = (word.first!.frame + word.last!.frame) / 2
                let position = contextStart + centerFrame * 640
                return position >= start && position < end
            }.flatMap { $0 }
            let text = detokenize(owned.map { $0.token })
            if !text.isEmpty { texts.append(text) }
            start = end
        }
        return texts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct Emission {
        let token: Int
        let frame: Int
    }

    private func decode(_ samples: [Float]) throws -> [Emission] {
        guard samples.count <= 480_000, let encoder, let decoder, let joint, let frontend else {
            throw STTError.message("GigaAM: bad state")
        }
        let columns = model.featureFrames
        let mel =
            model.isV4
            ? frontend.compute(samples, columns: columns, padding: 0)
            : frontend.compute(samples, columns: columns)
        let features = try array([1, 64, NSNumber(value: columns)], mel.values)
        let length = try MLMultiArray(shape: [1], dataType: .int32)
        length[0] = NSNumber(value: mel.frames)
        let encIn = model.encoderInputs
        let encOut = model.encoderOutputs
        let encodedResult = try encoder.prediction(
            from: provider([encIn.features: features, encIn.length: length]))
        guard let encoded = encodedResult.featureValue(for: encOut.encoded)?.multiArrayValue,
            let count = encodedResult.featureValue(for: encOut.length)?.multiArrayValue
        else { throw STTError.message("GigaAM: bad encoder output") }
        let frames = count[0].intValue
        guard frames > 0, frames <= 750 else { throw STTError.message("GigaAM: bad length") }
        let strides = encoded.strides.map { $0.intValue }
        let channelStride = model.isV4 ? strides[2] : strides[1]
        let frameStride = model.isV4 ? strides[1] : strides[2]
        let encodedFloat: UnsafeMutablePointer<Float>? =
            encoded.dataType == .float32
            ? encoded.dataPointer.bindMemory(to: Float.self, capacity: encoded.count) : nil
        let decIn = model.decoderInputs
        let decOut = model.decoderOutputs
        let jointIn = model.jointInputs
        var h = try array([1, 1, 320])
        var c = try array([1, 1, 320])
        let token = try MLMultiArray(shape: [1, 1], dataType: .int32)
        token[0] = 1024
        let encFrame = try array(model.isV4 ? [1, 768, 1] : [1, 768])
        let encFramePointer = encFrame.dataPointer.bindMemory(to: Float.self, capacity: 768)
        var result: [Emission] = []
        var prediction: MLFeatureProvider?
        for frame in 0..<frames {
            try Task.checkCancellation()
            if let encodedFloat {
                for channel in 0..<768 {
                    encFramePointer[channel] =
                        encodedFloat[channel * channelStride + frame * frameStride]
                }
            } else {
                for channel in 0..<768 {
                    let index: [NSNumber] =
                        model.isV4
                        ? [0, NSNumber(value: frame), NSNumber(value: channel)]
                        : [0, NSNumber(value: channel), NSNumber(value: frame)]
                    encFramePointer[channel] = encoded[index].floatValue
                }
            }
            for _ in 0..<10 {
                if prediction == nil {
                    prediction = try decoder.prediction(
                        from: provider([decIn.token: token, decIn.h: h, decIn.c: c]))
                }
                guard let d = prediction,
                    let dec = d.featureValue(for: decOut.out)?.multiArrayValue
                else { throw STTError.message("GigaAM: bad decoder output") }
                let output = try joint.prediction(
                    from: provider([jointIn.encoder: encFrame, jointIn.decoder: dec]))
                guard let logits = output.featureValue(for: "logits")?.multiArrayValue,
                    logits.count == 1025
                else { throw STTError.message("GigaAM: bad joint output") }
                var best = 0
                var score = logits[0].floatValue
                for i in 1..<1025 where logits[i].floatValue > score {
                    score = logits[i].floatValue
                    best = i
                }
                if best == 1024 { break }
                guard let nextH = d.featureValue(for: decOut.h)?.multiArrayValue,
                    let nextC = d.featureValue(for: decOut.c)?.multiArrayValue
                else { throw STTError.message("GigaAM: bad decoder state") }
                result.append(Emission(token: best, frame: frame))
                h = nextH
                c = nextC
                token[0] = NSNumber(value: best)
                prediction = nil
            }
        }
        return result
    }

    private func array(_ shape: [NSNumber], _ values: [Float]? = nil) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: shape, dataType: .float32)
        let pointer = array.dataPointer.bindMemory(to: Float.self, capacity: array.count)
        if let values {
            values.withUnsafeBufferPointer {
                pointer.update(from: $0.baseAddress!, count: values.count)
            }
        } else {
            pointer.initialize(repeating: 0, count: array.count)
        }
        return array
    }

    private func provider(_ values: [String: MLMultiArray]) throws -> MLDictionaryFeatureProvider {
        try MLDictionaryFeatureProvider(dictionary: values)
    }

    private func detokenize(_ ids: [Int]) -> String {
        var bytes: [UInt8] = []
        var text = ""
        func flush() {
            text += String(decoding: bytes, as: UTF8.self)
            bytes.removeAll(keepingCapacity: true)
        }
        for id in ids {
            let piece = pieces[id]
            if piece.hasPrefix("<0x"), piece.hasSuffix(">"),
                let byte = UInt8(piece.dropFirst(3).dropLast(), radix: 16)
            {
                bytes.append(byte)
            } else {
                flush()
                if piece != "<s>" && piece != "</s>" {
                    text += piece.replacingOccurrences(of: "▁", with: " ")
                }
            }
        }
        flush()
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// URLSession download with byte progress and cancellation.
enum Downloader {
    static func fetch(
        _ url: URL, to destination: URL, onBytes: @escaping @Sendable (Int64) -> Void
    ) async throws {
        final class Box: @unchecked Sendable { var task: URLSessionDownloadTask? }
        let box = Box()
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 120
        cfg.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        let poller = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 400_000_000)
                if let received = box.task?.countOfBytesReceived { onBytes(received) }
            }
        }
        defer { poller.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                let task = session.downloadTask(with: url) { temporary, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let temporary, (response as? HTTPURLResponse)?.statusCode == 200 else {
                        continuation.resume(
                            throwing: STTError.message("Download failed: \(url.lastPathComponent)"))
                        return
                    }
                    do {
                        try? FileManager.default.removeItem(at: destination)
                        try FileManager.default.moveItem(at: temporary, to: destination)
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
                box.task = task
                task.resume()
            }
        } onCancel: {
            box.task?.cancel()
        }
    }
}
