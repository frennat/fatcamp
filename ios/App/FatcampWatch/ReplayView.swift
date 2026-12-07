import SwiftUI
import UIKit
import ImageIO
import WatchKit

/// The movement's replay on the wrist: the same Blender GIF the phone plays
/// (media/moves/<key>.gif). The watch target bundles the iOS public copy of
/// those GIFs as a folder reference (`moves/`), and MoveGifs.json, generated
/// from the phone's MOVE_GIF by scripts/build-watch-gifs.mjs, maps a catalogue
/// id to its replay. Several ids share one replay.
enum Replays {
    private static let map: [String: String] = {
        guard let url = Bundle.main.url(forResource: "MoveGifs", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let m = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return m
    }()

    /// The bundled GIF for a catalogue id, or nil (custom movements, warm-ups,
    /// anything the catalogue has no replay for yet).
    static func url(for mid: String?) -> URL? {
        guard let mid, !mid.isEmpty, let key = map[mid] else { return nil }
        return Bundle.main.url(forResource: key, withExtension: "gif", subdirectory: "moves")
    }

    static func has(_ mid: String?) -> Bool { url(for: mid) != nil }
}

/// Decoded frames and how long each one shows. Decoding is downsampled to the
/// watch's size: the source GIFs are 320 px, more than any wrist needs.
final class ReplayFrames {
    let frames: [UIImage]
    let delays: [Double]
    let total: Double

    init?(url: URL, maxPixel: CGFloat) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let n = CGImageSourceGetCount(src)
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        var fs: [UIImage] = [], ds: [Double] = []
        for i in 0..<n {
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, i, opts as CFDictionary) else { continue }
            fs.append(UIImage(cgImage: cg))
            ds.append(ReplayFrames.delay(src, i))
        }
        guard !fs.isEmpty else { return nil }
        frames = fs; delays = ds; total = ds.reduce(0, +)
    }

    private static func delay(_ src: CGImageSource, _ i: Int) -> Double {
        let p = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any]
        let g = p?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let d = (g?[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? (g?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
        return d < 0.02 ? 0.1 : d     // browsers treat a near-zero delay as 100 ms; so do we
    }

    /// The frame showing at time `t`, looping.
    func frame(at t: Double) -> UIImage {
        guard total > 0 else { return frames[0] }
        var r = t.truncatingRemainder(dividingBy: total)
        for (i, d) in delays.enumerated() {
            if r < d { return frames[i] }
            r -= d
        }
        return frames[frames.count - 1]
    }
}

/// Plays a replay on loop, with the GIF's own timing.
struct ReplayPlayer: View {
    let mid: String
    @State private var frames: ReplayFrames?
    @State private var failed = false

    var body: some View {
        Group {
            if let f = frames {
                TimelineView(.animation(minimumInterval: 1.0 / 20.0)) { ctx in
                    Image(uiImage: f.frame(at: ctx.date.timeIntervalSinceReferenceDate))
                        .resizable().scaledToFit()
                }
            } else if failed {
                Image(systemName: "figure.strengthtraining.traditional")
                    .font(.largeTitle).foregroundStyle(Color.fcDim)
            } else {
                ProgressView()
            }
        }
        .task(id: mid) {
            guard let url = Replays.url(for: mid) else { failed = true; return }
            let px = WKScreenSide.pixels
            let f = await Task.detached(priority: .userInitiated) { ReplayFrames(url: url, maxPixel: px) }.value
            if let f { frames = f } else { failed = true }
        }
    }
}

/// The full-screen replay, opened from the small mark on the movement screen.
/// Tap anywhere to close.
struct ReplaySheet: View {
    let name: String
    let mid: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 4) {
            ReplayPlayer(mid: mid)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            Text(name).fcHeading(13).multilineTextAlignment(.center).lineLimit(2)
        }
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
        .onTapGesture { dismiss() }
        .accessibilityLabel("\(name) replay. Tap to close.")
    }
}

/// The screen's width in pixels: the most a replay ever needs to decode to.
enum WKScreenSide {
    static var pixels: CGFloat {
        let b = WKInterfaceDevice.current().screenBounds
        return max(b.width, b.height) * WKInterfaceDevice.current().screenScale
    }
}
