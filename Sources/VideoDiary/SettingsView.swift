import AVFoundation
import AppKit
import SwiftUI

/// Editable copy of the config + model download state. Saved only on «Сохранить».
final class SettingsModel: ObservableObject {
    @Published var cfg: AppConfig
    @Published var serverStatus = ""
    @Published var serverModels: [String] = []
    @Published var downloading: LocalModel? {
        didSet { Self.modelDownloadRunning = downloading != nil }
    }
    /// Read by the automatic update: it must not restart the app during a download.
    static var modelDownloadRunning = false
    @Published var progress: Double = 0
    @Published var progressText = ""
    @Published var refreshTick = 0  // re-render model rows after downloads
    @Published var subsModels: (audio: [String], other: [String]) = ([], [])
    @Published var subsStatus = ""
    var onSave: (AppConfig) -> Void = { _ in }
    private var downloadTask: Task<Void, Never>?

    init(cfg: AppConfig) { self.cfg = cfg }

    func checkServer() {
        serverStatus = T("Проверяю…", "Checking…")
        let tc = cfg.transcription
        DispatchQueue.global().async {
            let models = Transcriber.serverModels(tc, timeout: 4)
            DispatchQueue.main.async {
                if let models {
                    self.serverModels = models
                    self.serverStatus =
                        models.isEmpty
                        ? T("✓ Сервер отвечает", "✓ Server is reachable")
                        : T("✓ Сервер отвечает · модели: ", "✓ Server is reachable · models: ")
                            + models.joined(separator: ", ")
                } else {
                    self.serverModels = []
                    self.serverStatus = T("✗ Сервер недоступен", "✗ Server not reachable")
                }
            }
        }
    }

    /// Models of the subtitles provider (chat/completions base + /models).
    func loadSubtitleModels() {
        let sc = cfg.subtitles
        guard !sc.url.isEmpty else { return }
        subsStatus = T("Загружаю список моделей…", "Loading models…")
        DispatchQueue.global().async {
            let r = ModelCatalog.fetch(
                base: ModelCatalog.chatBase(sc.url), key: sc.apiKey, timeout: 10)
            DispatchQueue.main.async {
                if let list = r.models {
                    self.subsModels = ModelCatalog.audioChatModels(list)
                    self.subsStatus = T(
                        "Моделей: \(list.count), с аудио: \(self.subsModels.audio.count)",
                        "Models: \(list.count), audio-capable: \(self.subsModels.audio.count)")
                } else {
                    self.subsModels = ([], [])
                    self.subsStatus =
                        T("✗ Список моделей недоступен", "✗ Model list unavailable")
                        + (r.status > 0 ? " (HTTP \(r.status))" : "")
                }
            }
        }
    }

    func download(_ m: LocalModel) {
        guard downloading == nil else { return }
        downloading = m
        progress = 0
        progressText = T("Старт…", "Starting…")
        downloadTask = Task {
            do {
                try await m.download { p, text in
                    DispatchQueue.main.async {
                        self.progress = p
                        self.progressText = text
                    }
                }
                await MainActor.run {
                    self.progressText = T("Готово", "Done")
                    if self.cfg.transcription.localModel == "auto" || !m.isDownloaded {
                        // keep "auto": it picks the best downloaded model
                    }
                }
            } catch {
                await MainActor.run { self.progressText = "✗ " + error.localizedDescription }
            }
            await MainActor.run {
                self.downloading = nil
                self.refreshTick += 1
            }
        }
    }

    func cancelDownload() { downloadTask?.cancel() }
}

