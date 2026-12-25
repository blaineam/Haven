import SwiftUI
import Security
#if DEBUG
import ImageIO
import UniformTypeIdentifiers
#endif

// Klipy GIFs (docs/KLIPY-GIFS.md). Opt-in, tap to load: a Klipy GIF is a plain link in message text, and
// nothing contacts Klipy until the person accepts a one-time consent and then taps. Haven never relays,
// proxies, caches or stores Klipy media (Klipy's integration rules forbid re-hosting): bytes live in memory only.

// MARK: - Consent + settings (this device only)

/// Whether this device has accepted that Klipy sees its IP address and what it searches for and views.
/// A this-device-only Keychain item: never synced, never in a backup, never sent anywhere.
@MainActor
final class KlipyStore: ObservableObject {
    static let shared = KlipyStore()
    @Published private(set) var accepted = false

    /// Klipy app key: build setting `HAVEN_KLIPY_APP_KEY` -> Info.plist `HavenKlipyAppKey`. Empty means no search UI.
    /// Receiving Klipy cards never needs it.
    nonisolated static var appKey: String? {
        #if DEBUG
        if KlipyFixture.isOn { return "ui-test-fixture" }
        #endif
        guard let k = Bundle.main.object(forInfoDictionaryKey: "HavenKlipyAppKey") as? String,
              !k.isEmpty, !k.contains("$("), k.range(of: "^[A-Za-z0-9_-]{8,128}$", options: .regularExpression) != nil else { return nil }
        return k
    }
    var canSearch: Bool { Self.appKey != nil }

    private init() {
        #if DEBUG
        if UITestMode.isOn { accepted = ProcessInfo.processInfo.environment["HAVEN_KLIPY"] == "accepted"; return }
        #endif
        Task { let v = await Task.detached { Self.read() }.value; self.accepted = v }
    }

    func accept() { accepted = true; Task.detached { Self.write(true) } }
    func revoke() { accepted = false; Task.detached { Self.write(false) } }

    nonisolated private static func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.blaineam.kith.klipy", kSecAttrAccount as String: "accepted"]
    }
    nonisolated private static func read() -> Bool {
        var q = query(); q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return false }
        return d == Data("1".utf8)
    }
    nonisolated private static func write(_ on: Bool) {
        SecItemDelete(query() as CFDictionary)
        guard on else { return }
        var q = query()
        q[kSecValueData as String] = Data("1".utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        q[kSecAttrSynchronizable as String] = false
        SecItemAdd(q as CFDictionary, nil)
    }
}

/// Settings ▸ Klipy GIFs.
struct KlipySection: View {
    @ObservedObject private var klipy = KlipyStore.shared
    var body: some View {
        Section {
            Toggle("Klipy GIFs", isOn: Binding(get: { klipy.accepted }, set: { $0 ? klipy.accept() : klipy.revoke() }))
                .accessibilityIdentifier("settings.klipy")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("Search and load GIFs from Klipy. Klipy sees your IP address and what you search for and view; Haven does not. GIFs only load when you tap them.")
                // The switch only allows Klipy; say where the GIFs themselves are.
                if klipy.accepted, klipy.canSearch {
                    Text("To send one, open the attach menu in a post, reply or message and choose GIF search (Klipy).")
                        .accessibilityIdentifier("settings.klipy.where")
                }
            }
        }
    }
}

// MARK: - Network (client side only; nothing written to disk)

