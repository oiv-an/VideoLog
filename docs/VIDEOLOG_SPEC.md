# VideoLog — public rebuild of VideoDiary (spec)

Status: agreed requirements, discussion phase (2026-11-30). No code yet.
Source of truth for the rebuild. The personal VideoDiary in this folder stays untouched and
running until VideoLog is released and Ivan switches.

## Ivan's decisions (2026-11-30)

- Product name: **VideoLog**. Fully open source on GitHub (public repo named `VideoLog`).
- Location: **this folder** (`/Users/ivol/PO/MAC/Video_Salli`), no new folder (Ivan, 2026-11-30).
  The rebuild happens in place, step by step, keeping Ivan's working install.
- Voice server client is ALREADY in code (2026-11-30): `Sources/VideoDiary/VoiceServer.swift`,
  `AppConfig.voiceServer`, Processor step "stt" tries it first. Port placeholder
  `VoiceServerConfig.defaultPort = 8791` — replace when Ivan gives the real port.
- Rebuild as a clean product, but with **100% feature parity**:
  «Новая версия должна быть ровно точно такой же, со всем же функционалом.»
  «Ни в коем случае нельзя ничего потерять.»
- Ivan's own install after migration must look and work **exactly as now**, and his recording
  days must not be lost: «не потерялись мои дни … как сейчас отображается, так и должно
  отображаться.»
- Minimum macOS 15. GigaAM v4 (needs macOS 26) is hidden on older systems.
- UI languages: Russian + English.
- Current personal VideoDiary stays as is until the new version is released.

## Feature parity checklist (everything from VideoDiary)

- Floating orb: always on top, all Spaces, right edge / vertical middle of the primary screen,
  soft glow without square, pulse + spinning dashed ring, red = recording (timer),
  amber = processing ("PROC"). Click toggles HUD; drag is temporary.
- HUD (Pandora/Avatar style): camera preview, camera + mic pickers (prefer external / DJI),
  level meter, DAY N / record N, missed-day warning ("⚠ ВЫ ВЧЕРА ПРОПУСТИЛИ ДЕНЬ" /
  "⚠ ПРОПУЩЕНО ДНЕЙ ПОДРЯД: N"), location + weather, processing steps with retry,
  A/B raw vs clean playback, open folder.
- Recording: AVFoundation, best format ≤4K @30fps, H.264 video + LPCM 24-bit 48 kHz stereo .mov.
- Day numbering: calendar days since the first non-empty `yyyy-MM-dd` folder across primary +
  fallback roots (+1); missed days = consecutive empty days before today.
- Naming: `<root>/yyyy-MM-dd/DNN_RNN_yyyy-MM-dd_HH-mm-ss_City_CC/<base>_*` — unchanged.
- Storage: primary root (e.g. RAID) + local fallback when the volume is not mounted.
- Processing pipeline (same steps, same outputs, same file names):
  1. AUDIO RAW — extract.
  2. AUDIO CLEAN — the CURRENT ffmpeg chain, kept exactly (Ivan likes it):
     `highpass=f=80,aresample=48000,arnndn=m='{MODEL}':mix=0.95,acompressor=threshold=0.1:ratio=3:attack=5:release=150:makeup=1.5,loudnorm=I=-16:TP=-1.5:LRA=9`
     with bundled RNNoise model `cb.rnnn`.
  3. VIDEO — mp4 with clean audio.
  4. VIDEO HUD — burned-in HUD version (HEVC hardware, bitrate `hudBitrate`, default 3M).
  5. AUDIO MP3.
  6. UPLOAD — to any server (LifeTrend-compatible multipart: file, `source`, `tag`, API key).
  7. SUBTITLES — timed transcript + SRT via OpenAI-compatible LLM chat with input_audio.
  8. TRANSCRIPT — local STT (new default) or OpenAI-compatible cloud STT.
  - meta.json (incl. `missed_days_before`, location, weather, files, lifetrend_id),
    details.md, keepOriginalMov option.
- Context: CoreLocation → ipwho.is fallback; weather from open-meteo.
- CLI modes: `--hud`, `--subs`, `--process`, `--upload` <folder>.
- Always-on: autostart at login + restart after crash; single instance; never restart while
  recording/processing.

## New for the public product

- First-run wizard: choose save folder (+ optional fallback), camera/mic/location permissions,
  ffmpeg check/install, STT model download with progress, autostart toggle.
- **ffmpeg is required, NOT bundled** (Ivan, 2026-11-30: «вшивать не будем … Давай кнопку
  установить»). DONE in code: `Sources/VideoDiary/FFmpeg.swift` — resolve order: configured path →
  own copy `~/Library/Application Support/VideoDiary/bin/ffmpeg` → `/opt/homebrew/bin` →
  `/usr/local/bin`. HUD shows an amber banner «⚠ FFMPEG НЕ НАЙДЕН» with «УСТАНОВИТЬ» (downloads
  https://ffmpeg.martin-riedl.de/redirect/latest/macos/arm64/release/ffmpeg.zip, ~28 MB zip /
  67 MB binary, unzip via ditto, chmod 755, drop quarantine, ad-hoc sign only if unsigned,
  verify `-version`) and «УКАЗАТЬ ПУТЬ»; chosen path saved to config (`ConfigStore.save`).
  Verified 2026-11-30: that build (FFmpeg 9.1) is signed and has arnndn, loudnorm, libmp3lame,
  hevc_videotoolbox. In the first-run wizard the same check becomes a wizard step.
