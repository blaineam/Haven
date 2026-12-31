import AppKit
import AVFoundation
import VideoToolbox

/// How close a file comes to the picture the encoder was given, with nothing to install. SSIM for the whole picture, and
/// for its dark parts, brightened the way a phone screen shows them: `block` extra steps on the 8-pixel grid (0 = none),
/// `colour` mean colour error (0-255), `detail` fine detail left (1 = all), `psnr`.
struct Picture { var w = 0, h = 0; var y: [UInt8] = [], c: [UInt8] = [] }

final class Frames {
    let reader: AVAssetReader, out: AVAssetReaderTrackOutput
    var pool: CVPixelBuffer?, xfer: VTPixelTransferSession?
    init(_ url: URL) async throws {
        let a = AVURLAsset(url: url), t = try await a.loadTracks(withMediaType: .video).first!
        reader = try AVAssetReader(asset: a)
        out = AVAssetReaderTrackOutput(track: t, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        out.alwaysCopiesSampleData = false
        reader.add(out); reader.startReading()
    }
    /// Next frame with its time, as it is.
    func next() -> (Double, CVPixelBuffer)? {
        while let b = out.copyNextSampleBuffer() { if let p = CMSampleBufferGetImageBuffer(b) { return (CMSampleBufferGetPresentationTimeStamp(b).seconds, p) } }
        return nil
    }
    func sized(_ p: CVPixelBuffer, _ w: Int, _ h: Int) -> CVPixelBuffer {
        if CVPixelBufferGetWidth(p) == w, CVPixelBufferGetHeight(p) == h { return p }
        if xfer == nil {
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &xfer)
            VTSessionSetProperty(xfer!, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
            CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &pool)
        }
        VTPixelTransferSessionTransferImage(xfer!, from: p, to: pool!)
        return pool!
    }
}
func pixels(_ p: CVPixelBuffer) -> Picture {
    CVPixelBufferLockBaseAddress(p, .readOnly); defer { CVPixelBufferUnlockBaseAddress(p, .readOnly) }
    func plane(_ i: Int, _ bytes: Int, _ rows: Int) -> [UInt8] {
        var o = [UInt8](repeating: 0, count: bytes * rows); let s = CVPixelBufferGetBytesPerRowOfPlane(p, i), b = CVPixelBufferGetBaseAddressOfPlane(p, i)!
        o.withUnsafeMutableBytes { d in for r in 0..<rows { memcpy(d.baseAddress! + r * bytes, b + r * s, bytes) } }
        return o
    }
    let w = CVPixelBufferGetWidth(p), h = CVPixelBufferGetHeight(p)
    return Picture(w: w, h: h, y: plane(0, w, h), c: plane(1, w / 2 * 2, h / 2))
}
let lifted: [Float] = (0..<256).map { 255 * pow(Float(min(219, max(0, $0 - 16))) / 219, 0.6) }

/// Mean over a square of (2r+1), edges repeated by shrinking the square.
func box(_ v: [Float], _ w: Int, _ h: Int, _ r: Int) -> [Float] {
    var s = [Double](repeating: 0, count: (w + 1) * (h + 1)), o = [Float](repeating: 0, count: w * h)
    for y in 0..<h { var run = 0.0; for x in 0..<w { run += Double(v[y * w + x]); s[(y + 1) * (w + 1) + x + 1] = s[y * (w + 1) + x + 1] + run } }
    for y in 0..<h { let a = max(0, y - r), b = min(h, y + r + 1)
        for x in 0..<w { let c = max(0, x - r), d = min(w, x + r + 1)
            o[y * w + x] = Float((s[b * (w + 1) + d] - s[a * (w + 1) + d] - s[b * (w + 1) + c] + s[a * (w + 1) + c]) / Double((b - a) * (d - c))) } }
    return o
}
func grid(_ l: [Float], _ m: [Bool], _ w: Int, _ h: Int) -> Double {
    var on = 0.0, off = 0.0, n = 0, k = 0
    for y in 1..<h { for x in 1..<w where m[y * w + x] {
        let i = y * w + x, a = Double(abs(l[i] - l[i - 1])), b = Double(abs(l[i] - l[i - w]))
        if x % 8 == 0 { on += a; n += 1 } else { off += a; k += 1 }
        if y % 8 == 0 { on += b; n += 1 } else { off += b; k += 1 }
    } }
    return n > 0 && k > 0 ? (on / Double(n)) / max(off / Double(k), 0.05) : 1
}
func ssim(_ a: [UInt8], _ b: [UInt8], _ w: Int, _ h: Int) -> Double {
    var sum = 0.0, n = 0
    for y in stride(from: 0, to: h - 8, by: 4) { for x in stride(from: 0, to: w - 8, by: 4) {
        var sa = 0, sb = 0, aa = 0, bb = 0, ab = 0
        for j in 0..<8 { for i in 0..<8 { let p = Int(a[(y + j) * w + x + i]), q = Int(b[(y + j) * w + x + i]); sa += p; sb += q; aa += p * p; bb += q * q; ab += p * q } }
        let ma = Double(sa) / 64, mb = Double(sb) / 64, va = Double(aa) / 64 - ma * ma, vb = Double(bb) / 64 - mb * mb, c = Double(ab) / 64 - ma * mb
        sum += (2 * ma * mb + 6.5025) * (2 * c + 58.5225) / ((ma * ma + mb * mb + 6.5025) * (va + vb + 58.5225)); n += 1
    } }
    return sum / Double(max(1, n))
}
struct Score { var ssim = 0.0, block = 0.0, worst = 0.0, colour = 0.0, detail = 0.0, psnr = 0.0, dark = 0.0 }

