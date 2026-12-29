<p align="center"><img src="Resources/icon/AppIcon-1024.png" width="160" alt="VideoLog icon"></p>

<h1 align="center">VideoLog</h1>

<p align="center">
  <a href="https://github.com/oiv-an/VideoLog/releases/latest/download/VideoLog.dmg"><b>⬇ Download VideoLog for macOS (DMG)</b></a><br>
  <sub>Apple Silicon · macOS 15+ · signed &amp; notarized by Apple · free, MIT</sub>
</p>

A one-button video diary for macOS. A small orb sits on the right edge of your screen. Click it, press **Record**, talk, press **Stop**. VideoLog does the rest:

- frames the shot: 16:9, 1:1 or 9:16, with optional smooth face follow,
- cleans up the sound (RNNoise noise reduction + loudness normalization),
- saves an `mp4` and a version with an on-screen HUD (date, day number, city, weather),
- makes an `mp3`,
- transcribes your speech locally (GigaAM / Fluid Speech Pro) or through any OpenAI-compatible server,
- organizes everything into day folders: `2026-11-30/D15_R01_2026-11-30_09-12-44_City_CC/`.

Everything runs on your Mac. Nothing goes to the internet unless you turn it on in Settings.

**[Русская версия ниже ↓](#videolog-ru)**

## Requirements

- macOS 15 or newer, Apple Silicon.
- FFmpeg. VideoLog can download it for you (one button on first run), or you can use Homebrew (`brew install ffmpeg`) or point to your own binary.

## Install (no build needed)

1. **[Download VideoLog.dmg](https://github.com/oiv-an/VideoLog/releases/latest/download/VideoLog.dmg)** and open it.
2. Drag **VideoLog** to **Applications**, then open it from Applications. (Started straight from the disk image? VideoLog offers to move itself there.)
3. Follow the setup wizard: save folder → allow Camera and Microphone → **Install FFmpeg** (one click) → speech recognition (optional).

Done: the orb appears on the right edge of the screen. Click it to open the recorder, **Space** starts/stops recording. VideoLog starts at login by itself.

After a recording the window shows the processing steps, the transcript and a raw/clean sound comparison. Close it, and the next time the recorder opens clean, ready for a new entry; the files stay in the day folder. If transcription, subtitles or upload failed, press **↻ RETRY** before closing the window.

VideoLog updates itself. It checks GitHub Releases after launch and once a day, verifies the signature of the new version and installs it when its windows are closed and nobody has used the Mac for a minute. A recording or processing is never interrupted. To update right away, press ↻ in the recorder or right-click the orb → *Check for updates*. A build you made from source does not update by itself.

**If something doesn't work**

- *No camera image / "no access"*: System Settings → Privacy & Security → Camera / Microphone → turn on **VideoLog**.
- *No mp4 / HUD / mp3 after recording*: FFmpeg is missing — click **INSTALL** in the yellow banner of the recorder.
- *City shows "(IP)"*: location access is off; allow it in Privacy & Security → Location Services (optional).

## Camera and framing

Everything is in the recorder window. Resize it from any edge or corner: the video adapts, and the preview shows exactly what ends up in the mp4.

- **Camera and resolution**: pick any connected camera and its resolution. *Auto* takes the best one for the chosen frame. The choice is remembered for each camera.
- **Frame**: 16:9, 1:1 or 9:16. Square and vertical videos are cut out of the camera picture, so 4K gives the sharpest 9:16.
- **Face framing (beta)**:

| Button   | What it does                                                   |
| -------- | -------------------------------------------------------------- |
| **FACE** | Centers your face for 15 seconds, then locks the frame.        |
| **∞**    | Follows your face smoothly all the time, also while recording. |
| **✕**    | Off: the frame stays in the center.                            |

- **Grid**: rule-of-thirds lines for 10 seconds, only in the preview.

## Speech recognition

Settings → *Transcription*:

| Mode               | What it does                                                                                                                                                                                                                                        |
| ------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Auto** (default) | Uses the server if it responds, otherwise a downloaded local model, otherwise skips.                                                                                                                                                                |
| **Server**         | Any OpenAI-compatible `/v1/audio/transcriptions` endpoint: [VoiceCapture](https://github.com/oiv-an/voice-capture-mac) (`http://127.0.0.1:8791/v1`, any key), OpenAI (`https://api.openai.com/v1` + key, model `whisper-1`), Groq, your own server. |
| **Local**          | Core ML models downloaded in the app: GigaAM v4 (macOS 26+), GigaAM v3, Fluid Speech Pro. If VoiceCapture is installed, its models are reused, so nothing is downloaded twice.                                                                      |
| **Off**            | No transcript.                                                                                                                                                                                                                                      |

## Optional integrations (off by default)

- **Upload** the mp3 to any webhook (`multipart/form-data`: `file`, `source`, `tag`).
- **Timed subtitles** (`.srt`) through any OpenAI-compatible chat endpoint that accepts audio input.

## Keyboard

- Space: start/stop recording in the recorder window.
- ⌘, opens Settings.

## Build from source

```sh
swift build -c release          # binary: .build/release/VideoDiary
./release.sh                    # signed + notarized DMG and update zip in dist/ (needs your Developer ID)
```

`build.sh` is the author's personal install script (local certificate + LaunchAgent).

## License

MIT — see [LICENSE](LICENSE). Models and FFmpeg are downloaded separately under their own licenses (listed in LICENSE).

---

<a id="videolog-ru"></a>

# VideoLog (RU)

**[⬇ Скачать VideoLog для macOS (DMG)](https://github.com/oiv-an/VideoLog/releases/latest/download/VideoLog.dmg)** · Apple Silicon, macOS 15+, подписано и проверено Apple, бесплатно.

Видеодневник для macOS в одну кнопку. Справа на экране висит кружок: клик → «Запись» → говорите → «Стоп». Дальше VideoLog всё сделает сам:

- выстроит кадр: 16:9, 1:1 или 9:16, по желанию с плавным слежением за лицом;
- почистит звук (шумодав RNNoise + нормализация громкости);
- сохранит `mp4` и версию с HUD (дата, номер дня, город, погода);
- сделает `mp3`;
- распознает речь локально (GigaAM / Fluid Speech Pro) или через любой OpenAI-совместимый сервер;
- разложит всё по папкам дней. Номер дня считается от первой записи, а пропущенные дни HUD показывает сам.

Всё работает на вашем Mac. В интернет ничего не уходит, пока вы сами не включите это в настройках.

## Требования

- macOS 15+, Apple Silicon.
- FFmpeg: приложение скачает его само (кнопка в мастере). Можно и через Homebrew или указать свой путь.

## Установка (собирать ничего не нужно)

1. **[Скачайте VideoLog.dmg](https://github.com/oiv-an/VideoLog/releases/latest/download/VideoLog.dmg)** и откройте его.
2. Перетащите **VideoLog** в **Программы** и запустите оттуда. (Запустили прямо из образа — приложение само предложит переехать в «Программы».)
3. Мастер первого запуска: папка для записей → доступ к камере и микрофону → **Установить FFmpeg** (одна кнопка) → распознавание речи (по желанию).

Всё: справа на экране появится кружок. Клик — окно записи, **Пробел** — старт/стоп. При входе в систему VideoLog запускается сам.

После записи в окне видны шаги обработки, текст и сравнение звука до и после очистки. Закройте окно, и в следующий раз оно откроется чистым, готовым к новой записи, а файлы останутся в папке дня. Если распознавание, субтитры или загрузка не удались, нажмите **↻ ПОВТОРИТЬ** до закрытия окна.

VideoLog обновляется сам. Он проверяет GitHub Releases после запуска и раз в сутки, сверяет подпись новой версии и ставит её, когда окна приложения закрыты и за Mac минуту никто не работает. Запись и обработка не прерываются. Чтобы обновиться сразу, нажмите ↻ в окне записи или правой кнопкой по кружку → «Проверить обновления». Версия, собранная из исходников, сама не обновляется.

**Если что-то не работает**

- *Нет картинки с камеры / «нет доступа»*: Системные настройки → Конфиденциальность и безопасность → Камера / Микрофон → включите **VideoLog**.
- *После записи нет mp4 / HUD / mp3*: не установлен FFmpeg — нажмите **УСТАНОВИТЬ** в жёлтой плашке окна записи.
- *У города пометка «(IP)»*: выключен доступ к геолокации, включите в «Службы геолокации» (по желанию).

## Камера и кадр

Всё находится в окне записи. Его размер меняется за любой край или угол: видео подстраивается, а превью показывает ровно то, что попадёт в mp4.

- **Камера и разрешение**: любая подключённая камера и её разрешение. «Авто» берёт лучшее для выбранного кадра. Выбор запоминается для каждой камеры.
- **Кадр**: 16:9, 1:1 или 9:16. Квадрат и вертикаль вырезаются из картинки камеры, поэтому самое чёткое 9:16 получается из 4K.
- **Лицо в кадре (бета)**:

| Кнопка   | Что делает                                                     |
| -------- | -------------------------------------------------------------- |
| **ЛИЦО** | 15 секунд ставит лицо по центру, потом фиксирует кадр.         |
| **∞**    | Плавно следит за лицом всё время, в том числе во время записи. |
| **✕**    | Выключено: кадр по центру.                                     |

- **Сетка**: линии третей на 10 секунд, только в превью.

## Распознавание речи

Настройки → «Распознавание»:

- **Авто**: сначала сервер, если он отвечает. Нет сервера — скачанная локальная модель. Нет модели — шаг пропускается.
- **Сервер**: любой URL c OpenAI-совместимым API. Например, [VoiceCapture](https://github.com/oiv-an/voice-capture-mac) (`http://127.0.0.1:8791/v1`, ключ любой), OpenAI или свой сервер.
- **Локально**: GigaAM v4 (macOS 26+), GigaAM v3, Fluid Speech Pro. Модели VoiceCapture подхватываются автоматически, повторно ничего не качается.
- **Выкл.**

## Лицензия

MIT, см. [LICENSE](LICENSE).