struct SettingsView: View {
    @ObservedObject var s: SettingsModel
    @ObservedObject private var ffmpeg = FFmpeg.shared
    var close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Form {
                videoFrame
                storage
                ffmpegSection
                transcription
                upload
                subtitles
                processing
                general
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Text("VideoLog \(Updater.currentVersion)").font(.caption).foregroundColor(
                    .secondary)
                Spacer()
                Button(T("Отмена", "Cancel")) { close() }
                    .keyboardShortcut(.cancelAction)
                Button(T("Сохранить", "Save")) {
                    s.onSave(s.cfg)
                    close()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(minWidth: 640, minHeight: 640)
        .onAppear { ffmpeg.refresh(s.cfg.ffmpegPath) }
    }

    // MARK: Sections

    private var videoFrame: some View {
        Section(T("Кадр видео", "Video frame")) {
            Picker(T("Кадрирование", "Crop"), selection: $s.cfg.frame) {
                ForEach(FrameCrop.allCases) { f in
                    Text(f.title).tag(f.rawValue)
                }
            }
            .pickerStyle(.radioGroup)
            Toggle(
                T("Лицо по центру (экспериментально)", "Keep face centered (experimental)"),
                isOn: $s.cfg.faceFraming)
            Text(
                T(
                    "Окно записи сразу показывает выбранный кадр. Квадрат и вертикаль вырезаются по центру с камеры (видео перекодируется аппаратно), горизонтальный — исходный поток без перекодирования.",
                    "The recorder shows the chosen frame live. Square and vertical are cropped from the center (hardware re-encode); landscape keeps the original stream without re-encoding."
                )
            ).font(.caption).foregroundColor(.secondary)
        }
    }

    private var storage: some View {
        Section(T("Хранение записей", "Storage")) {
            FolderRow(title: T("Основная папка", "Main folder"), path: $s.cfg.outputRoot)
            FolderRow(
                title: T(
                    "Запасная папка (если основной диск не подключён)",
                    "Fallback folder (if the main drive is not mounted)"),
                path: $s.cfg.fallbackRoot)
            Toggle(
                T(
                    "Хранить исходный .mov после обработки",
                    "Keep the original .mov after processing"),
                isOn: $s.cfg.keepOriginalMov)
            Text(
                T(
                    "Номер дня считается по папкам yyyy-MM-dd в обеих папках.",
                    "Day number is counted from yyyy-MM-dd folders in both locations.")
            ).font(.caption).foregroundColor(.secondary)
        }
    }

    private var ffmpegSection: some View {
        Section("ffmpeg") {
            HStack {
                if let p = ffmpeg.path {
                    Label(p, systemImage: "checkmark.circle.fill").foregroundColor(.green)
                        .lineLimit(1).truncationMode(.middle)
                } else {
                    Label(T("Не найден", "Not found"), systemImage: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                }
                Spacer()
                Button(
                    ffmpeg.installing ? T("Установка…", "Installing…") : T("Установить", "Install")
                ) {
                    ffmpeg.install { p in if let p { s.cfg.ffmpegPath = p } }
                }
                .disabled(ffmpeg.installing)
                Button(T("Указать путь…", "Choose…")) {
                    ffmpeg.choose { p in if let p { s.cfg.ffmpegPath = p } }
                }
            }
            if !ffmpeg.status.isEmpty {
                Text(ffmpeg.status).font(.caption).foregroundColor(.secondary)
            }
            Text(
                T(
                    "Нужен для шумодава, mp4, HUD-версии и mp3. «Установить» скачивает готовую сборку (~28 МБ) в папку приложения.",
                    "Required for noise reduction, mp4, HUD version and mp3. «Install» downloads a static build (~28 MB) into the app folder."
                )
            ).font(.caption).foregroundColor(.secondary)
        }
    }

    private var transcription: some View {
        Section(T("Распознавание речи", "Speech recognition")) {
            Picker(T("Режим", "Mode"), selection: $s.cfg.transcription.mode) {
                Text(T("Авто: сервер, иначе локальная модель", "Auto: server, else local model"))
                    .tag("auto")
                Text(T("Только сервер (URL)", "Server only (URL)")).tag("server")
                Text(T("Только локальная модель", "Local model only")).tag("local")
                Text(T("Выключено", "Off")).tag("off")
            }
            if s.cfg.transcription.mode != "off" && s.cfg.transcription.mode != "local" {
                TextField(
                    T("URL сервера (OpenAI-совместимый)", "Server URL (OpenAI-compatible)"),
                    text: $s.cfg.transcription.serverURL,
                    prompt: Text(TranscriptionConfig.defaultServerURL))
                SecureField(
                    T(
                        "Ключ (для VoiceCapture — любой / пусто)",
                        "API key (VoiceCapture: any / empty)"),
                    text: $s.cfg.transcription.serverKey)
                ModelField(
                    title: T("Модель на сервере (пусто = авто)", "Server model (empty = auto)"),
                    text: $s.cfg.transcription.serverModel,
                    prompt: "gigaam-v4 / whisper-1",
                    groups: [(T("Распознавание речи", "Speech-to-text"), s.serverModels)],
                    allowAuto: true,
                    onOpen: { if s.serverModels.isEmpty { s.checkServer() } })
                HStack {
                    Button(T("Проверить сервер", "Check server")) { s.checkServer() }
                    Text(s.serverStatus).font(.caption).foregroundColor(.secondary).lineLimit(2)
                }
                Text(
                    T(
                        "Локальный VoiceCapture: http://127.0.0.1:8791/v1. OpenAI: https://api.openai.com/v1 + ключ, модель whisper-1. Можно указать свой сервер.",
                        "Local VoiceCapture: http://127.0.0.1:8791/v1. OpenAI: https://api.openai.com/v1 + key, model whisper-1. Any own server works too."
                    )
                ).font(.caption).foregroundColor(.secondary)
            }
            if s.cfg.transcription.mode != "off" && s.cfg.transcription.mode != "server" {
                Picker(
                    T("Локальная модель", "Local model"), selection: $s.cfg.transcription.localModel
                ) {
                    Text(T("Авто (лучшая скачанная)", "Auto (best downloaded)")).tag("auto")
                    ForEach(LocalModel.allCases.filter(\.supported), id: \.rawValue) {
                        Text($0.title).tag($0.rawValue)
                    }
                }
                ForEach(LocalModel.allCases, id: \.rawValue) { m in modelRow(m) }
                if s.downloading != nil {
                    VStack(alignment: .leading) {
                        ProgressView(value: s.progress)
                        HStack {
                            Text(s.progressText).font(.caption)
                            Spacer()
                            Button(T("Отменить", "Cancel")) { s.cancelDownload() }
                        }
                    }
                } else if !s.progressText.isEmpty {
                    Text(s.progressText).font(.caption).foregroundColor(.secondary)
                }
            }
            Picker(T("Язык речи", "Speech language"), selection: $s.cfg.transcription.language) {
                Text(T("Авто", "Auto")).tag("")
                Text("Русский").tag("ru")
                Text("English").tag("en")
                Text("Українська").tag("uk")
                Text("Deutsch").tag("de")
                Text("Español").tag("es")
                Text("Français").tag("fr")
            }
        }
    }

    @ViewBuilder
    private func modelRow(_ m: LocalModel) -> some View {
        let _ = s.refreshTick
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(m.title)
                Text(
                    m.russianOnly
                        ? T(
                            "Русский, пунктуация · \(m.approxSize)",
                            "Russian, punctuation · \(m.approxSize)")
                        : T("25 языков · \(m.approxSize)", "25 languages · \(m.approxSize)")
                ).font(.caption).foregroundColor(.secondary)
            }
            Spacer()
            if !m.supported {
                Text(T("нужна macOS 26", "needs macOS 26")).font(.caption).foregroundColor(
                    .secondary)
            } else if m.isDownloaded {
                Label(
                    m.sharedWithVoiceCapture
                        ? T("Есть (из VoiceCapture)", "Installed (VoiceCapture)")
                        : T("Скачана", "Downloaded"),
                    systemImage: "checkmark.circle.fill"
                ).foregroundColor(.green).font(.caption)
            } else {
                Button(T("Скачать", "Download")) { s.download(m) }
                    .disabled(s.downloading != nil)
            }
        }
    }

