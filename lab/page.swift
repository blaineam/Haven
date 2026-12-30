import AppKit
import AVFoundation

/// data.js for the page, from a list with tabs between: "clip NAME" and "video KEY LABEL MOST FILE", files under `folder`.
func pageData(_ list: String, _ folder: String, _ more: String) async throws {
    var clips: [[String: Any]] = []
    for line in try String(contentsOfFile: list, encoding: .utf8).split(separator: "\n") {
        let p = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        if p[0] == "clip" { clips.append(["name": p[1], "videos": [[String: Any]]()]); continue }
        guard p.count == 5, !clips.isEmpty else { continue }
        let u = URL(fileURLWithPath: folder + "/" + p[4]), a = AVURLAsset(url: u)
        guard let t = try? await a.loadTracks(withMediaType: .video).first, let bytes = try FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int else { continue }
        let sec = try await a.load(.duration).seconds, (n, turn) = try await t.load(.naturalSize, .preferredTransform), r = CGRect(origin: .zero, size: n).applying(turn)
        var v: [String: Any] = ["key": p[1], "label": p[2], "file": p[4], "bytes": bytes, "seconds": sec, "width": Int(abs(r.width).rounded()), "height": Int(abs(r.height).rounded()), "fps": Double(try await t.load(.nominalFrameRate))]
        if let m = Double(p[3]) { v["most"] = m }
        if let s = try? Data(contentsOf: URL(fileURLWithPath: u.path + ".score")), let o = try? JSONSerialization.jsonObject(with: s) { v["score"] = o }
        var i = clips.count - 1; i = max(0, i)
        clips[i]["videos"] = (clips[i]["videos"] as! [[String: Any]]) + [v]
        if p[1] == "old" {
            let jpg = u.path + ".jpg", g = AVAssetImageGenerator(asset: a); g.maximumSize = CGSize(width: 160, height: 160); g.appliesPreferredTrackTransform = true
            if !FileManager.default.fileExists(atPath: jpg), let c = try? await g.image(at: CMTime(seconds: sec / 2, preferredTimescale: 600)).image {
                try? NSBitmapImageRep(cgImage: c).representation(using: .jpeg, properties: [.compressionFactor: 0.8])?.write(to: URL(fileURLWithPath: jpg))
            }
            if FileManager.default.fileExists(atPath: jpg) { clips[i]["thumb"] = p[4] + ".jpg" }
        }
    }
    let day = DateFormatter(); day.dateStyle = .long
    let all: [String: Any] = ["clips": clips, "made": day.string(from: Date()), "seconds": 20, "more": more]
    let js = "window.DATA = ".data(using: .utf8)! + (try JSONSerialization.data(withJSONObject: all, options: [.prettyPrinted, .sortedKeys])) + ";\n".data(using: .utf8)!
    try js.write(to: URL(fileURLWithPath: folder + "/data.js"), options: .atomic)
}