enum KlipyNet {
    enum Failure: Error { case notAllowed, network, tooLarge, badResponse }
    static let maxBytes = 16 * 1024 * 1024

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse,
                        newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    /// Ephemeral: no URL cache, no cookies, no credentials, no redirects off the host we vetted.
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil; c.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        c.httpCookieStorage = nil; c.httpShouldSetCookies = false; c.waitsForConnectivity = false
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration: c, delegate: NoRedirect(), delegateQueue: nil)
    }()

    /// The GIF's bytes for a link that passed `KlipyLink.parse`; in memory only.
    static func gif(_ link: KlipyLink.Parsed) async throws -> Data {
        #if DEBUG
        if KlipyFixture.isOn { return KlipyFixture.gif(link) }
        #endif
        var req = URLRequest(url: link.url); req.httpMethod = "GET"
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { throw Failure.badResponse }
        guard data.count <= maxBytes else { throw Failure.tooLarge }
        return data
    }

    /// Trending (empty query) or search, one page of 24. No customer id, no locale, no share trigger.
    static func page(query: String, page: Int) async throws -> KlipyResponse.Page {
        #if DEBUG
        if KlipyFixture.isOn { return KlipyFixture.page() }
        #endif
        guard let key = KlipyStore.appKey else { throw Failure.notAllowed }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var c = URLComponents()
        c.scheme = "https"; c.host = "api.klipy.com"
        c.path = "/api/v1/\(key)/gifs/\(q.isEmpty ? "trending" : "search")"
        var items = [URLQueryItem(name: "page", value: String(page)), URLQueryItem(name: "per_page", value: "24"),
                     URLQueryItem(name: "content_filter", value: "medium"), URLQueryItem(name: "format_filter", value: "gif,webp")]
        if !q.isEmpty { items.insert(URLQueryItem(name: "q", value: q), at: 0) }
        c.queryItems = items
        guard let url = c.url else { throw Failure.notAllowed }
        let (data, resp) = try await session.data(for: URLRequest(url: url))
        guard (resp as? HTTPURLResponse)?.statusCode == 200, let p = KlipyResponse.parse(data) else { throw Failure.badResponse }
        return p
    }
}

#if DEBUG
/// UI tests only (`HAVEN_KLIPY_FIXTURE=1` in UI-test mode): results and GIFs made on the device, so the whole
/// search, pick and send path runs with no Klipy key and no network. Never compiled into a release.
enum KlipyFixture {
    static var isOn: Bool { UITestMode.isOn && ProcessInfo.processInfo.environment["HAVEN_KLIPY_FIXTURE"] == "1" }

    /// Widths from a tall sliver to a banner: the wide ones are what used to cover their neighbours.
    private static let widths = [120, 300, 90, 480, 160, 640, 120, 200, 360]

    static func page() -> KlipyResponse.Page {
        let items = widths.enumerated().compactMap { i, w -> KlipyItem? in
            guard let url = URL(string: "https://static.klipy.com/ii/qa/fixture\(i).gif"),
                  let send = KlipyLink.message(url: url.absoluteString, width: w, height: 120) else { return nil }
            return KlipyItem(id: "fixture\(i)", title: "Fixture \(i)", thumb: url, send: send)
        }
        return KlipyResponse.Page(items: items, hasNext: false)
    }

    static func gif(_ link: KlipyLink.Parsed) -> Data {
        let i = Int(link.url.lastPathComponent.filter(\.isNumber)) ?? 0
        let w = widths[i % widths.count], h = 120, frames = 8
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.gif.identifier as CFString, frames, nil) else { return Data() }
        for f in 0..<frames {
            guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
            c.setFillColor(CGColor(red: CGFloat(i * 53 % 255) / 255, green: 0.45, blue: CGFloat(255 - i * 37 % 255) / 255, alpha: 1))
            c.fill(CGRect(x: 0, y: 0, width: w, height: h))
            c.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            c.fillEllipse(in: CGRect(x: (w - 40) * f / frames, y: 40, width: 40, height: 40))
            if let img = c.makeImage() {
                CGImageDestinationAddImage(dest, img, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]] as CFDictionary)
            }
        }
        CGImageDestinationFinalize(dest)
        return out as Data
    }
}
#endif

// MARK: - The card (what a received link looks like)

/// A placeholder that loads the GIF only when tapped. Shown instead of the generic link preview.
struct KlipyCard: View {
    let link: KlipyLink.Parsed
    @ObservedObject private var klipy = KlipyStore.shared
    @State private var phase: Phase = .idle
    @State private var askConsent = false
    enum Phase: Equatable { case idle, loading, loaded, failed }