    private var upload: some View {
        Section(T("Отправка на сервер (после обработки)", "Upload to a server (after processing)"))
        {
            Toggle(T("Отправлять mp3", "Send mp3"), isOn: $s.cfg.lifetrend.enabled)
            if s.cfg.lifetrend.enabled {
                TextField(
                    "URL", text: $s.cfg.lifetrend.url, prompt: Text("https://example.com/api/audio")
                )
                SecureField(
                    T("Ключ (X-API-Key / Bearer)", "Key (X-API-Key / Bearer)"),
                    text: $s.cfg.lifetrend.apiKey)
                TextField(T("Поле source", "Field source"), text: $s.cfg.lifetrend.source)
                TextField(T("Поле tag", "Field tag"), text: $s.cfg.lifetrend.tag)
                Stepper(
                    T(
                        "Таймаут: \(Int(s.cfg.lifetrend.timeoutSec)) с",
                        "Timeout: \(Int(s.cfg.lifetrend.timeoutSec)) s"),
                    value: $s.cfg.lifetrend.timeoutSec, in: 30...1800, step: 30)
                Text(
                    T(
                        "multipart/form-data: file (mp3), source, tag. Ответ JSON с полем id.",
                        "multipart/form-data: file (mp3), source, tag. JSON response with an id field."
                    )
                ).font(.caption).foregroundColor(.secondary)
            }
        }
    }

    private var subtitles: some View {
        Section(T("Субтитры с тайм-кодами (LLM)", "Timed subtitles (LLM)")) {
            Toggle(
                T("Делать субтитры (.srt)", "Make subtitles (.srt)"), isOn: $s.cfg.subtitles.enabled
            )
            if s.cfg.subtitles.enabled {
                TextField(
                    T("URL chat/completions", "chat/completions URL"), text: $s.cfg.subtitles.url)
                SecureField(T("Ключ", "API key"), text: $s.cfg.subtitles.apiKey)
                ModelField(
                    title: T("Модель (принимает аудио)", "Model (audio input)"),
                    text: $s.cfg.subtitles.model,
                    prompt: "gemini-3.8-flash",
                    groups: [
                        (T("Принимают аудио", "Accept audio"), s.subsModels.audio),
                        (T("Остальные", "Other"), s.subsModels.other),
                    ],
                    allowAuto: false,
                    onOpen: { if s.subsModels.audio.isEmpty { s.loadSubtitleModels() } })
                HStack {
                    Button(T("Обновить список моделей", "Refresh model list")) {
                        s.loadSubtitleModels()
                    }
                    Text(s.subsStatus).font(.caption).foregroundColor(.secondary).lineLimit(1)
                }
            }
        }
    }

