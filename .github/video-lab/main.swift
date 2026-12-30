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
