import AppKit
import AVFoundation
typealias PlatformImage = NSImage
extension NSImage { convenience init(cgImage: CGImage) { self.init(cgImage: cgImage, size: .zero) } }
@MainActor final class MediaProcessing { static let shared = MediaProcessing(); func report(_ v: Double?, pass: Int = 1) {} }
let a = CommandLine.arguments
let ok = await VideoEncoder.encode(URL(fileURLWithPath: a[1]), to: URL(fileURLWithPath: a[2]))
print("done \(ok)")
exit(0)
