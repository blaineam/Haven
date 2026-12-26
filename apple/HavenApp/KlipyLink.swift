import Foundation

/// Klipy GIF links (docs/KLIPY-GIFS.md, contract docs/klipy-gifs.json). PURE: no UI, no network.
///
/// A Klipy GIF travels as ONE plain https link in the text of a message, comment or post. The sender controls that
/// text, so a recipient's device must never be pointed at a host outside the allowlist: `parse` is the only door
/// from message text to a network request, and it is strict. Anything it refuses renders as ordinary text.
enum KlipyLink {
    static let hosts: Set<String> = ["static.klipy.com", "static1.klipy.com", "static2.klipy.com"]
    static let extensions: Set<String> = ["gif", "webp"]
    static let maxLength = 512
    static let dimensionRange = 1...4000
    private static let pathChars = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789/_.-")

    struct Parsed: Equatable {
        /// The https URL to load (no fragment).
        let url: URL
        let width: Int?
        let height: Int?
    }

    /// `text` must be exactly one valid link (surrounding whitespace ignored) and nothing else.
    static func parse(_ text: String) -> Parsed? {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.count <= maxLength, s.hasPrefix("https://"),
              s.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 0x20 && $0.value != 0x7f }) else { return nil }
        // Split the fragment by hand: URLComponents is lenient about things this contract is not.
        let parts = s.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let base = String(parts[0])
        let fragment = parts.count > 1 ? String(parts[1]) : nil
        guard !base.contains("?"), !base.contains("@"), !base.contains("\\") else { return nil }
        let afterScheme = base.dropFirst("https://".count)
        guard let slash = afterScheme.firstIndex(of: "/") else { return nil }
        let host = String(afterScheme[afterScheme.startIndex..<slash])
        let path = String(afterScheme[slash...])
        guard hosts.contains(host) else { return nil }               // exact match: no port, userinfo or suffix tricks
        guard path.count > 1, path.allSatisfy({ pathChars.contains($0) }), !path.contains("..") else { return nil }
        guard let dot = path.lastIndex(of: "."),
              extensions.contains(String(path[path.index(after: dot)...]).lowercased()) else { return nil }
        guard let url = URL(string: base), url.host == host, url.scheme == "https" else { return nil }
        var w: Int?, h: Int?
        if let fragment {
            let kv = fragment.split(separator: "&", omittingEmptySubsequences: false).map { $0.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false) }
            guard kv.count == 2, kv.allSatisfy({ $0.count == 2 }),
                  kv[0][0] == "w", kv[1][0] == "h",
                  let pw = Int(kv[0][1]), let ph = Int(kv[1][1]),
                  dimensionRange.contains(pw), dimensionRange.contains(ph) else { return nil }
            w = pw; h = ph
        }
        return Parsed(url: url, width: w, height: h)
    }

    static func parse(_ url: URL) -> Parsed? { parse(url.absoluteString) }

    /// A Klipy file's address with its size as one link; nil when it does not satisfy the link rules.
    static func message(url: String, width: Int?, height: Int?) -> String? {
        var s = url
        if let width, let height, dimensionRange.contains(width), dimensionRange.contains(height) { s += "#w=\(width)&h=\(height)" }
        return parse(s) == nil ? nil : s
    }
}

/// One search result, reduced to what Haven uses.
struct KlipyItem: Identifiable, Equatable {
    let id: String          // the slug (the numeric id can exceed 2^53 and is never used)
    let title: String
    let thumb: URL          // small, for the grid
    let sources: [KlipyLink.Parsed]   // the files to attach from, best first; never empty

    enum AttachFailure: Error, Equatable { case notLoaded, tooLarge }

    /// The picked GIF as an attachment: the first file that loads and fits, best size first. Each is asked for once, and
    /// `attach` (which stores it like any picked GIF) is the only place its bytes go. A pick that cannot be attached is
    /// an error to tell the person about; it is never sent as a link instead.
    func attached(isolation: isolated (any Actor)? = #isolation, load: (KlipyLink.Parsed) async throws -> Data,
                  attach: (Data) async -> Result<String, AttachFailure>) async throws -> String {
        var failure = AttachFailure.notLoaded
        for source in sources {
            try Task.checkCancellation()
            guard let data = try? await load(source) else { continue }
            try Task.checkCancellation()
            switch await attach(data) {
            case .success(let ref): return ref
            case .failure(let f): if f == .tooLarge { failure = f }
            }
        }
        try Task.checkCancellation()
        throw failure
    }
}

/// The documented search/trending response: {"result":true,"data":{"data":[ITEM],"current_page":1,"has_next":true}}.
enum KlipyResponse {
    struct Page: Equatable { let items: [KlipyItem]; let hasNext: Bool }

    static func parse(_ data: Data) -> Page? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["result"] as? Bool) == true,
              let outer = root["data"] as? [String: Any],
              let list = outer["data"] as? [[String: Any]] else { return nil }
        let items = list.compactMap(item)
        return Page(items: items, hasNext: (outer["has_next"] as? Bool) ?? false)
    }

    private static func file(_ file: [String: Any], size: String, format: String) -> (url: String, w: Int?, h: Int?)? {
        guard let s = file[size] as? [String: Any], let f = s[format] as? [String: Any], let u = f["url"] as? String else { return nil }
        return (u, (f["width"] as? NSNumber)?.intValue, (f["height"] as? NSNumber)?.intValue)
    }

    private static func item(_ d: [String: Any]) -> KlipyItem? {
        guard let slug = d["slug"] as? String, !slug.isEmpty, let f = d["file"] as? [String: Any] else { return nil }
        // md gif, then md webp, then sm gif, then sm webp: those that are valid Klipy links.
        let sources = [("md", "gif"), ("md", "webp"), ("sm", "gif"), ("sm", "webp")].compactMap { size, format in
            file(f, size: size, format: format).flatMap { KlipyLink.message(url: $0.url, width: $0.w, height: $0.h) }.flatMap(KlipyLink.parse)
        }
        guard let first = sources.first else { return nil }
        let thumb = file(f, size: "xs", format: "gif").flatMap { KlipyLink.message(url: $0.url, width: nil, height: nil) }.flatMap(KlipyLink.parse)
        return KlipyItem(id: slug, title: (d["title"] as? String) ?? "", thumb: (thumb ?? first).url, sources: sources)
    }
}
