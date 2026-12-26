import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

// Custom emoji: the circle's shared set (core reducer, via FFI) plus read-only relay packs, rendered
// inline in text, as reaction chips and as "jumbo" stickers. The wire grammar and every rule that can
// be tested without a UI live in EmojiGrammar.swift.

/// The custom emoji known on this device: one set per circle (anyone in the circle adds) and the
/// relay packs this device has verified. `FeedStore` fills the circle sets from the engine's reducer;
/// `RelayEmojiPacks` fills the packs.
@MainActor
final class CustomEmojiStore: ObservableObject {
    static let shared = CustomEmojiStore()

    @Published private(set) var circleSets: [String: [EmojiSetEntry]] = [:]
    @Published private(set) var relayEntries: [EmojiSetEntry] = []

    func circleSet(_ circleId: String) -> [EmojiSetEntry] { circleSets[circleId] ?? [] }

    /// Everything usable in `circleId`: its own set first, then relay packs (names already taken by
    /// the circle win).
    func available(circleId: String?) -> [EmojiSetEntry] {
        let own = circleId.map { circleSet($0) } ?? []
        let taken = Set(own.map(\.name))
        return own + relayEntries.filter { !taken.contains($0.name) }
    }

    /// Entries from every circle — for views that have no circle context (activity list).
    private var everything: [EmojiSetEntry] { circleSets.values.flatMap { $0 } + relayEntries }

    func setCircle(_ circleId: String, _ entries: [EmojiSetEntry]) {
        guard circleSets[circleId] != entries else { return }
        circleSets[circleId] = entries
    }

    func setRelayEntries(_ entries: [EmojiSetEntry]) {
        guard relayEntries != entries else { return }
        relayEntries = entries
    }

    func resolve(name: String, ref8: String, circleId: String?) -> EmojiSetEntry? {
        EmojiToken.resolve(name: name, ref8: ref8, in: available(circleId: circleId))
            ?? EmojiToken.resolve(name: name, ref8: ref8, in: everything)
    }

    /// Whether this emoji can be used in the circle AND drawn right now: it is in the circle's set (or a relay
    /// pack) and its image is on this device.
    func hasPicture(name: String, ref8: String, circleId: String?) -> Bool {
        guard let e = EmojiToken.resolve(name: name, ref8: ref8, in: available(circleId: circleId)) else { return false }
        return e.packId == nil ? MediaStore.shared.has(e.ref) : RelayEmojiPacks.shared.localPath(for: e) != nil
    }

    func source(for e: EmojiSetEntry, circleId: String?) -> AnimatedSource {
        if let pack = e.packId {
            // Only an image whose bytes hashed to its ref has a real path; until then (or if it never
            // does) the source points nowhere and nothing is drawn.
            RelayEmojiPacks.shared.ensureImage(e)
            let path = RelayEmojiPacks.shared.localPath(for: e) ?? "/nonexistent/relay-emoji/\(e.ref)"
            return .file(key: "relay:\(pack):\(e.ref)", path: path)
        }
        return .media(ref: e.ref, circleId: circleId)
    }

    /// The text a person typed, with `:name:` rewritten to `:name#ref8:` for names in the circle's
    /// set (and relay packs). Every send path calls this so the token — not the name — is on the wire.
    func rewrite(_ text: String, circleId: String) -> String {
        EmojiToken.rewriteForSend(text, set: available(circleId: circleId))
    }

    func wipe() { circleSets = [:]; relayEntries = [] }
}

// MARK: - Text

/// Body text that may contain custom emoji. Plain text takes the fast path (`style` only); a body
/// that is 1–3 emoji renders jumbo; anything else renders text with the emoji inline at text height,
/// animated on the shared clock.
struct EmojiAwareText: View {
    let text: String
    var circleId: String?
    var font: Font = .body
    /// Height of an inline emoji. 20 for body text, 15 for caption.
    var emojiSize: CGFloat = 20
    var style: (String) -> AttributedString = { AttributedString($0) }

    @ObservedObject private var store = CustomEmojiStore.shared

