import AVFoundation
import VideoToolbox
import CoreImage

// lab ref  in out.mov            the app's own picture (scaled, SDR), before any lossy encoder: ProRes
// lab app  in out.mp4            the app's encoder as it is
// lab w|vt in out.mp4 k=v ...    one encode with other settings: through AVAssetWriter, or straight through VideoToolbox
// lab caps [hevc]                what this machine's encoder offers
func say(_ s: String) { print(s) }

struct Opt {
    var d: [String: String] = [:]
    func num(_ k: String) -> Double? { d[k].flatMap(Double.init) }
    func has(_ k: String) -> Bool { d[k] != nil }
}

func source(_ url: URL, dim: Double, maxFPS: Int = 30) async throws -> (AVAssetReader, AVAssetReaderVideoCompositionOutput, Int, Int, Double, Double) {
    let asset = AVURLAsset(url: url)
    let t = try await asset.loadTracks(withMediaType: .video).first!
    let natural = try await t.load(.naturalSize), xf = try await t.load(.preferredTransform)
    let picture = try await t.load(.timeRange), nominal = try await t.load(.nominalFrameRate), whole = try await asset.load(.duration)
    let shown = CGRect(origin: .zero, size: natural).applying(xf)
    let dw = abs(shown.width), dh = abs(shown.height), fit = min(1, dim / max(dw, dh))
    func even(_ v: CGFloat) -> CGFloat { let n = (v * fit).rounded(.down); return n - n.truncatingRemainder(dividingBy: 2) }
    let w = even(dw), h = even(dh)
    let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: t)
    layer.setTransform(xf.concatenating(CGAffineTransform(translationX: -shown.minX, y: -shown.minY)).concatenating(CGAffineTransform(scaleX: w / dw, y: h / dh)), at: .zero)
    let ins = AVMutableVideoCompositionInstruction()
    ins.timeRange = CMTimeRange(start: .zero, duration: CMTimeMaximum(whole, picture.end)); ins.layerInstructions = [layer]
    let comp = AVMutableVideoComposition()
    comp.instructions = [ins]; comp.renderSize = CGSize(width: w, height: h); comp.frameDuration = CMTime(value: 1, timescale: CMTimeScale(maxFPS))
    if nominal <= Float(maxFPS) * 1.1 { comp.sourceTrackIDForFrameTiming = t.trackID }
    comp.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2; comp.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2; comp.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
    let out = AVAssetReaderVideoCompositionOutput(videoTracks: [t], videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
    out.videoComposition = comp; out.alwaysCopiesSampleData = false
    let r = try AVAssetReader(asset: asset); r.add(out)
    return (r, out, Int(w), Int(h), picture.end.seconds, min(Double(nominal), Double(maxFPS)))
}
let bt709: [String: Any] = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]

/// The settings both roads understand. DataRateLimits: lim = times the bitrate, win = in so many seconds; cap = an absolute rate.
func vtProps(_ o: Opt, fps: Double) -> [String: Any] {
    var p: [String: Any] = [:]
    if let b = o.num("br") { p[kVTCompressionPropertyKey_AverageBitRate as String] = Int(b * 1000) }
    let win = o.num("win") ?? 3
    if let l = o.num("lim"), let b = o.num("br") { p[kVTCompressionPropertyKey_DataRateLimits as String] = [Int(b * 125 * l * win), win] as [Any] }
    if let c = o.num("cap") { p[kVTCompressionPropertyKey_DataRateLimits as String] = [Int(c * 125 * win), win] as [Any] }
    if let q = o.num("q") { p[kVTCompressionPropertyKey_Quality as String] = q }
    if let q = o.num("maxqp") { p[kVTCompressionPropertyKey_MaxAllowedFrameQP as String] = Int(q) }
    if let q = o.num("minqp") { p[kVTCompressionPropertyKey_MinAllowedFrameQP as String] = Int(q) }
    p[kVTCompressionPropertyKey_MaxKeyFrameInterval as String] = Int(o.num("key") ?? (o.num("fps") ?? 30) * 2)
    p[kVTCompressionPropertyKey_AllowFrameReordering as String] = (o.num("b") ?? 1) != 0
    p[kVTCompressionPropertyKey_ProfileLevel as String] = o.has("hevc") ? kVTProfileLevel_HEVC_Main_AutoLevel as String : kVTProfileLevel_H264_High_AutoLevel as String
    p[kVTCompressionPropertyKey_ExpectedFrameRate as String] = Int(fps.rounded())
    if let a = o.num("aq") { p["SpatialAdaptiveQPLevel"] = Int(a) }
    if let v = o.num("vbr") { p["VariableBitRate"] = Int(v * 1000) }
    if let v = o.num("vbvmax") { p["VBVMaxBitRate"] = Int(v * 1000) }
    if let v = o.num("vbvsec") { p["VBVBufferDuration"] = v }
    if let v = o.num("la") { p["SuggestedLookAheadFrameCount"] = Int(v) }
    return p
}

