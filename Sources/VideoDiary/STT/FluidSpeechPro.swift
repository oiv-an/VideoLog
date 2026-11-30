@preconcurrency import CoreML
import FluidAudio
import Foundation

/// Fluid Speech Pro (FluidVoice Labs, CC BY 4.0 — "Fluid Speech Pro by FluidVoice") — Core ML
/// Parakeet TDT v3 fine-tune, run through FluidAudio. Ported from VoiceCapture; shares its
/// downloaded copy when present.
enum FluidSpeechProStore {
    static let id = "fluid-speech-pro"
    static let title = "Fluid Speech Pro"
    static let repo = "FluidVoice-Labs/fluid-speech-pro-coreml"
    static let revision = "3b9d38a93d606f84011e5a0a669b7ea146375a22"
    static let approxSize = "~652 MB"
    static let modelNames = ["Preprocessor", "Encoder", "Decoder", "JointDecision"]
    static let vocabularyFile = "parakeet_vocab.json"
    static let folder = "fluid-speech-pro"

    private static let files: [(path: String, size: Int64)] = {
        var list: [(String, Int64)] = []
        let weights: [String: Int64] = [
            "Preprocessor": 2_150_580, "Encoder": 613_088_448,
            "Decoder": 23_604_992, "JointDecision": 12_642_764,
        ]
        for name in modelNames {
            let base = "\(name).mlmodelc/"
            list.append((base + "analytics/coremldata.bin", 1_000))
            list.append((base + "coremldata.bin", 1_000))
            list.append((base + "metadata.json", 4_000))
            list.append((base + "model.mil", name == "Encoder" ? 622_000 : 12_000))
            list.append((base + "weights/weight.bin", weights[name] ?? 1_000))
        }
        list.append((vocabularyFile, 151_122))
        list.append(("config.json", 646))
        list.append(("LICENSE", 18_657))
        list.append(("NOTICE", 451))
        return list
    }()

    static var supported: Bool {
        #if arch(arm64)
            return true
        #else
            return false
        #endif
    }

    static var installDirectory: URL { ModelDirs.own.appendingPathComponent(folder) }

    static var directory: URL {
        if isDownloaded(at: installDirectory) { return installDirectory }
        let vc = ModelDirs.voiceCapture.appendingPathComponent(folder)
        if isDownloaded(at: vc) { return vc }
        return installDirectory
    }

    static var isDownloaded: Bool { isDownloaded(at: directory) }
    static var isSharedWithVoiceCapture: Bool {
        directory.path.hasPrefix(ModelDirs.voiceCapture.path)
    }

    static func isDownloaded(at dir: URL) -> Bool {
        let marker = try? String(
            contentsOf: dir.appendingPathComponent("revision.txt"), encoding: .utf8)
        let fm = FileManager.default
        return marker?.trimmingCharacters(in: .whitespacesAndNewlines) == revision
            && modelNames.allSatisfy {
                fm.fileExists(
                    atPath: dir.appendingPathComponent("\($0).mlmodelc/weights/weight.bin").path)
            }
            && fm.fileExists(atPath: dir.appendingPathComponent(vocabularyFile).path)
    }

    static func loadModels() async throws -> AsrModels {
        guard supported else { throw STTError.message("Fluid Speech Pro: Apple Silicon only") }
        guard isDownloaded else {
            throw STTError.message(
                T("Скачайте Fluid Speech Pro в настройках", "Download Fluid Speech Pro in Settings")
            )
        }
        let cpu = MLModelConfiguration()
        cpu.computeUnits = .cpuOnly
        let ane = AsrModels.defaultConfiguration()
        func url(_ name: String) -> URL { directory.appendingPathComponent("\(name).mlmodelc") }
        let preprocessor = try await MLModel.load(
            contentsOf: url("Preprocessor"), configuration: cpu)
        let encoder = try await MLModel.load(contentsOf: url("Encoder"), configuration: ane)
        let decoder = try await MLModel.load(contentsOf: url("Decoder"), configuration: ane)
        let joint = try await MLModel.load(contentsOf: url("JointDecision"), configuration: ane)
        let data = try Data(contentsOf: directory.appendingPathComponent(vocabularyFile))
        guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: String] else {
            throw STTError.message("Fluid Speech Pro: bad vocabulary")
        }
        var vocabulary: [Int: String] = [:]
        for (key, value) in dict { if let id = Int(key) { vocabulary[id] = value } }
        guard vocabulary.count == 8192 else {
            throw STTError.message("Fluid Speech Pro: bad vocabulary (\(vocabulary.count))")
        }
        return AsrModels(
            encoder: encoder, preprocessor: preprocessor, decoder: decoder, joint: joint,
            configuration: ane, vocabulary: vocabulary, version: .v3)
    }

    static func download(progress: @escaping @Sendable (Double, String) -> Void) async throws {
        guard supported else { throw STTError.message("Fluid Speech Pro: Apple Silicon only") }
        let fm = FileManager.default
        let target = installDirectory
        try fm.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let stage = target.deletingLastPathComponent().appendingPathComponent(
            "install-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }
        let total = Double(files.reduce(0) { $0 + $1.size })
        var done: Int64 = 0
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            let label = "Fluid Speech Pro: \(index + 1)/\(files.count)"
            let remote = URL(
                string: "https://huggingface.co/\(repo)/resolve/\(revision)/\(file.path)")!
            let destination = stage.appendingPathComponent(file.path)
            try fm.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let base = done
            try await Downloader.fetch(remote, to: destination) { received in
                let fraction = min(0.97, Double(base + received) / total)
                progress(
                    fraction, String(format: "%@ · %.0f MB", label, Double(base + received) / 1e6))
            }
            done += file.size
        }
        progress(0.98, T("Проверка модели…", "Verifying model…"))
        let check = MLModelConfiguration()
        check.computeUnits = .cpuOnly
        for name in modelNames {
            _ = try MLModel(
                contentsOf: stage.appendingPathComponent("\(name).mlmodelc"), configuration: check)
        }
        try revision.write(
            to: stage.appendingPathComponent("revision.txt"), atomically: true, encoding: .utf8)
        if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: stage)
        } else {
            try fm.moveItem(at: stage, to: target)
        }
        progress(1, T("Fluid Speech Pro готова", "Fluid Speech Pro ready"))
    }
}

actor FluidSpeechProRecognizer {
    private var manager: AsrManager?

    func transcribe(samples: [Float], russian: Bool) async throws -> String {
        guard !samples.isEmpty else { return "" }
        if manager == nil {
            let m = AsrManager(config: .default)
            try await m.loadModels(try await FluidSpeechProStore.loadModels())
            manager = m
        }
        guard let manager else { throw STTError.message("Fluid Speech Pro: not loaded") }
        var state = TdtDecoderState.make()
        let result = try await manager.transcribe(samples, decoderState: &state)
        var text = UnknownTokenFixer.fix(result.text)
        if russian { text = RussianLatinFixer.fix(text) }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
