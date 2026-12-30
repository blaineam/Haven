import AVFoundation
import VideoToolbox
setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
let t0 = Date()
if args[1] == "caps" {
    var made: VTCompressionSession?
    VTCompressionSessionCreate(allocator: nil, width: 1080, height: 1920, codecType: args.count > 2 ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264, encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &made)
    var d: CFDictionary?; VTSessionCopySupportedPropertyDictionary(made!, supportedPropertyDictionaryOut: &d)
    let keys = ((d as? [String: Any]) ?? [:]).keys.sorted()
    say("supported: " + keys.joined(separator: " "))
    exit(0)
}
if args[1] == "cut" {      // lab cut in out.mov seconds: that much from the middle, copied without compressing again
    let a = AVURLAsset(url: URL(fileURLWithPath: args[2])), sec = try await a.load(.duration).seconds, want = min(sec, Double(args[4])!)
    guard let x = AVAssetExportSession(asset: a, presetName: AVAssetExportPresetPassthrough) else { say("FAILED cut"); exit(3) }
    x.outputURL = URL(fileURLWithPath: args[3]); x.outputFileType = .mov
    x.timeRange = CMTimeRange(start: CMTime(seconds: (sec - want) / 2, preferredTimescale: 600), duration: CMTime(seconds: want, preferredTimescale: 600))
    try? FileManager.default.removeItem(at: x.outputURL!)
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in x.exportAsynchronously { c.resume() } }
    if x.status != .completed { say("FAILED cut \(String(describing: x.error))"); exit(3) }
    exit(0)
}
if args[1] == "about" || args[1] == "middle" {
    let a = AVURLAsset(url: URL(fileURLWithPath: args[2])), t = try await a.loadTracks(withMediaType: .video).first!
    let sec = try await a.load(.duration).seconds, n = try await t.load(.naturalSize), fps = try await t.load(.nominalFrameRate), (mb, kbps) = await rate(URL(fileURLWithPath: args[2]))
    if args[1] == "middle" { say(String(format: "%.2f", sec / 2)) }
    else { say(String(format: "  original: %.0fx%.0f, %.0f fps, %.1f s, %.1f MB, %.0f kbps", n.width, n.height, fps, sec, mb, kbps)) }
    exit(0)
}
if args[1] == "score" {      // lab score ref file...
    for f in args.dropFirst(3) {
        let u = URL(fileURLWithPath: f), (mb, kbps) = await rate(u), s = try await score(URL(fileURLWithPath: args[2]), u)
        try? JSONSerialization.data(withJSONObject: ["ssim": s.ssim, "psnr": s.psnr, "block": s.block].filter { $0.value.isFinite }).write(to: URL(fileURLWithPath: f + ".score"))
        say(String(format: "S %@ %6.2f MB %6.0f kbps  ssim %.4f  dark %2.0f%%: block %.2f worst %.2f colour %.2f detail %.2f psnr %.1f",
                   u.lastPathComponent.padding(toLength: 30, withPad: " ", startingAt: 0), mb, kbps, s.ssim, s.dark * 100, s.block, s.worst, s.colour, s.detail, s.psnr))
    }
    exit(0)
}
if args[1] == "page" { try await pageData(args[2], args[3], args.count > 4 ? args[4] : ""); exit(0) }      // lab page list folder [a line for the foot]
if args[1] == "sheet" {      // lab sheet out.jpg ref seconds side label file label file ...
    var files: [(String, URL)] = []
    for i in stride(from: 6, to: args.count - 1, by: 2) { files.append((args[i], URL(fileURLWithPath: args[i + 1]))) }
    try await sheet(URL(fileURLWithPath: args[2]), ref: URL(fileURLWithPath: args[3]), at: Double(args[4])!, side: Int(args[5])!, files)
    exit(0)
}
let src = URL(fileURLWithPath: args[2]), dst = URL(fileURLWithPath: args[3])
try? FileManager.default.removeItem(at: dst)
var o = Opt(); for a in args.dropFirst(4) { let k = a.split(separator: "=", maxSplits: 1); o.d[String(k[0])] = k.count > 1 ? String(k[1]) : "1" }
switch args[1] {
case "ref": try await throughWriter(src, dst, o, prores: true)
case "app": if await VideoEncoder.encode(src, to: dst, progress: { d, p in if d >= 1 { print("  whole clip, pass \(p) done") } }) == nil { say("FAILED app"); exit(3) }
case "w": try await throughWriter(src, dst, o)
default: try await throughVT(src, dst, o)
}
let bytes = (try? FileManager.default.attributesOfItem(atPath: dst.path)[.size] as? Int) ?? 0
say(String(format: "done %.1fs %d bytes", Date().timeIntervalSince(t0), bytes))
exit(0)