    var body: some View {
        if !text.contains("#") || EmojiToken.segments(text).allSatisfy({ if case .text = $0 { return true } else { return false } }) {
            Text(style(text)).font(font)
        } else if let jumbo = EmojiToken.jumboEmoji(text) {
            HStack(spacing: 6) {
                ForEach(Array(jumbo.enumerated()), id: \.offset) { _, seg in
                    if case .emoji(let n, let r) = seg { EmojiGlyph(name: n, ref8: r, circleId: circleId, height: emojiSize * 2.4) }
                }
            }
        } else {
            InlineEmojiText(text: text, circleId: circleId, font: font, emojiSize: emojiSize, style: style)
        }
    }
}

/// One emoji by token: its image, or `:name:` text when it can't be resolved (yet).
struct EmojiGlyph: View {
    let name: String
    let ref8: String
    var circleId: String?
    var height: CGFloat
    @ObservedObject private var store = CustomEmojiStore.shared

    var body: some View {
        if let e = store.resolve(name: name, ref8: ref8, circleId: circleId) {
            CustomEmojiImage(source: store.source(for: e, circleId: circleId), height: height)
                .accessibilityLabel(Text(":\(name):"))
        } else {
            Text(":\(name):").font(.system(size: height * 0.6)).foregroundStyle(.secondary)
        }
    }
}

/// Text + inline emoji images, drawn as one `Text` so it wraps and selects like any other. Animated
/// emoji advance on a shared clock for the same finite run as every other animation, then rest.
struct InlineEmojiText: View {
    let text: String
    var circleId: String?
    var font: Font
    var emojiSize: CGFloat
    var style: (String) -> AttributedString

    @ObservedObject private var store = CustomEmojiStore.shared
    @ObservedObject private var motion = MotionStore.shared
    @ObservedObject private var coord = AnimationCoordinator.shared
    @State private var images: [String: AnimatedImage] = [:]
    @State private var playback = PlaybackState()
    @State private var runToken = 0
    @State private var lastFrame: CGRect = .zero
    @State private var id = UUID().uuidString

    private var segments: [EmojiToken.Segment] { EmojiToken.segments(text) }

    private func entry(_ n: String, _ r: String) -> EmojiSetEntry? { store.resolve(name: n, ref8: r, circleId: circleId) }

