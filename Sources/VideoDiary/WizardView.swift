import AVFoundation
import CoreLocation
import SwiftUI

/// First-run wizard: folder → permissions → ffmpeg → speech recognition → autostart.
struct WizardView: View {
    @ObservedObject var s: SettingsModel
    @ObservedObject private var ffmpeg = FFmpeg.shared
    @State private var step = 0
    @State private var cam = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var mic = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var locAsked = false
    private let loc = CLLocationManager()
    var finish: () -> Void

    private let titles = [
        T("Добро пожаловать", "Welcome"), T("Папка", "Folder"), T("Доступы", "Permissions"),
        "ffmpeg", T("Распознавание", "Recognition"), T("Готово", "Done"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                ForEach(titles.indices, id: \.self) { i in
                    Text(titles[i]).font(.caption.weight(i == step ? .bold : .regular))
                        .foregroundColor(i == step ? .accentColor : .secondary)
                    if i < titles.count - 1 { Text("›").foregroundColor(.secondary) }
                }
            }
            .padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
            }
            Divider()
            HStack {
                if step > 0 { Button(T("Назад", "Back")) { step -= 1 } }
                Spacer()
                if step < titles.count - 1 {
                    Button(T("Далее", "Next")) { next() }.keyboardShortcut(.defaultAction)
                        .disabled(step == 1 && s.cfg.outputRoot.isEmpty)
                } else {
                    Button(T("Начать", "Start")) {
                        s.cfg.setupDone = true
                        s.onSave(s.cfg)
                        finish()
                    }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(14)
        }
        .frame(width: 620, height: 520)
    }

    private func next() {
        if step == 3 { s.checkServer() }
        step += 1
    }

