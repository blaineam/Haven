import Foundation

/// The arithmetic of playing a video from its beginning while the rest is on its way. Pure, so it is tested without the app.
enum VideoFront {
    /// Smaller videos travel as one file, not in 8 MB windows, and are here before they would have been worth starting early.
    static let longEnough = 7_500_000

    /// The byte counts of a chunked file's windows, from its manifest. They come from the relay, so they are only used to
    /// find our way in the file: what is decrypted is checked against the signed post.
    static func sizes(manifest body: Data) -> [Int]? {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let n = obj["chunks"] as? Int, let sizes = obj["sizes"] as? [Int], sizes.count == n, n > 0, n < 100_000,
              sizes.allSatisfy({ $0 > 0 && $0 <= 256 * 1024 * 1024 }) else { return nil }
        return sizes
    }

    /// What to keep of a partly downloaded file of which `whole` windows are said to be complete: the windows, and the
    /// bytes they take. Bytes after them belong to a window that did not finish. Fewer bytes than that: start over.
    static func resume(sizes: [Int], whole: Int, fileBytes: Int) -> (windows: Int, bytes: Int) {
        let need = sizes.prefix(max(0, whole)).reduce(0, +)
        return fileBytes >= need ? (min(max(0, whole), sizes.count), need) : (0, 0)
    }

    /// Whether playback can begin before the end is here: the file's index (`moov`) has to stand before the picture and
    /// sound (`mdat`). Haven writes every video that way; a camera file or one from elsewhere may not be.
    static func startsWithIndex(_ head: Data) -> Bool {
        let b = [UInt8](head.prefix(1 << 20))
        var at = 0
        while at + 8 <= b.count {
            var size = b[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
            let name = String(decoding: b[at + 4..<at + 8], as: UTF8.self)
            if name == "moov" { return true }
            if name == "mdat" || (at == 0 && name != "ftyp") { return false }
            if size == 1 {   // a 64-bit size follows
                guard at + 16 <= b.count, b[at + 8] == 0, b[at + 9] == 0 else { return false }
                size = b[at + 8..<at + 16].reduce(0) { $0 << 8 | Int($1) }
            }
            guard size >= 8 else { return false }
            at += size
        }
        return false
    }

    /// The player picks its reader by this.
    static func contentType(_ head: Data) -> String {
        let b = [UInt8](head.prefix(12))
        return b.count == 12 && Array(b[8..<12]) == Array("qt  ".utf8) ? "com.apple.quicktime-movie" : "public.mpeg-4"
    }

    /// The part of `[from, from + length)` that can be handed over now, at most `most` bytes. nil: nothing yet.
    static func ready(from: Int64, length: Int64, have: Int64, most: Int64 = 1 << 20) -> Range<Int64>? {
        let end = min(from + min(length, most), have)
        return end > from ? from..<end : nil
    }
}
