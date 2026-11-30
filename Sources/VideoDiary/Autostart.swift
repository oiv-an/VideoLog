import Foundation

/// Always-on: user LaunchAgent (start at login + restart after crash, KeepAlive).
/// Same plist format as Ivan's build.sh, so his existing agent is recognised as-is.
enum Autostart {
    static let label = "pro.ivol.videodiary"
    static var plistURL: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    static var domain: String { "gui/\(getuid())" }

    static func plist(executable: String) -> String {
        let log = NSHomeDirectory() + "/Library/Logs/VideoDiary.log"
        return """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>Label</key><string>\(label)</string>
                <key>ProgramArguments</key>
                <array><string>\(executable)</string></array>
                <key>RunAtLoad</key><true/>
                <key>KeepAlive</key>
                <dict><key>SuccessfulExit</key><false/></dict>
                <key>ThrottleInterval</key><integer>10</integer>
                <key>LimitLoadToSessionType</key><string>Aqua</string>
                <key>ProcessType</key><string>Interactive</string>
                <key>StandardOutPath</key><string>\(log)</string>
                <key>StandardErrorPath</key><string>\(log)</string>
            </dict>
            </plist>

            """
    }

    /// Program path written in the existing agent (nil = no agent).
    static func installedProgram() -> String? {
        guard let d = NSDictionary(contentsOf: plistURL),
            let args = d["ProgramArguments"] as? [String]
        else { return nil }
        return args.first
    }

    static var isLoaded: Bool {
        Shell.run("/bin/launchctl", ["print", "\(domain)/\(label)"], timeout: 10).status == 0
    }

    /// Bring the agent in line with the setting. Never boots out a running job (that would
    /// kill this very process, maybe mid-recording): disabling just removes the plist, so the
    /// app is not started at the next login.
    static func apply(enabled: Bool) {
        guard Bundle.main.bundleURL.pathExtension == "app",
            let exe = Bundle.main.executablePath
        else { return }  // running from .build (dev) — leave agents alone
        let fm = FileManager.default
        if !enabled {
            if installedProgram() == exe { try? fm.removeItem(at: plistURL) }
            return
        }
        let want = plist(executable: exe)
        let have = try? String(contentsOf: plistURL, encoding: .utf8)
        if have != want && installedProgram() != exe {
            try? fm.createDirectory(
                at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.createDirectory(
                atPath: NSHomeDirectory() + "/Library/Logs", withIntermediateDirectories: true)
            try? want.write(to: plistURL, atomically: true, encoding: .utf8)
        }
        if !isLoaded {
            // RunAtLoad starts a second copy; it sees us and exits 0 (single instance).
            _ = Shell.run("/bin/launchctl", ["bootstrap", domain, plistURL.path], timeout: 15)
        }
    }
}
