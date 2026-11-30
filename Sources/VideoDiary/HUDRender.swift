import AVFoundation
import AppKit
import SwiftUI

/// Text shown on the burned-in HUD (taken from meta.json at render time).
struct HUDLines {
    var title: String  // VIDEO LOG · DAY 1 · RECORD 02
    var sub: String  // 2026-11-16 12:10:05 · Asia/Saigon
    var cam: String
    var mic: String
    var format: String
    var place: String
    var weather: String
}

/// Static full-frame overlay (transparent PNG), same look as the live panel.
struct HUDOverlayStatic: View {
    let lines: HUDLines
    let size: CGSize

    var body: some View {
        let k = size.height / 640
        ZStack {
            Scanlines()
            Reticle().scaleEffect(k)
            CornerBrackets(len: 22 * k).stroke(HUD.cyan, lineWidth: 2.5 * k).padding(14 * k)
            VStack(spacing: 0) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3 * k) {
                        Text(lines.title).font(HUD.mono(20 * k, .bold))
                        Text(lines.sub).font(HUD.mono(11 * k)).opacity(0.75)
                        Spacer().frame(height: 4 * k)
                        Text("CAM: \(lines.cam)").font(HUD.mono(10 * k))
                        Text("MIC: \(lines.mic)").font(HUD.mono(10 * k))
                        Text(lines.format).font(HUD.mono(10 * k))
                    }
                    Spacer()
                }
                Spacer()
                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 3 * k) {
                        if !lines.place.isEmpty {
                            Text("◎ \(lines.place)").font(HUD.mono(12 * k, .bold))
                        }
                        if !lines.weather.isEmpty {
                            Text("☁ \(lines.weather)").font(HUD.mono(10 * k))
                        }
                    }
                    Spacer()
                    Text("PANDORA · RDA LINK").font(HUD.mono(9 * k)).opacity(0.6)
                }
            }
            .padding(32 * k)
            .foregroundColor(HUD.cyan)
            .shadow(color: .black, radius: 2 * k)
        }
        .frame(width: size.width, height: size.height)
    }
}

/// Small dynamic box: blinking dot + REC timer, rendered at 2 fps.
struct HUDTimer: View {
    let elapsed: Int
    let dotOn: Bool
    let size: CGSize
    let k: CGFloat

    var body: some View {
        HStack(spacing: 8 * k) {
            Spacer()
            Circle().fill(HUD.red).frame(width: 11 * k, height: 11 * k).opacity(dotOn ? 1 : 0.2)
            Text("REC  " + fmtTime(TimeInterval(elapsed))).font(HUD.mono(16 * k, .bold))
                .foregroundColor(HUD.red)
        }
        .shadow(color: .black, radius: 2 * k)
        .frame(width: size.width, height: size.height)
    }
}

@MainActor
enum HUDRender {
    static func png<V: View>(_ view: V, size: CGSize, to url: URL) -> Bool {
        let r = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        r.scale = 1
        r.isOpaque = false
        guard let cg = r.cgImage,
            let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
        else { return false }
        return (try? data.write(to: url)) != nil
    }
}

extension HUDLines {
    init(meta m: [String: Any]) {
        func s(_ k: String) -> String { m[k].map { "\($0)" } ?? "" }
        let place = m["location"] as? [String: Any]
        let w = m["weather"] as? [String: Any]
        let placeText = [place?["city"], place?["country"]].compactMap { $0 as? String }
            .filter { !$0.isEmpty }.joined(separator: ", ")
        var weatherText = ""
        if let w {
            let t = (w["tempC"] as? Double).map { String(format: "%+.0f°C · ", $0) } ?? ""
            weatherText = t + ((w["text"] as? String) ?? "")
        }
        let day = (m["day_number"] as? Int) ?? 0
        let rec = (m["record_number"] as? Int) ?? 0
        self.init(
            title: String(format: "VIDEO LOG · DAY %d · RECORD %02d", day, rec),
            sub: "\(s("recorded_local")) · \(s("timezone"))",
            cam: s("camera"), mic: s("microphone"), format: s("video_format"),
            place: placeText, weather: weatherText)
    }
}

/// Size for the HUD version: source size, short side downscaled to max 1080 px, even numbers
/// (16:9 → 1920×1080, 1:1 → 1080×1080, 9:16 → 1080×1920).
func hudTargetSize(for video: URL) -> CGSize {
    let track = AVURLAsset(url: video).tracks(withMediaType: .video).first
    var sz =
        track.map { $0.naturalSize.applying($0.preferredTransform) }
        ?? CGSize(width: 1920, height: 1080)
    sz = CGSize(width: abs(sz.width), height: abs(sz.height))
    let short = min(sz.width, sz.height)
    if short > 1080 {
        sz = CGSize(width: sz.width * 1080 / short, height: sz.height * 1080 / short)
    }
    func even(_ v: CGFloat) -> CGFloat { CGFloat(Int(v) / 2 * 2) }
    return CGSize(width: even(sz.width), height: even(sz.height))
}
