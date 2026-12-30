import AVFoundation
import CoreImage
// preset in out PRESET [app]: the system export as Haven asks for it ("app": upright by a composition, as for a clip filmed upright)
let a = CommandLine.arguments, asset = AVURLAsset(url: URL(fileURLWithPath: a[1])), e = AVAssetExportSession(asset: asset, presetName: a[3])!
let dst = URL(fileURLWithPath: a[2]); try? FileManager.default.removeItem(at: dst)
e.outputURL = dst; e.outputFileType = a[2].hasSuffix("mov") ? .mov : .mp4
if a.count > 4 {
    let c = AVMutableVideoComposition(asset: asset) { r in let s = 1080 / r.sourceImage.extent.width; r.finish(with: r.sourceImage.transformed(by: CGAffineTransform(scaleX: s, y: s)), context: nil) }
    c.renderSize = CGSize(width: 1080, height: 1920); if a[4] == "30" { c.frameDuration = CMTime(value: 1, timescale: 30) }; e.videoComposition = c
}
await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in e.exportAsynchronously { c.resume() } }
let o = AVURLAsset(url: dst); if let t = try? await o.loadTracks(withMediaType: .video).first {
    let s = try await o.load(.duration).seconds, n = try await t.load(.naturalSize), f = try await t.load(.nominalFrameRate), d = try await t.load(.formatDescriptions).first!
    let b = (try FileManager.default.attributesOfItem(atPath: dst.path)[.size] as! Int), c = CMFormatDescriptionGetMediaSubType(d)
    print(String(format: "E %@ %@ %@: %.0fx%.0f %.0f fps %@ %.1f Mbps", (a[1] as NSString).lastPathComponent, a[3], a.count > 4 ? a[4] : "", n.width, n.height, f, c == kCMVideoCodecType_H264 ? "avc1" : "hevc", Double(b) * 8 / s / 1e6))
} else { print("E", a[1], a[3], "failed", e.error as Any) }