    private var key: String { "klipy:\(link.url.absoluteString)" }
    private var ratio: CGFloat {
        guard let w = link.width, let h = link.height else { return 1.4 }
        return CGFloat(w) / CGFloat(h)
    }

    var body: some View {
        Group {
            if phase == .loaded, klipy.accepted {
                AnimatedImageView(source: .memory(key: key), role: .large, contentMode: .fit, maxPixel: 800, corner: 14)
                    .aspectRatio(ratio, contentMode: .fit)
                    .overlay(alignment: .bottomLeading) {
                        // Klipy's mark on shared content (docs.klipy.com/attribution).
                        Text(verbatim: "KLIPY").font(.caption2.weight(.bold)).foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2).background(.black.opacity(0.45), in: Capsule())
                            .padding(8).allowsHitTesting(false)
                    }
                    .accessibilityIdentifier("klipy.gif")
            } else {
                Button { tap() } label: {
                    VStack(spacing: 6) {
                        Image(systemName: phase == .failed ? "exclamationmark.triangle" : "play.rectangle.fill").font(.title2)
                        Text(phase == .failed ? "Couldn’t load this GIF" : "GIF from Klipy").font(.subheadline.weight(.semibold))
                        if phase == .loading { ProgressView() } else if phase != .failed { Text("Tap to load").font(.caption) }
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).aspectRatio(ratio, contentMode: .fit)
                    .background(RoundedRectangle(cornerRadius: 14).fill(.quaternary))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("klipy.card")
            }
        }
        .onChange(of: klipy.accepted) { _, on in if !on { phase = .idle } }
        .alert("Load GIFs from Klipy?", isPresented: $askConsent) {
            Button("Accept and continue") { klipy.accept(); load() }.accessibilityIdentifier("klipy.accept")
            Button("Not now", role: .cancel) {}
        } message: {
            Text("Klipy GIFs load from Klipy, not through Haven. Klipy can see your IP address and which GIFs you search for and view. Haven keeps no record of this. You can turn this off any time in Settings.")
        }
    }

    private func tap() {
        guard phase != .loading else { return }
        if klipy.accepted { load() } else { askConsent = true }
    }

    private func load() {
        phase = .loading
        Task {
            do {
                let data = try await KlipyNet.gif(link)
                let img = await Task.detached(priority: .userInitiated) { AnimatedImageDecoder.decode(data, maxPixel: 800) }.value
                guard let img else { phase = .failed; return }
                AnimatedImageCache.shared.insertMemory(img, key: key, maxPixel: 800)
                phase = .loaded
            } catch { phase = .failed }
        }
    }
}

// MARK: - The picker (search sheet)

@MainActor
final class KlipySearchModel: ObservableObject {
    @Published var query = ""
    @Published var items: [KlipyItem] = []
    @Published var loading = false
    @Published var failed = false
    private var page = 1
    private var hasNext = false
    private var task: Task<Void, Never>?

    func changed() {
        task?.cancel()
        task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)   // 400 ms: testing keys allow 100 requests an hour
            guard !Task.isCancelled else { return }
            await self?.reload()
        }
    }
    func reload() async { page = 1; items = []; await fetch() }
    func more(after item: KlipyItem) { if hasNext, !loading, item == items.last { page += 1; Task { await fetch() } } }
    private func fetch() async {
        loading = true; failed = false
        defer { loading = false }
        do {
            let p = try await KlipyNet.page(query: query, page: page)
            items += p.items; hasNext = p.hasNext
        } catch { if !Task.isCancelled { failed = true } }
    }
}

