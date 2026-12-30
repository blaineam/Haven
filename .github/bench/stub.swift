import AppKit
typealias PlatformImage = NSImage
extension NSImage { convenience init(cgImage: CGImage) { self.init(cgImage: cgImage, size: .zero) } }
@MainActor final class MediaProcessing { static let shared = MediaProcessing(); var last = 1; func report(_ v: Double?, pass: Int = 1) { if pass != last { last = pass; print("  pass \(pass)") } } }