- Local STT ported from VoiceCapture (`/Users/ivol/PO/PHYTON/VoiceCapture`, read-only source):
  GigaAM v4 (macOS 26+, ~960 MB) → GigaAM v3 → Fluid Speech Pro (FluidAudio 0.15.5, ~652 MB,
  CC BY 4.0 attribution required).
- **Shared local voice server (Ivan, 2026-11-30):** speech models must not be duplicated across
  apps. Plan: one local voice recognition server on the Mac with all models; every app that needs
  STT (VideoLog, VoiceCapture, CODEX-VOICE, …) connects to it instead of downloading its own copy.
  VideoLog design consequence:
  - STT is a pluggable provider behind one interface; the wire contract is OpenAI-compatible
    `POST /v1/audio/transcriptions` (+ `GET /v1/models`, `GET /health`), same as the central
    GigaAM service, so local server / central / OpenAI are the same client code.
  - Provider order in the wizard: 1) local voice server if detected on loopback (no download);
    2) built-in model download (for ordinary users without the server); 3) cloud
    OpenAI-compatible (off by default).
  - **Decision (Ivan, 2026-11-30): the server lives inside VoiceCapture** (option C; Ivan has
    already started it there — VoiceCapture CURRENT_TASK "Local speech-recognition server for
    other apps": OpenAI-compatible HTTP on 127.0.0.1 via `NWListener`, suggested port 8791,
    optional bearer token, toggle off by default; models gigaam-v3/v4, parakeet-v3,
    fluid-speech-pro, whisper). VideoLog does NOT modify VoiceCapture.
  - VideoLog behaviour: on start / before each transcription, probe the VoiceCapture server
    (`GET /health`, then `GET /v1/models`). If it is up → use it, do NOT download models,
    hide/skip the model-download step. If it is down → fall back to VideoLog's own downloaded
    model (if any), else show "запустите VoiceCapture или скачайте модель".
  - **Final contract (Ivan, 2026-11-30):** OpenAI-compatible HTTP server on `127.0.0.1`,
    **no keys / no auth** (send no Authorization header). Port: TBD, Ivan will give it later →
    one constant `VoiceServer.defaultPort` (placeholder) + overridable URL in settings.
    No discovery file (server.json idea dropped).
  - Model selection: VideoLog asks for `gigaam-v4` if listed in `/v1/models`, else `gigaam-v3`,
    else `fluid-speech-pro` (same priority as local download).
- Settings page with every personal option, all OFF by default for new users: OpenAI-compatible
  STT (url/key/model), upload to any server, LLM subtitles, second root, ffmpeg path,
  audio filter, HUD bitrate, keep original .mov.
- Installer + auto-update: signed (Developer ID `DS7F734RRM`) + notarized DMG on GitHub
  Releases; in-app updater (base: VoiceCapture `Updater.swift`, GitHub releases/latest).
- Secrets never in the repo; keys stored locally (Keychain or chmod 600 config).

## Migration for Ivan (must be lossless)

- Import existing `~/.config/videodiary/config.json` (outputRoot RAID, fallbackRoot
  `~/Movies/VideoDiary`, ffmpegPath, audioFilter, lifetrend, subtitles, stt) and UserDefaults of
  `pro.ivol.videodiary` (cameraID, micID, HUD frame).
- Same roots → same day folders → same DAY number and missed-day warning.
  Existing folders on 2026-11-30: RAID 2026-11-16/17/18/22/24/29, fallback 2026-11-19.
- Replace the old LaunchAgent `pro.ivol.videodiary` only with Ivan's permission and only when no
  recording/processing is active.

## Implementation status (2026-11-30, v1.0.0)

- Same bundle id `pro.ivol.videodiary`, same config `~/.config/videodiary/config.json`, same
  UserDefaults and LaunchAgent label → migration is a no-op: Ivan's existing config has no
  `setupDone` key = treated as done (no wizard), his roots/integrations stay as they are.
  Only visible change for him: app name "VideoLog", orb right-click menu, ⌘, settings, and the
  TRANSCRIPT step now runs (auto mode → VoiceCapture server on 8791).
- Code: `Config.swift` (new-user defaults, save), `STT/*` (server + local GigaAM v3/v4 + Fluid
  Speech Pro), `FFmpeg.swift`, `SettingsView.swift`, `WizardView.swift`, `Updater.swift`
  (repo `oiv-an/VideoLog`, asset `VideoLog-<ver>-macOS-arm64.zip`), `Autostart.swift`,
  `Localization.swift` (`T(ru,en)`), `Resources/ru.lproj/InfoPlist.strings`.
- Release: `./release.sh` → `dist/VideoLog-<ver>.dmg` + update zip, Developer ID + hardened
  runtime (`Resources/VideoLog.entitlements`) + notarized + stapled. v1.0.0 notarization
  Accepted (id a3439bc5-4cb2-41a4-9ed7-ad03f4481e0c).
- Personal install: `./build.sh` (local cert, LaunchAgent, recording guard) — unchanged flow.
- Not done: GitHub repo creation/push and publishing the release (needs Ivan's yes).