struct KlipyPicker: View {
    let onPick: (String) -> Void
    @ObservedObject private var klipy = KlipyStore.shared
    @StateObject private var model = KlipySearchModel()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if !klipy.accepted { consent } else { results }
            }
            .navigationTitle("GIF search (Klipy)")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 520)
        #endif
    }

    private var consent: some View {
        VStack(spacing: 14) {
            Text("Load GIFs from Klipy?").font(.title3.bold())
            Text("Klipy GIFs load from Klipy, not through Haven. Klipy can see your IP address and which GIFs you search for and view. Haven keeps no record of this. You can turn this off any time in Settings.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Accept and continue") { klipy.accept(); Task { await model.reload() } }
                .buttonStyle(.borderedProminent).accessibilityIdentifier("klipy.accept")
            Button("Not now") { dismiss() }
        }
        .padding(24)
    }

    private var results: some View {
        VStack(spacing: 8) {
            TextField("Search KLIPY", text: $model.query)
                .textFieldStyle(.roundedBorder).padding(.horizontal)
                .onChange(of: model.query) { _, _ in model.changed() }
                .accessibilityIdentifier("klipy.search")
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 6)], spacing: 6) {
                    ForEach(model.items) { item in
                        Button { onPick(item.send); dismiss() } label: { KlipyThumb(url: item.thumb) }
                            .buttonStyle(.plain).accessibilityLabel(Text(item.title)).accessibilityIdentifier("klipy.result")
                            .onAppear { model.more(after: item) }
                    }
                }.padding(.horizontal, 8)
                if model.failed { Text("Couldn’t load this GIF").font(.footnote).foregroundStyle(.secondary).padding() }
            }
            Text("Powered by KLIPY").font(.caption2).foregroundStyle(.secondary).padding(.bottom, 6)
        }
        .task { if model.items.isEmpty { await model.reload() } }
    }
}

/// A grid cell: the preview, fetched through the same no-cache session, moving for a moment as it comes on screen
/// (Settings ▸ Motion applies). The cell is a fixed box the picture is laid OVER, never sized BY: a wide GIF that
/// set the cell's width used to spread over its neighbours and take their taps.
struct KlipyThumb: View {
    static let height: CGFloat = 110
    static let maxPixel = 240
    let url: URL
    @State private var ready = false
    private var key: String { "klipy-thumb:\(url.absoluteString)" }
    var body: some View {
        RoundedRectangle(cornerRadius: 8).fill(.quaternary)
            .frame(maxWidth: .infinity).frame(height: Self.height)
            .overlay {
                if ready { AnimatedImageView(source: .memory(key: key), role: .inline, contentMode: .fill, maxPixel: Self.maxPixel) }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
            .task(id: url) {
                if AnimatedImageCache.shared.cached(.memory(key: key), maxPixel: Self.maxPixel) != nil { ready = true; return }
                guard let parsed = KlipyLink.parse(url), let data = try? await KlipyNet.gif(parsed) else { return }
                let img = await Task.detached(priority: .userInitiated) { AnimatedImageDecoder.decode(data, maxPixel: Self.maxPixel) }.value
                guard let img, !Task.isCancelled else { return }
                AnimatedImageCache.shared.insertMemory(img, key: key, maxPixel: Self.maxPixel)
                ready = true
            }
    }
}

/// The picked GIF waiting above the post composer: what will be posted, and a way to take it back.
struct KlipyStagedGif: View {
    let message: String
    let onRemove: () -> Void
    var body: some View {
        HStack(spacing: 10) {
            if let link = KlipyLink.parse(message) { KlipyThumb(url: link.url).frame(width: 120) }
            Text("GIF from Klipy").font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button(action: onRemove) { Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.secondary) }
                .buttonStyle(.plain).accessibilityLabel("Remove").accessibilityIdentifier("klipy.unstage")
        }
        .padding(.horizontal, 4)
        .accessibilityElement(children: .contain).accessibilityIdentifier("klipy.staged")
    }
}

extension View {
    /// Hosts the Klipy search sheet; `onPick` receives the message text to send.
    func klipyPicker(isPresented: Binding<Bool>, onPick: @escaping (String) -> Void) -> some View {
        sheet(isPresented: isPresented) { KlipyPicker(onPick: onPick) }
    }
}