    private var processing: some View {
        Section(T("Обработка", "Processing")) {
            VStack(alignment: .leading) {
                Text(
                    T(
                        "Фильтр шумодава (ffmpeg -af, {MODEL} = RNNoise)",
                        "Noise filter (ffmpeg -af, {MODEL} = RNNoise)")
                )
                .font(.caption)
                TextEditor(text: $s.cfg.audioFilter).font(.system(size: 11, design: .monospaced))
                    .frame(height: 54)
                Button(T("Сбросить по умолчанию", "Reset to default")) {
                    s.cfg.audioFilter = AppConfig.defaultFilter
                }.font(.caption)
            }
            TextField(T("Битрейт HUD-версии", "HUD version bitrate"), text: $s.cfg.hudBitrate)
        }
    }

    private var general: some View {
        Section(T("Общее", "General")) {
            Toggle(
                T(
                    "Запускать при входе и перезапускать после сбоя",
                    "Launch at login and restart after a crash"),
                isOn: $s.cfg.launchAtLogin)
            HStack {
                Button(T("Проверить обновления", "Check for updates")) {
                    Updater.shared.checkNow()
                }
                Spacer()
                Button(T("Мастер первого запуска…", "First-run wizard…")) {
                    close()
                    NotificationCenter.default.post(name: .showWizard, object: nil)
                }
            }
        }
    }
}

struct FolderRow: View {
    let title: String
    @Binding var path: String
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(path.isEmpty ? "—" : path).font(.caption).foregroundColor(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button(T("Выбрать…", "Choose…")) {
                if let p = chooseFolder(start: path) { path = p }
            }
        }
    }
}

func chooseFolder(start: String) -> String? {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.allowsMultipleSelection = false
    panel.prompt = T("Выбрать", "Choose")
    if !start.isEmpty { panel.directoryURL = URL(fileURLWithPath: start) }
    NSApp.activate(ignoringOtherApps: true)
    return panel.runModal() == .OK ? panel.url?.path : nil
}

extension Notification.Name {
    static let showWizard = Notification.Name("VideoLogShowWizard")
    static let showSettings = Notification.Name("VideoLogShowSettings")
}

/// Model id: free text + dropdown with the models the provider reports.
struct ModelField: View {
    let title: String
    @Binding var text: String
    let prompt: String
    let groups: [(String, [String])]
    let allowAuto: Bool
    let onOpen: () -> Void

    var body: some View {
        HStack {
            TextField(title, text: $text, prompt: Text(prompt))
            Menu {
                if allowAuto {
                    Button(T("Авто", "Auto")) { text = "" }
                    Divider()
                }
                let filled = groups.filter { !$0.1.isEmpty }
                if filled.isEmpty {
                    Text(T("Список пуст — проверьте URL и ключ", "Empty — check URL and key"))
                }
                ForEach(filled.indices, id: \.self) { i in
                    Section(filled[i].0) {
                        ForEach(filled[i].1, id: \.self) { id in
                            Button {
                                text = id
                            } label: {
                                if id == text {
                                    Label(id, systemImage: "checkmark")
                                } else {
                                    Text(id)
                                }
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "chevron.down.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(T("Выбрать из моделей провайдера", "Pick from the provider's models"))
        }
        .onAppear(perform: onOpen)
    }
}

/// Hosts SwiftUI windows (settings, wizard) as normal titled windows.
final class WindowHost: NSObject, NSWindowDelegate {
    private(set) var window: NSWindow?
    var onClose: () -> Void = {}

    private func host<V: View>(_ view: V) -> NSHostingView<V> {
        let h = NSHostingView(rootView: view)
        h.sizingOptions = []  // no constant window min-size re-measurement (UI lag)
        return h
    }

    func show<V: View>(title: String, size: NSSize, view: V) {
        if let window {
            window.contentView = host(view)
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            return
        }
        let w = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered,
            defer: false)
        w.title = title
        w.isReleasedWhenClosed = false
        // The recorder HUD is a .floating panel: a normal window would open BEHIND it
        // (Ivan: «кнопка настроек не реагирует»). Same level + ordered last = on top.
        w.level = .floating
        w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        w.delegate = self
        w.contentView = host(view)
        w.minSize = NSSize(width: 560, height: 480)
        w.center()
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        w.orderFrontRegardless()
    }

    func close() { window?.close() }

    func windowWillClose(_ notification: Notification) {
        window = nil
        onClose()
    }
}