    private var animatedImages: [AnimatedImage] { images.values.filter { $0.isAnimated } }
    private var run: TimeInterval { animatedImages.map(\.runDuration).max() ?? 0 }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: !playback.isPlaying)) { ctx in
            composed(now: ctx.date.timeIntervalSinceReferenceDate)
        }
        .onGlobalFrameChange { frameChanged($0) }
        .task(id: keys) { await loadAll() }
        .onChange(of: coord.policyEpoch) { _, _ in policyChanged() }
        .simultaneousGesture(TapGesture().onEnded { if !animatedImages.isEmpty, motion.effective != .never { replay() } })
        .onAppear { frameChanged(lastFrame) }
        .onDisappear {
            coord.setState(id: id, animated: false, playing: false, large: false)
            playback.visibilityChanged(visible: false, now: Date().timeIntervalSinceReferenceDate, canAutoplay: false)
            runToken += 1
        }
    }

    /// Re-run image loading when the set of resolvable emoji changes (an emoji arrives, a pack loads).
    private var keys: [String] {
        segments.compactMap { seg -> String? in
            guard case .emoji(let n, let r) = seg, let e = entry(n, r) else { return nil }
            return store.source(for: e, circleId: circleId).key
        }
    }

    private func composed(now: TimeInterval) -> Text {
        var out = Text("")
        for seg in segments {
            switch seg {
            case .text(let t):
                out = out + Text(style(t))
            case .emoji(let n, let r):
                if let e = entry(n, r), let img = images[store.source(for: e, circleId: circleId).key], let cg = cgImage(img, now: now) {
                    let scale = CGFloat(cg.height) / emojiSize
                    out = out + Text(Image(decorative: cg, scale: max(scale, 0.5))).baselineOffset(-emojiSize * 0.2)
                } else {
                    out = out + Text(":\(n):")
                }
            }
        }
        return out.font(font)
    }

    private func cgImage(_ img: AnimatedImage, now: TimeInterval) -> CGImage? {
        guard img.isAnimated, motion.effective != .never, let elapsed = playback.elapsed(now: now) else { return img.poster }
        let f = AnimationPolicy.frame(atElapsed: elapsed, delays: img.delays)
        return f.finished ? img.poster : img.frames[min(f.index, img.frames.count - 1)]
    }

    private func loadAll() async {
        var next: [String: AnimatedImage] = [:]
        for seg in segments {
            guard case .emoji(let n, let r) = seg, let e = entry(n, r) else { continue }
            let src = store.source(for: e, circleId: circleId)
            if case .media(let ref, let c) = src, !MediaStore.shared.has(ref) { FeedStore.shared.requestMedia(ref, circleId: c) }
            if let img = await AnimatedImageCache.shared.load(src, maxPixel: Int(emojiSize * 3)) { next[src.key] = img }
        }
        guard !Task.isCancelled else { return }
        images = next
        frameChanged(lastFrame)
        report()
    }

    private func frameChanged(_ frame: CGRect) {
        lastFrame = frame
        guard !animatedImages.isEmpty else { return }
        let vis = Viewport.fraction(of: frame) >= 0.5
        if vis != playback.visible {
            playback.visibilityChanged(visible: vis, now: Date().timeIntervalSinceReferenceDate, canAutoplay: motion.effective == .autoplay)
            sync()
        }
    }

    private func policyChanged() {
        if motion.effective != .autoplay { playback.stop(); runToken += 1; report() }
        else { playback = PlaybackState(); frameChanged(lastFrame) }
    }

    private func replay() { playback.tapped(now: Date().timeIntervalSinceReferenceDate); sync() }

    private func sync() {
        runToken += 1
        let token = runToken
        if playback.isPlaying {
            let remaining = max(0, run - (playback.elapsed(now: Date().timeIntervalSinceReferenceDate) ?? 0))
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                guard token == runToken, playback.isPlaying else { return }
                playback.finished(); report()
            }
        }
        report()
    }

    private func report() {
        coord.setState(id: id, animated: !animatedImages.isEmpty && motion.effective != .never, playing: playback.isPlaying, large: false)
    }
}

// MARK: - Reactions

/// A reaction as it appears on a chip: Unicode text, a custom emoji image, or a GIF sticker.
struct ReactionLabel: View {
    let emoji: String
    var circleId: String?
    var font: Font = .caption
    var height: CGFloat = 16
    @ObservedObject private var store = CustomEmojiStore.shared

    var body: some View {
        switch ReactionKind.parse(emoji) {
        case .custom(let n, let r)?:
            EmojiGlyph(name: n, ref8: r, circleId: circleId, height: height + 2)
        case .gif(let ref)?:
            CustomEmojiImage(source: .media(ref: ref, circleId: circleId), height: height + 12, corner: 6)
                .accessibilityLabel(Text("GIF"))
        default:
            if EmojiCatalog.canShow(emoji) {
                Text(emoji).font(font)
            } else {
                // A friend's newer system has an emoji this one cannot draw: a quiet stand-in, never the boxed "?".
                Image(systemName: "face.dashed").font(font).foregroundStyle(.secondary)
                    .accessibilityLabel(Text(verbatim: EmojiCatalog.name(of: emoji) ?? emoji))
                    .accessibilityIdentifier("reaction.undrawable")
            }
        }
    }
}

// MARK: - ':' autocomplete

/// The strip above a composer that completes a typed `:par` to the circle's emoji.
struct EmojiSuggestionStrip: View {
    @Binding var text: String
    var circleId: String?
    @ObservedObject private var store = CustomEmojiStore.shared

    private var matches: [EmojiSetEntry] {
        guard let q = EmojiAutocomplete.activeQuery(in: text) else { return [] }
        return EmojiAutocomplete.matches(q, in: store.available(circleId: circleId))
    }

