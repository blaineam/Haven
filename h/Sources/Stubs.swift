import SwiftUI
import UIKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

typealias PlatformImage = UIImage
extension Image { init(platformImage: UIImage) { self.init(uiImage: platformImage) } }
enum HavenTheme { static let pink = Color.pink }
enum MediaKind { case image; init?(ref: String) { self = .image } }
@MainActor final class MediaArrivals: ObservableObject { static let shared = MediaArrivals(); @Published var generation: UInt64 = 0 }
@MainActor final class MediaStore {
    static let shared = MediaStore()
    var files: [String: URL] = [:]
    func has(_ r: String) -> Bool { files[r] != nil }
    func hasLocalFile(_ r: String) -> Bool { files[r] != nil }
    func storagePath(for r: String) -> URL? { files[r] }
    func add(_ d: Data) -> String {
        let ref = "img_" + SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
        let u = FileManager.default.temporaryDirectory.appendingPathComponent(ref + ".jpg")
        try! d.write(to: u); files[ref] = u; return ref
    }
}
@MainActor final class FeedStore {
    static let shared = FeedStore()
    struct EmojiAddError: Error { let message: String }
    func requestMedia(_ r: String, circleId: String?) {}
    func addCustomEmoji(circleId: String, name: String, prepared: EmojiImagePrep.Prepared) async -> Result<Void, EmojiAddError> { .success(()) }
}
@MainActor final class RelayEmojiPacks: ObservableObject {
    static let shared = RelayEmojiPacks()
    func ensureImage(_ e: EmojiSetEntry) {}
    func localPath(for e: EmojiSetEntry) -> String? { nil }
}
enum LinkConstraint { case normal, low }
@MainActor final class LowDataMonitor: ObservableObject { static let shared = LowDataMonitor(); @Published var effective: LinkConstraint = .normal }

/// A GIF whose frames are flat, strongly different colours with a moving bar.
func makeGIF(frames: Int, size: Int, delay: Double = 0.1) -> Data {
    let out = NSMutableData()
    let dest = CGImageDestinationCreateWithData(out, UTType.gif.identifier as CFString, frames, nil)!
    CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
    for i in 0..<frames {
        let r = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }())
        let img = r.image { c in
            UIColor(hue: CGFloat(i) / CGFloat(frames), saturation: 1, brightness: 1, alpha: 1).setFill(); c.fill(CGRect(x: 0, y: 0, width: size, height: size))
            UIColor.white.setFill(); c.fill(CGRect(x: i * size / frames, y: 0, width: size / 6, height: size))
        }
        CGImageDestinationAddImage(dest, img.cgImage!, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary)
    }
    CGImageDestinationFinalize(dest); return out as Data
}