final class Box<T>: @unchecked Sendable { var v: T; init(_ v: T) { self.v = v } }

func throughWriter(_ src: URL, _ dst: URL, _ o: Opt, prores: Bool = false) async throws {
    let (reader, out, w, h, _, fps) = try await source(src, dim: o.num("dim") ?? 1920, maxFPS: Int(o.num("fps") ?? 30))
    let writer = try AVAssetWriter(outputURL: dst, fileType: prores ? .mov : .mp4)
    let codec: AVVideoCodecType = prores ? .proRes422HQ : (o.has("hevc") ? .hevc : .h264)
    var s: [String: Any] = [AVVideoCodecKey: codec, AVVideoWidthKey: w, AVVideoHeightKey: h, AVVideoColorPropertiesKey: bt709]
    if !prores { s[AVVideoCompressionPropertiesKey] = vtProps(o, fps: fps) }
    let i = AVAssetWriterInput(mediaType: .video, outputSettings: s)
    i.expectsMediaDataInRealTime = false
    if o.has("multi") { i.performsMultiPassEncodingIfSupported = true }
    writer.add(i); writer.shouldOptimizeForNetworkUse = true
    guard reader.startReading(), writer.startWriting() else { say("FAILED start \(String(describing: writer.error))"); exit(3) }
    writer.startSession(atSourceTime: .zero)
    if o.has("multi") { say("  multipass offered: \(i.canPerformMultiplePasses)") }
    let sem = Box(false)
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        i.requestMediaDataWhenReady(on: DispatchQueue(label: "v")) {
            while i.isReadyForMoreMediaData {
                guard !sem.v else { return }
                guard let b = out.copyNextSampleBuffer(), i.append(b) else { sem.v = true; i.markAsFinished(); c.resume(); return }
            }
        }
    }
    await writer.finishWriting()
    if writer.status != .completed { say("FAILED \(String(describing: writer.error))"); exit(3) }
}

func throughVT(_ src: URL, _ dst: URL, _ o: Opt) async throws {
    let (reader, out, w, h, _, fps) = try await source(src, dim: o.num("dim") ?? 1920, maxFPS: Int(o.num("fps") ?? 30))
    var spec: [String: Any] = [:]
    if o.has("sw") { spec[kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String] = false }
    var made: VTCompressionSession?
    VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h), codecType: o.has("hevc") ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                               encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &made)
    guard let s = made else { say("FAILED no session"); exit(3) }
    var p = vtProps(o, fps: fps)
    p[kVTCompressionPropertyKey_ColorPrimaries as String] = kCVImageBufferColorPrimaries_ITU_R_709_2
    p[kVTCompressionPropertyKey_TransferFunction as String] = kCVImageBufferTransferFunction_ITU_R_709_2
    p[kVTCompressionPropertyKey_YCbCrMatrix as String] = kCVImageBufferYCbCrMatrix_ITU_R_709_2
    p[kVTCompressionPropertyKey_RealTime as String] = false
    for (k, v) in p.sorted(by: { $0.key < $1.key }) { let e = VTSessionSetProperty(s, key: k as CFString, value: v as CFTypeRef); if e != 0 { say("  not taken: \(k) (\(e))") } }
    var hw: CFTypeRef?; VTSessionCopyProperty(s, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder, allocator: nil, valueOut: &hw)
    var id: CFTypeRef?; VTSessionCopyProperty(s, key: kVTCompressionPropertyKey_EncoderID, allocator: nil, valueOut: &id)
    say("  hw=\(hw.map { "\($0)" } ?? "?") \(id.map { "\($0)" } ?? "?")")
    guard reader.startReading() else { say("FAILED read"); exit(3) }
    let got = Box<[CMSampleBuffer]>([]), lock = NSLock(), bad = Box<OSStatus>(0)
    while let b = out.copyNextSampleBuffer() {
        guard let px = CMSampleBufferGetImageBuffer(b) else { continue }
        VTCompressionSessionEncodeFrame(s, imageBuffer: px, presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(b), duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { st, _, sb in
            lock.lock(); if let sb { got.v.append(sb) } else { bad.v = st }; lock.unlock()
        }
    }
    VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
    guard let f = got.v.first, let fd = CMSampleBufferGetFormatDescription(f) else { say("FAILED no frames \(bad.v)"); exit(3) }
    let writer = try AVAssetWriter(outputURL: dst, fileType: .mp4)
    let i = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: fd)
    writer.add(i); writer.startWriting(); writer.startSession(atSourceTime: .zero)
    for b in got.v { while !i.isReadyForMoreMediaData { usleep(500) }; i.append(b) }
    i.markAsFinished(); await writer.finishWriting()
    if writer.status != .completed { say("FAILED \(String(describing: writer.error))"); exit(3) }
}