    @ViewBuilder private var content: some View {
        switch step {
        case 0:
            Text("VideoLog").font(.largeTitle.bold())
            Text(
                T(
                    "Видеодневник одной кнопкой. Кружок справа на экране → окно записи → «Запись». После остановки приложение само делает чистый звук (шумодав), mp4, версию с HUD, mp3 и текст.",
                    "A one-button video diary. The orb on the right edge → recording window → «Record». After you stop, the app makes clean audio (noise reduction), mp4, a HUD version, mp3 and a transcript."
                ))
            Text(
                T(
                    "Всё обрабатывается на этом Mac. Отправка на серверы выключена, пока вы сами её не включите в настройках.",
                    "Everything is processed on this Mac. Nothing is uploaded unless you enable it in Settings."
                )
            ).foregroundColor(.secondary)
        case 1:
            Text(T("Куда сохранять записи?", "Where to save recordings?")).font(.title2.bold())
            FolderRow(title: T("Папка видеодневника", "Diary folder"), path: $s.cfg.outputRoot)
            FolderRow(
                title: T(
                    "Запасная папка (если основной диск не подключён)",
                    "Fallback (if the main drive is not mounted)"), path: $s.cfg.fallbackRoot)
            Text(
                T(
                    "Внутри создаются папки по дням: 2026-11-30/D01_R01_…/. Номер дня считается от первой записи.",
                    "Day folders are created inside: 2026-11-30/D01_R01_…/. Day number counts from your first recording."
                )
            ).font(.caption).foregroundColor(.secondary)
        case 2:
            Text(T("Доступ к камере, микрофону и геопозиции", "Camera, microphone and location"))
                .font(.title2.bold())
            permRow(T("Камера", "Camera"), cam) {
                AVCaptureDevice.requestAccess(for: .video) { _ in
                    DispatchQueue.main.async {
                        cam = AVCaptureDevice.authorizationStatus(for: .video)
                    }
                }
            }
            permRow(T("Микрофон", "Microphone"), mic) {
                AVCaptureDevice.requestAccess(for: .audio) { _ in
                    DispatchQueue.main.async {
                        mic = AVCaptureDevice.authorizationStatus(for: .audio)
                    }
                }
            }
            HStack {
                Text(
                    T(
                        "Геопозиция (город и погода в описании)",
                        "Location (city and weather in notes)"))
                Spacer()
                Button(locAsked ? T("Запрошено", "Requested") : T("Разрешить", "Allow")) {
                    loc.requestWhenInUseAuthorization()
                    locAsked = true
                }.disabled(locAsked)
            }
            Text(
                T(
                    "Без геопозиции город определяется по IP. Камеру и микрофон можно разрешить и при первой записи.",
                    "Without location the city is taken from IP. Camera and mic can also be allowed on first recording."
                )
            ).font(.caption).foregroundColor(.secondary)
        case 3:
            Text("ffmpeg").font(.title2.bold())
            Text(
                T(
                    "Нужен для обработки: шумодав RNNoise, mp4, HUD-версия, mp3.",
                    "Needed for processing: RNNoise noise reduction, mp4, HUD version, mp3.")
            )
            if let p = ffmpeg.path {
                Label(T("Найден: ", "Found: ") + p, systemImage: "checkmark.circle.fill")
                    .foregroundColor(.green)
            } else {
                Label(T("Не найден", "Not found"), systemImage: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                HStack {
                    Button(
                        ffmpeg.installing
                            ? T("Установка…", "Installing…")
                            : T("Установить ffmpeg", "Install ffmpeg")
                    ) {
                        ffmpeg.install { p in if let p { s.cfg.ffmpegPath = p } }
                    }.disabled(ffmpeg.installing)
                    Button(T("Указать путь…", "Choose path…")) {
                        ffmpeg.choose { p in if let p { s.cfg.ffmpegPath = p } }
                    }
                }
                if !ffmpeg.status.isEmpty { Text(ffmpeg.status).font(.caption) }
                Text(
                    T(
                        "Скачивается готовая сборка для Apple Silicon (~28 МБ) в папку приложения. Homebrew не нужен.",
                        "Downloads a ready Apple Silicon build (~28 MB) into the app folder. No Homebrew needed."
                    )
                ).font(.caption).foregroundColor(.secondary)
            }
        case 4:
            Text(T("Распознавание речи", "Speech recognition")).font(.title2.bold())
            if s.serverStatus.hasPrefix("✓") {
                Label(
                    T(
                        "Найден локальный сервер распознавания (VoiceCapture) — модели скачивать не нужно.",
                        "Local recognition server found (VoiceCapture) — no download needed."),
                    systemImage: "checkmark.circle.fill"
                ).foregroundColor(.green)
                Text(s.serverStatus).font(.caption).foregroundColor(.secondary)
            } else {
                Text(
                    T(
                        "Скачайте модель — распознавание будет работать без интернета. Или укажите сервер позже в настройках.",
                        "Download a model to transcribe offline. Or set a server URL later in Settings."
                    ))
                ForEach(LocalModel.allCases.filter(\.supported), id: \.rawValue) { m in
                    HStack {
                        Text(
                            m.title
                                + (m == LocalModel.recommended
                                    ? T(" (рекомендуется)", " (recommended)") : ""))
                        Spacer()
                        Text(m.approxSize).font(.caption).foregroundColor(.secondary)
                        if m.isDownloaded {
                            Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                        } else {
                            Button(T("Скачать", "Download")) { s.download(m) }
                                .disabled(s.downloading != nil)
                        }
                    }
                }
                if s.downloading != nil {
                    ProgressView(value: s.progress)
                    Text(s.progressText).font(.caption)
                } else if !s.progressText.isEmpty {
                    Text(s.progressText).font(.caption)
                }
                Button(T("Проверить сервер ещё раз", "Check server again")) { s.checkServer() }
                    .font(.caption)
            }
        default:
            Text(T("Готово", "All set")).font(.title2.bold())
            Toggle(
                T("Запускать при входе в систему", "Launch at login"), isOn: $s.cfg.launchAtLogin)
            Text(
                T(
                    "Кружок висит справа на основном экране. Клик — окно записи, пробел — старт/стоп. Настройки: правый клик по кружку.",
                    "The orb sits on the right edge of the main screen. Click — recording window, Space — start/stop. Settings: right-click the orb."
                )
            ).foregroundColor(.secondary)
        }
    }

    private func permRow(_ title: String, _ st: AVAuthorizationStatus, ask: @escaping () -> Void)
        -> some View
    {
        HStack {
            Text(title)
            Spacer()
            switch st {
            case .authorized:
                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
            case .denied, .restricted:
                Button(T("Открыть Настройки", "Open Settings")) {
                    NSWorkspace.shared.open(
                        URL(
                            string:
                                "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
                        )!)
                }
            default:
                Button(T("Разрешить", "Allow"), action: ask)
            }
        }
    }
}
