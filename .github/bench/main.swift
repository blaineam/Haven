import AVFoundation
import CoreImage
let a = CommandLine.arguments
let t0 = Date()
let ok: Bool
#if OLD
ok = await VideoEncoder.encode(URL(fileURLWithPath: a[1]), to: URL(fileURLWithPath: a[2]))
#else
ok = await VideoEncoder.encode(URL(fileURLWithPath: a[1]), to: URL(fileURLWithPath: a[2])) != nil
#endif
print(String(format: "%@ ok=%@ %.1fs", a[2], "\(ok)", Date().timeIntervalSince(t0)))
