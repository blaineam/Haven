import Foundation

/// The shape every media ref must have before any code turns it into a file name or a relay key.
///
/// Refs arrive inside signed posts, push payloads and relay listings — i.e. from other people — so a
/// ref is untrusted input until it passes this check. The rule matches the core's
/// `media_ref_is_safe` (and Android/desktop): one of the kind prefixes `img_`, `vid_`, `aud_`,
/// `file_`, `i:`, `v:`, `a:`, followed by 1–128 characters of `[0-9A-Za-z_-]` (or a bare lowercase
/// 64-hex digest, the older kindless scheme). No dots, no
/// slashes, nothing else, so a ref can never name a path outside the directory it is stored in.
/// Swift-side (no FFI) because `MediaStore.fileURL` runs per media item while the feed renders.
enum MediaRef {
    static let prefixes = ["img_", "vid_", "aud_", "file_", "i:", "v:", "a:"]
    static let maxIdLength = 128

    static func isSafe(_ ref: String) -> Bool {
        // A kindless lowercase sha-256 digest: the pre-parity desktop/Android scheme, still in old posts.
        if ref.utf8.count == 64, ref.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }) {
            return true
        }
        guard let p = prefixes.first(where: { ref.hasPrefix($0) }) else { return false }
        let id = ref.utf8.dropFirst(p.utf8.count)
        guard !id.isEmpty, id.count <= maxIdLength else { return false }
        return id.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F || b == 0x2D
        }
    }

    /// `dir/name`, but only when the standardized result is still directly inside `dir` — the
    /// belt to `isSafe`'s braces wherever a file name is built from a ref.
    static func contained(in dir: URL, _ name: String) -> URL? {
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return nil }
        let base = dir.standardizedFileURL
        let url = base.appendingPathComponent(name).standardizedFileURL
        guard url.deletingLastPathComponent().path == base.path else { return nil }
        return url
    }
}
