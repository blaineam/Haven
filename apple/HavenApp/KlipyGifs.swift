import SwiftUI
import Security
#if DEBUG
import ImageIO
import UniformTypeIdentifiers
#endif

// Klipy GIFs (docs/KLIPY-GIFS.md). Opt-in: nothing contacts Klipy until the person accepts a one-time consent. A GIF
// picked in the search is loaded once, on this device, and attached like any other GIF: encrypted, and whoever gets
// it never contacts Klipy. Haven used to send a link instead; one in a conversation is still a card that loads as it
// comes on screen while Settings ▸ Motion ▸ Play GIFs is automatic, and otherwise when it is tapped. No request goes
// through a server of ours, and apart from the attachment nothing from Klipy is written to disk.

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
    static let consentBody: LocalizedStringKey = "Klipy GIF search and the GIFs it shows load from Klipy, not through Haven. Klipy can see your IP address and which GIFs you search for and view. A GIF you pick is sent as the GIF itself, so nobody you send it to contacts Klipy. GIFs that were sent as Klipy links load from Klipy as they come on screen, or when you tap them if Play GIFs in Settings is not on Automatically. Haven keeps no record of this. You can turn this off any time in Settings."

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
                Text("Search Klipy for GIFs, and load GIFs that were sent as Klipy links. Klipy sees your IP address and what you search for and view; Haven does not. A GIF you pick is sent as the GIF itself. Links load as they come on screen when Play GIFs is set to Automatically, and otherwise when you tap them.")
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

    /// Also seed received and sent GIFs of every shape, a custom emoji in the most used, and a reaction too new for any
    /// device (a code point nothing is assigned to), so the UI tests can look at all of them.
    static var seeds: Bool { isOn && ProcessInfo.processInfo.environment["HAVEN_KLIPY_SEED"] == "1" }
    static func link(_ i: Int) -> String { "https://static.klipy.com/ii/qa/fixture\(i).gif#w=\(widths[i])&h=120" }
    static let undrawable = "\u{1FAFD}"

    /// Widths from a tall sliver to a banner: the wide ones are what used to cover their neighbours.
    private static let widths = [120, 300, 90, 480, 160, 640, 120, 200, 360]

    static func page() -> KlipyResponse.Page {
        let items = widths.enumerated().compactMap { i, w -> KlipyItem? in
            guard let url = URL(string: "https://static.klipy.com/ii/qa/fixture\(i).gif"),
                  let source = KlipyLink.message(url: url.absoluteString, width: w, height: 120).flatMap(KlipyLink.parse) else { return nil }
            return KlipyItem(id: "fixture\(i)", title: "Fixture \(i)", thumb: url, sources: [source])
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

/// The card's box: the GIF's own shape inside limits, the same before and after it loads, so nothing in the list jumps.
/// Sized from the width on offer, never from what is inside it (the words used to set it, and touched its edges).
struct KlipyBox: Layout {
    static let maxSide: CGFloat = 320
    static let minWidth: CGFloat = 150
    static let minHeight: CGFloat = 72
    let ratio: CGFloat

    static func size(ratio: CGFloat, available: CGFloat?) -> CGSize {
        let widest = min(available.map { $0.isFinite ? max($0, 1) : maxSide } ?? maxSide, maxSide)
        let r = ratio.isFinite && ratio > 0 ? ratio : 1.4
        let fit = min(widest / r, maxSide)
        return CGSize(width: max(min(fit * r, widest), min(minWidth, widest)), height: max(fit, minHeight))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        Self.size(ratio: ratio, available: proposal.width)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for v in subviews { v.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: ProposedViewSize(bounds.size)) }
    }
}

/// A Klipy GIF in a post, reply or message, shown instead of the generic link preview. Once Klipy is accepted it loads
/// as it comes on screen when Settings ▸ Motion ▸ Play GIFs is (and may be) automatic; otherwise a tap loads it.
struct KlipyCard: View {
    let link: KlipyLink.Parsed
    @ObservedObject private var klipy = KlipyStore.shared
    @ObservedObject private var motion = MotionStore.shared
    @State private var phase: Phase = .idle
    @State private var askConsent = false
    @State private var onScreen = false
    @State private var run = 0          // the newest load; one that was scrolled away from says nothing any more
    enum Phase: Equatable { case idle, loading, loaded, failed }

    private var key: String { "klipy:\(link.url.absoluteString)" }
    private var ratio: CGFloat {
        guard let w = link.width, let h = link.height else { return 1.4 }
        return CGFloat(w) / CGFloat(h)
    }
    private var loadsItself: Bool { klipy.accepted && motion.effective == .autoplay }

    var body: some View {
        KlipyBox(ratio: ratio) {
            if phase == .loaded, klipy.accepted {
                AnimatedImageView(source: .memory(key: key), role: .large, contentMode: .fit, maxPixel: 800, corner: 14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("klipy.gif")
            } else {
                Button { tap() } label: { placeholder }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("klipy.card")
            }
        }
        .onGlobalFrameChange { onScreen = Viewport.fraction(of: $0) > 0 }
        // Runs again when the card comes on screen and when a setting changes, so GIFs already in a conversation follow too.
        .task(id: loadsItself && onScreen) {
            guard loadsItself, onScreen else { return }
            if phase != .failed { await load() }
        }
        .onChange(of: klipy.accepted) { _, on in if !on { phase = .idle } }
        .alert("Load GIFs from Klipy?", isPresented: $askConsent) {
            Button("Accept and continue") { klipy.accept(); Task { await load() } }.accessibilityIdentifier("klipy.accept")
            Button("Not now", role: .cancel) {}
        } message: {
            Text(KlipyStore.consentBody)
        }
    }

    private var placeholder: some View {
        // Stacked where there is height for it, side by side in a wide, short card.
        ViewThatFits(in: .vertical) {
            VStack(spacing: 8) { icon; words(.center) }
            HStack(spacing: 10) { icon; words(.leading) }
        }
        .foregroundStyle(.secondary)
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.quaternary))
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var icon: some View {
        Image(systemName: phase == .failed ? "exclamationmark.triangle" : "play.rectangle.fill").font(.title2)
    }

    private func words(_ side: HorizontalAlignment) -> some View {
        VStack(alignment: side, spacing: 2) {
            Text(phase == .failed ? "Couldn’t load this GIF" : "GIF from Klipy").font(.subheadline.weight(.semibold))
            if phase == .loading { ProgressView().controlSize(.small) }
            else if phase != .failed, !loadsItself { Text("Tap to load").font(.caption) }
        }
        .lineLimit(2).minimumScaleFactor(0.7).multilineTextAlignment(side == .center ? .center : .leading)
    }

    private func tap() {
        guard phase != .loading else { return }
        if klipy.accepted { Task { await load() } } else { askConsent = true }
    }

    private func load() async {
        if AnimatedImageCache.shared.cached(.memory(key: key), maxPixel: 800) != nil { phase = .loaded; return }
        run += 1; let mine = run
        phase = .loading
        do {
            let data = try await KlipyNet.gif(link)
            let img = await Task.detached(priority: .userInitiated) { AnimatedImageDecoder.decode(data, maxPixel: 800) }.value
            guard mine == run else { return }
            guard !Task.isCancelled else { phase = .idle; return }
            guard let img else { phase = .failed; return }
            AnimatedImageCache.shared.insertMemory(img, key: key, maxPixel: 800)
            phase = .loaded
        } catch {
            // Scrolled away before it arrived: not a failure, it loads when it is back.
            if mine == run { phase = Task.isCancelled ? .idle : .failed }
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
    /// Receives the media ref of the picked GIF, already attached.
    let onPick: (String) -> Void
    @State private var picking: String?          // the result being loaded and attached
    @State private var pickTask: Task<Void, Never>?
    @State private var pickError: String?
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
        .onDisappear { pickTask?.cancel() }
        .alert("Can't attach that", isPresented: Binding(get: { pickError != nil }, set: { if !$0 { pickError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(pickError ?? "") }
    }

    private func pick(_ item: KlipyItem) {
        guard picking == nil else { return }
        picking = item.id
        pickTask = Task { @MainActor in
            defer { picking = nil }
            do {
                let ref = try await item.attached(load: { try await KlipyNet.gif($0) }) { data in
                    switch await AnimatedAttachment.ingest(data, untouched: true) {
                    case .success(let r): return .success(r.ref)
                    case .failure(.tooLarge): return .failure(.tooLarge)
                    case .failure: return .failure(.notLoaded)
                    }
                }
                if !Task.isCancelled { onPick(ref); dismiss() }
            } catch let f as KlipyItem.AttachFailure {
                pickError = f == .tooLarge ? AnimatedAttachment.message(.tooLarge(limit: EmojiLimits.attachmentBytes)) : String(localized: "Couldn’t load this GIF")
            } catch {}   // the sheet was closed meanwhile
        }
    }

    private var consent: some View {
        VStack(spacing: 14) {
            Text("Load GIFs from Klipy?").font(.title3.bold())
            Text(KlipyStore.consentBody)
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
                .onChange(of: model.query) { _, _ in model.changed() }
                .accessibilityIdentifier("klipy.search")
                .havenPillField().padding(.horizontal)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 6)], spacing: 6) {
                    ForEach(model.items) { item in
                        Button { pick(item) } label: {
                            KlipyThumb(url: item.thumb).overlay {
                                if picking == item.id { ZStack { Color.black.opacity(0.45); ProgressView().tint(.white) }.clipShape(RoundedRectangle(cornerRadius: 8)) }
                            }
                        }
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

extension View {
    /// Hosts the Klipy search sheet; `onPick` receives the picked GIF as an attached media ref.
    func klipyPicker(isPresented: Binding<Bool>, onPick: @escaping (String) -> Void) -> some View {
        sheet(isPresented: isPresented) { KlipyPicker(onPick: onPick) }
    }
}