func score(_ ref: URL, _ file: URL, every: Int = 12) async throws -> Score {
    let r = try await Frames(ref), d = try await Frames(file)
    var s = Score(), n = 0.0, dn = 0.0, i = 0, now = d.next()
    while let (t, rp) = r.next() {
        defer { i += 1 }
        guard i % every == 0 else { continue }
        while let (at, _) = now, at < t - 0.004 { now = d.next() }       // the frame shown at that time
        guard let (_, dp) = now else { break }
        let a = pixels(rp), w = a.w, h = a.h, b = pixels(d.sized(dp, w, h))
        s.ssim += ssim(a.y, b.y, w, h); n += 1
        let mean = box(a.y.map(Float.init), w, h, 16), dark = mean.map { $0 < 80 }, count = dark.lazy.filter { $0 }.count
        guard count > w * h / 50 else { continue }
        let la = a.y.map { lifted[Int($0)] }, lb = b.y.map { lifted[Int($0)] }, ba = box(la, w, h, 2), bb = box(lb, w, h, 2)
        let g = grid(lb, dark, w, h) - grid(la, dark, w, h)
        var ea = 0.0, eb = 0.0, err = 0.0, col = 0.0, cn = 0
        for k in 0..<(w * h) where dark[k] { let x = Double(la[k] - ba[k]), y = Double(lb[k] - bb[k]), e = Double(la[k] - lb[k]); ea += x * x; eb += y * y; err += e * e }
        for y in 0..<(h / 2) { for x in 0..<(w / 2) where dark[y * 2 * w + x * 2] { let k = y * w + x * 2; col += Double(abs(Int(a.c[k]) - Int(b.c[k])) + abs(Int(a.c[k + 1]) - Int(b.c[k + 1]))); cn += 2 } }
        s.block += g; s.worst = max(s.worst, g); s.colour += col / Double(max(1, cn)); s.detail += (eb / max(ea, 1e-6)).squareRoot()
        s.psnr += 10 * log10(65025 / max(err / Double(count), 1e-3)); s.dark += Double(count) / Double(w * h); dn += 1
    }
    s.ssim /= max(1, n); if dn > 0 { s.block /= dn; s.colour /= dn; s.detail /= dn; s.psnr /= dn; s.dark /= dn }
    return s
}
func rate(_ url: URL) async -> (Double, Double) {
    let sec = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0, b = Double((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0)
    return (b / 1_000_000, sec > 0 ? b * 8 / sec / 1000 : 0)
}

// MARK: pictures side by side

func still(_ url: URL, at: Double, _ w: Int, _ h: Int) async throws -> (CGImage, Picture) {
    let f = try await Frames(url); var last: CVPixelBuffer?
    while let (t, p) = f.next() { last = p; if t >= at - 0.004 { break } }
    let p = f.sized(last!, w, h); var cg: CGImage?
    VTCreateCGImageFromCVPixelBuffer(p, options: nil, imageOut: &cg)
    return (cg!, pixels(p))
}
/// One row: the picture going in and each file, `side` pixels of each at full size around the place the first file gets
/// most wrong, or (side 0) whole frames made smaller.
func sheet(_ dst: URL, ref: URL, at: Double, side: Int, _ files: [(String, URL)]) async throws {
    let r0 = try await Frames(ref); guard let (_, p0) = r0.next() else { return }
    let w = CVPixelBufferGetWidth(p0), h = CVPixelBufferGetHeight(p0)
    var pics: [(String, CGImage, Picture)] = []
    let (rc, rp) = try await still(ref, at: at, w, h); pics.append(("before compressing", rc, rp))
    for (n, u) in files { let (c, p) = try await still(u, at: at, w, h); pics.append((n, c, p)) }
    var part = CGRect(x: 0, y: 0, width: w, height: h)
    if side > 0 {
        let a = rp.y.map { lifted[Int($0)] }, b = pics[1].2.y.map { lifted[Int($0)] }
        let e = box(zip(a, b).map { ($0 - $1) * ($0 - $1) }, w, h, side / 2)
        var best: Float = -1
        for y in stride(from: side / 2, through: h - side / 2, by: 16) { for x in stride(from: side / 2, through: w - side / 2, by: 16) where e[min(y, h - 1) * w + min(x, w - 1)] > best { best = e[min(y, h - 1) * w + min(x, w - 1)]; part = CGRect(x: x - side / 2, y: y - side / 2, width: side, height: side) } }
    }
    let scale = side > 0 ? 1 : 900 / Double(max(w, h)), pw = Int(part.width * scale), ph = Int(part.height * scale), top = 40, gap = 8
    let ctx = CGContext(data: nil, width: pics.count * (pw + gap) - gap, height: ph + top, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    for (i, (n, c, _)) in pics.enumerated() {
        ctx.draw(c.cropping(to: part)!, in: CGRect(x: i * (pw + gap), y: 0, width: pw, height: ph))
        (n as NSString).draw(at: CGPoint(x: i * (pw + gap) + 6, y: ph + 10), withAttributes: [.font: NSFont.systemFont(ofSize: 18, weight: .semibold), .foregroundColor: NSColor.white])
    }
    let d = CGImageDestinationCreateWithURL(dst as CFURL, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(d, ctx.makeImage()!, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary); CGImageDestinationFinalize(d)
}