    var body: some View {
        let m = matches
        if !m.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(m, id: \.name) { e in
                        Button { text = EmojiAutocomplete.completing(text, with: e.name) } label: {
                            HStack(spacing: 5) {
                                CustomEmojiImage(source: store.source(for: e, circleId: circleId), height: 22)
                                Text(":\(e.name):").font(.caption)
                            }
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("emojiSuggestion.\(e.name)")
                    }
                }
                .padding(.horizontal, 4)
            }
        }
    }
}

// MARK: - Add emoji

struct AddEmojiSheet: View {
    let circleId: String
    var onAdded: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = CustomEmojiStore.shared

    @State private var pickedItem: PhotosPickerItem?
    @State private var showFiles = false
    @State private var prepared: EmojiImagePrep.Prepared?
    @State private var preview: AnimatedImage?
    @State private var name = ""
    @State private var error: String?
    @State private var busy = false

    private var existing: [String] { store.circleSet(circleId).map(\.name) }
    private var problem: EmojiName.Problem? { name.isEmpty ? nil : EmojiName.problem(name, existing: existing) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add emoji").font(.title3.weight(.semibold))
            Text("Everyone in this circle can use it by typing :name:. Animated images are fine — up to 2 MB.")
                .font(.caption).foregroundStyle(.secondary)

            HStack(spacing: 12) {
                Group {
                    if let preview, let cg = preview.poster {
                        Image(decorative: cg, scale: 1).resizable().aspectRatio(contentMode: .fit)
                    } else {
                        Image(systemName: "face.smiling").font(.largeTitle).foregroundStyle(.secondary)
                    }
                }
                .frame(width: 64, height: 64)
                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 8) {
                    PhotosPicker(selection: $pickedItem, matching: .images, photoLibrary: .shared()) {
                        Label("Choose from Photos", systemImage: "photo")
                    }
                    Button { showFiles = true } label: { Label("Choose from Files…", systemImage: "folder") }
                }
            }

            HStack(spacing: 4) {
                Text(":").foregroundStyle(.secondary)
                TextField("name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .accessibilityIdentifier("addEmoji.name")
                Text(":").foregroundStyle(.secondary)
            }
            if let p = problem {
                Text(message(p)).font(.caption).foregroundStyle(.red)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }

            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button { Task { await add() } } label: {
                    if busy { ProgressView() } else { Text("Add") }
                }
                .buttonStyle(.borderedProminent).tint(HavenTheme.pink)
                .disabled(prepared == nil || name.isEmpty || problem != nil || busy)
                .accessibilityIdentifier("addEmoji.add")
            }
        }
        .padding(20)
        .onChange(of: pickedItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) { await prepare(data, filename: nil) }
            }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.image]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url) { Task { await prepare(data, filename: url.lastPathComponent) } }
        }
    }

    private func message(_ p: EmojiName.Problem) -> String {
        switch p {
        case .empty: return ""
        case .invalid: return String(localized: "Use lowercase letters, numbers, - or _ (up to 32).")
        case .taken: return String(localized: "That name is already used in this circle.")
        }
    }

    private func prepare(_ data: Data, filename: String?) async {
        error = nil
        let result = await Task.detached(priority: .userInitiated) { EmojiImagePrep.prepare(data) }.value
        switch result {
        case .success(let p):
            prepared = p
            preview = AnimatedImageDecoder.decode(p.data, maxPixel: 128)
            if name.isEmpty, let f = filename { name = EmojiName.suggested(fromFilename: f) }
        case .failure(let f):
            prepared = nil; preview = nil
            error = f == .tooLarge
                ? String(localized: "That animation is too big. Emoji can be up to 256 px and 2 MB.")
                : String(localized: "Couldn't read that image.")
        }
    }

    private func add() async {
        guard let prepared else { return }
        busy = true; defer { busy = false }
        switch await FeedStore.shared.addCustomEmoji(circleId: circleId, name: name, prepared: prepared) {
        case .success: onAdded(); dismiss()
        case .failure(let e): error = e.message
        }
    }
}
