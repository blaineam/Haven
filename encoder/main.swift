import AVFoundation
// new in.mov out.mp4 [high]
let a = CommandLine.arguments, began = Date()
let done = await VideoEncoder.encode(URL(fileURLWithPath: a[1]), to: URL(fileURLWithPath: a[2]), look: a.dropFirst(3).first == "high" ? .high : .standard,
                                     progress: { d, p in if d >= 1 { print("whole clip, pass \(p)") } })
print(String(format: "%@ %.1fs", done == nil ? "FAILED" : "done", Date().timeIntervalSince(began)))
exit(done == nil ? 3 : 0)
