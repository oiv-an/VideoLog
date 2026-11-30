import AppKit

/// "Move to Applications" on first launch from the DMG / Downloads.
/// Apps started from a mounted image or a quarantined folder run from a random read-only
/// "App Translocation" path: the LaunchAgent and the updater would point there and the app
/// would not start after a reboot. So: copy to /Applications (or ~/Applications), relaunch.
enum AppMover {
    /// true = we are relaunching from the new place, the caller must stop.
    @MainActor
    static func moveIfNeeded() -> Bool {
        let bundle = Bundle.main.bundleURL.resolvingSymlinksInPath()
        guard bundle.pathExtension == "app" else { return false }  // dev run from .build
        let path = bundle.path
        if path.hasPrefix("/Applications/")
            || path.hasPrefix(NSHomeDirectory() + "/Applications/")
        {
            return false
        }
        let a = NSAlert()
        a.messageText = T("Переместить VideoLog в «Программы»?", "Move VideoLog to Applications?")
        a.informativeText = T(
            "Сейчас приложение запущено не из папки «Программы» (например, прямо из скачанного образа). Так не будут работать автозапуск и обновления.",
            "VideoLog is not running from the Applications folder (e.g. straight from the downloaded disk image). Autostart and updates need it to be there."
        )
        a.addButton(withTitle: T("Переместить", "Move to Applications"))
        a.addButton(withTitle: T("Не сейчас", "Not now"))
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return false }

        let fm = FileManager.default
        let name = bundle.lastPathComponent
        var dir = URL(fileURLWithPath: "/Applications")
        if !fm.isWritableFile(atPath: dir.path) {
            dir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Applications")
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        // No other copy can be running here: the single-instance check in AppDelegate runs
        // first and exits this process if one is (never kill a copy that may be recording).
        let dest = dir.appendingPathComponent(name)
        do {
            if fm.fileExists(atPath: dest.path) {
                try fm.trashItem(at: dest, resultingItemURL: nil)
            }
            try fm.copyItem(at: bundle, to: dest)
        } catch {
            let e = NSAlert()
            e.messageText = T("Не удалось переместить", "Could not move the app")
            e.informativeText =
                error.localizedDescription
                + T(
                    "\n\nПеретащите VideoLog в «Программы» вручную.",
                    "\n\nDrag VideoLog to Applications manually.")
            e.runModal()
            return false
        }
        _ = Shell.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", dest.path], timeout: 30)
        // Relaunch from the new place once this process has exited.
        let cmd = "sleep 1; /usr/bin/open \(q(dest.path))"
        _ = Shell.run(
            "/bin/sh", ["-c", "nohup /bin/sh -c \(q(cmd)) >/dev/null 2>&1 &"], timeout: 10)
        // Eject the disk image we were started from (best effort).
        if path.hasPrefix("/Volumes/") {
            let vol =
                "/Volumes/" + (path.dropFirst("/Volumes/".count).split(separator: "/").first ?? "")
            _ = Shell.run(
                "/bin/sh",
                [
                    "-c",
                    "nohup /bin/sh -c \(q("sleep 3; /usr/bin/hdiutil detach \(q(vol)) -quiet")) >/dev/null 2>&1 &",
                ],
                timeout: 10)
        }
        return true
    }

    private static func q(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
