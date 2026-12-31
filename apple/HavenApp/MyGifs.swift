import SwiftUI
import UniformTypeIdentifiers
import CryptoKit
import ImageIO
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// GIF input without any GIF service: the system keyboard hands over image data (iOS #images, a
// paste, a drop); Haven seals it as ordinary media. A keyboard that pastes a LINK stays a link —
// nothing in this file fetches a URL (the optional Klipy GIFs live in KlipyGifs.swift). "My GIFs" is the device-local library of animated images you
// saved from a post, a message or your clipboard.

// MARK: - Ingest

/// What became of an image that arrived by paste, drop or keyboard insertion.
enum AnimatedAttachment {
    enum Failure: Error, Equatable { case notAnImage, tooLarge(limit: Int) }

    struct Result: Equatable { let ref: String; let animated: Bool; let bytes: Int }

    /// Stage image bytes as a media attachment. An animated one goes on moving with fewer bytes (≤ 16 MB; `untouched`:
    /// exactly as it is); a still goes through the normal photo path (optimised like any picked photo). Animation is
    /// decided by the CORE's sniffer (`emojiSniffImage`) — the same one every platform uses.
    @MainActor
    static func ingest(_ source: Data, limit: Int = EmojiLimits.attachmentBytes, untouched: Bool = false) async -> Swift.Result<Result, Failure> {
        let optimize = CircleSettingsStore.shared.autoOptimize(FeedStore.shared.activeCircleId)
        let (info, ready) = await Task.detached(priority: .userInitiated) {
            (emojiSniffImage(bytes: source), untouched ? .still : AnimatedMedia.ready(source, smaller: optimize, limit: limit))
        }.value
        var data = source
        if case .moving(let made) = ready { data = made }
        guard info != nil || ready != .still else { return .failure(.notAnImage) }
        if info?.animated == true || ready != .still {
            guard data.count <= limit else { FeedStore.qaLastGif = ["animated": true, "bytes": data.count, "attached": false]; return .failure(.tooLarge(limit: limit)) }
            guard let ref = await MediaStore.shared.addAnimatedImage(data: data) else { return .failure(.notAnImage) }
            FeedStore.qaLastGif = ["animated": true, "bytes": data.count, "attached": true]
            return .success(Result(ref: ref, animated: true, bytes: data.count))
        }
        guard let img = PlatformImage(data: data) else { return .failure(.notAnImage) }
        let ref = MediaStore.shared.addImage(img)
        FeedStore.qaLastGif = ["animated": false, "bytes": data.count, "attached": true]
        return .success(Result(ref: ref, animated: false, bytes: data.count))
    }

    static func message(_ f: Failure) -> String {
        switch f {
        case .notAnImage: return String(localized: "That isn't an image Haven can use.")
        case .tooLarge(let limit): return String(localized: "That GIF is too big. The limit is \(limit / (1024 * 1024)) MB.")
        }
    }
}

// MARK: - Pasteboard

/// Image bytes on the pasteboard, preferring the animated original over a flattened bitmap.
enum Clipboard {
    private static let gifType = "com.compuserve.gif"
    private static let webpType = "org.webmproject.webp"

    static var hasImage: Bool {
        #if os(iOS)
        let pb = UIPasteboard.general
        return pb.hasImages || pb.contains(pasteboardTypes: [gifType, webpType, UTType.png.identifier])
        #else
        let pb = NSPasteboard.general
        return pb.canReadObject(forClasses: [NSImage.self], options: nil)
            || pb.data(forType: NSPasteboard.PasteboardType(gifType)) != nil
        #endif
    }

    static func imageData() -> Data? {
        #if os(iOS)
        let pb = UIPasteboard.general
        for t in [gifType, webpType, UTType.png.identifier, UTType.jpeg.identifier, UTType.heic.identifier] {
            if let d = pb.data(forPasteboardType: t) { return d }
        }
        return pb.image?.pngData()
        #else
        let pb = NSPasteboard.general
        for t in [gifType, webpType, UTType.png.identifier, UTType.jpeg.identifier] {
            if let d = pb.data(forType: NSPasteboard.PasteboardType(t)) { return d }
        }
        if let img = NSImage(pasteboard: pb), let tiff = img.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff) { return rep.representation(using: .png, properties: [:]) }
        return nil
        #endif
    }
}

/// An image that arrived through a paste (the keyboard's GIF search pastes this way) or a drop.
struct PastedImage: Transferable {
    let data: Data
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .gif) { PastedImage(data: $0) }
        DataRepresentation(importedContentType: .webP) { PastedImage(data: $0) }
        DataRepresentation(importedContentType: .png) { PastedImage(data: $0) }
        DataRepresentation(importedContentType: .jpeg) { PastedImage(data: $0) }
        DataRepresentation(importedContentType: .heic) { PastedImage(data: $0) }
        DataRepresentation(importedContentType: .image) { PastedImage(data: $0) }
    }
}

private struct AcceptsPastedImages: ViewModifier {
    let onRef: (String) -> Void
    @State private var error: String?

    func body(content: Content) -> some View {
        Group {
            // `pasteDestination` takes an image straight into the focused field — a GIF the system
            // keyboard hands over arrives through it. It is iOS 27 / macOS 13+; earlier iOS gets the
            // one-tap `PasteImageChip` above the composer instead (the keyboard copies the GIF; the chip
            // pastes it), plus the attach menu's "Paste image or GIF".
            if #available(iOS 27.0, macOS 13.0, *) {
                content.pasteDestination(for: PastedImage.self) { items in
                    Task { @MainActor in
                        for item in items { await ingest(item.data) }
                    }
                }
            } else {
                content
            }
        }
        .alert("Can't attach that", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    @MainActor private func ingest(_ data: Data) async {
        switch await AnimatedAttachment.ingest(data) {
        case .success(let r): onRef(r.ref)
        case .failure(let f): error = AnimatedAttachment.message(f)
        }
    }
}

extension View {
    /// Let a composer text field take an image — a GIF from the system keyboard, or a pasted
    /// picture — and stage it as an attachment through `onRef`.
    func acceptsPastedImages(_ onRef: @escaping (String) -> Void) -> some View {
        modifier(AcceptsPastedImages(onRef: onRef))
    }
}

/// "Paste GIF" — appears above a composer while the pasteboard holds an image (which is exactly the
/// state the system keyboard's GIF search leaves it in) and pastes it in one tap, with no permission
/// prompt because it is a `PasteButton`. The image is staged like any attachment (16 MB cap).
struct PasteImageChip: View {
    let onRef: (String) -> Void
    @State private var hasImage = Clipboard.hasImage
    @State private var error: String?

    var body: some View {
        Group {
            if hasImage {
                HStack {
                    PasteButton(payloadType: PastedImage.self) { items in
                        Task { @MainActor in
                            for item in items {
                                switch await AnimatedAttachment.ingest(item.data) {
                                case .success(let r): onRef(r.ref)
                                case .failure(let f): error = AnimatedAttachment.message(f)
                                }
                            }
                        }
                    }
                    .labelStyle(.titleAndIcon)
                    .buttonBorderShape(.capsule)
                    .tint(HavenTheme.pink)
                    .accessibilityIdentifier("composer.pasteImage")
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 4)
            }
        }
        .onReceive(Self.changes) { _ in hasImage = Clipboard.hasImage }
        .alert("Can't attach that", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    private static var changes: NotificationCenter.Publisher {
        #if os(iOS)
        NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)
        #else
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
        #endif
    }
}

/// The attach-menu entries every composer shares: paste what's on the clipboard, or pick from My GIFs.
struct GifAttachMenuItems: View {
    let onRef: (String) -> Void
    @Binding var showMyGifs: Bool
    /// Present only where the Klipy search sheet is hosted (and only when this build has a Klipy key).
    var showKlipy: Binding<Bool>? = nil
    @State private var error: String?

    var body: some View {
        Button { if PlusStore.shared.allowGif() { showMyGifs = true } } label: { Label("My GIFs…", systemImage: "sparkles.rectangle.stack") }
            .accessibilityIdentifier("attach.myGifs")
        if let showKlipy, KlipyStore.shared.canSearch {
            Button { if PlusStore.shared.allowGif() { showKlipy.wrappedValue = true } } label: { Label("GIF search (Klipy)", systemImage: "magnifyingglass") }
                .accessibilityIdentifier("attach.klipy")
        }
        Button {
            guard let data = Clipboard.imageData() else { return }
            Task { @MainActor in
                if case .success(let r) = await AnimatedAttachment.ingest(data) {
                    // A plain pasted photo stays free; only an animated image is GIF sharing.
                    if r.animated, !PlusStore.shared.allowGif() { return }
                    onRef(r.ref)
                }
            }
        } label: { Label("Paste image or GIF", systemImage: "doc.on.clipboard") }
            .accessibilityIdentifier("attach.pasteImage")
    }
}

// MARK: - Library

@MainActor
final class MyGifsStore: ObservableObject {
    static let shared = MyGifsStore()

    struct Item: Codable, Identifiable, Equatable {
        let id: String        // sha256 hex of the bytes
        let ext: String
        let bytes: Int
        let width: Int
        let height: Int
        let savedAt: Date
    }

    @Published private(set) var items: [Item] = []

    private let dir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("haven-my-gifs", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    private var indexURL: URL { dir.appendingPathComponent("index.json") }

    private init() {
        if let d = try? Data(contentsOf: indexURL), let list = try? JSONDecoder().decode([Item].self, from: d) {
            items = list.filter { FileManager.default.fileExists(atPath: dir.appendingPathComponent("\($0.id).\($0.ext)").path) }
        }
    }

    func url(for item: Item) -> URL { dir.appendingPathComponent("\(item.id).\(item.ext)") }
    func data(for item: Item) -> Data? { try? Data(contentsOf: url(for: item)) }

    /// Save an ANIMATED image (≤ 16 MB). Returns the item (existing one when it's already saved), or
    /// nil when the bytes aren't an animated image the core recognises.
    @discardableResult
    func save(data: Data) async -> Item? {
        guard data.count <= EmojiLimits.attachmentBytes else { return nil }
        let prepared = await Task.detached(priority: .utility) { () -> (String, String, Int, Int)? in
            guard let info = emojiSniffImage(bytes: data), info.animated else { return nil }
            let id = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return (id, info.format == "webp" ? "webp" : (info.format == "png" ? "png" : "gif"), Int(info.w), Int(info.h))
        }.value
        guard let (id, ext, w, h) = prepared else { return nil }
        if let existing = items.first(where: { $0.id == id }) { return existing }
        let item = Item(id: id, ext: ext, bytes: data.count, width: w, height: h, savedAt: Date())
        guard (try? data.write(to: url(for: item), options: .atomic)) != nil else { return nil }
        items.insert(item, at: 0)
        persist()
        return item
    }

    /// Save the GIF behind a stored media ref (the post/message "Save to My GIFs" action).
    @discardableResult
    func save(mediaRef ref: String) async -> Item? {
        guard let url = MediaStore.shared.storagePath(for: ref), MediaStore.shared.hasLocalFile(ref),
              let data = try? Data(contentsOf: url) else { return nil }
        return await save(data: data)
    }

    func remove(_ item: Item) {
        try? FileManager.default.removeItem(at: url(for: item))
        items.removeAll { $0.id == item.id }
        persist()
    }

    func wipe() {
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        items = []
    }

    private func persist() {
        if let d = try? JSONEncoder().encode(items) { try? d.write(to: indexURL, options: .atomic) }
    }
}

/// "Save to My GIFs" for any animated media ref — a menu entry that shows only for animated images.
struct SaveToMyGifsButton: View {
    let ref: String
    @State private var animated = false
    @State private var saved = false

    var body: some View {
        Group {
            // A menu on iPhone is built once and never runs the task below, so ask the index: whatever shows the picture has
            // already looked.
            if animated || AnimatedRefIndex.shared.cached(ref) == true {
                Button {
                    Task { @MainActor in saved = await MyGifsStore.shared.save(mediaRef: ref) != nil }
                } label: { Label(saved ? "Saved to My GIFs" : "Save to My GIFs", systemImage: "sparkles.rectangle.stack") }
                .accessibilityIdentifier("gif.save")
            }
        }
        .task(id: ref) { animated = await AnimatedRefIndex.shared.isAnimated(ref) }
    }
}

// MARK: - Picker

/// Pick one of My GIFs. `limit` greys out anything bigger (2 MB for a reaction).
struct MyGifsPicker: View {
    var limit: Int = EmojiLimits.attachmentBytes
    let onPick: (MyGifsStore.Item, Data) -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = MyGifsStore.shared
    @State private var showFiles = false
    @State private var error: String?
    private let cols = [GridItem(.adaptive(minimum: 96), spacing: 8)]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("My GIFs").font(.headline)
                Spacer()
                Button { showFiles = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel("Add a GIF from Files")
                Button("Done") { dismiss() }
            }
            .padding()
            if let error { Text(error).font(.caption).foregroundStyle(.red).padding(.horizontal) }
            if store.items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "sparkles.rectangle.stack").font(.largeTitle).foregroundStyle(.secondary)
                    Text("No GIFs yet").font(.headline)
                    Text("Press and hold a GIF in a post or message and choose Save to My GIFs, or add one from Files.")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal, 24)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: cols, spacing: 8) {
                        ForEach(store.items) { item in cell(item) }
                    }
                    .padding(12)
                }
            }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.gif, .webP, .png]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { return }
            Task { @MainActor in
                if await MyGifsStore.shared.save(data: data) == nil { error = String(localized: "That isn't an animated image.") }
            }
        }
    }

    private func cell(_ item: MyGifsStore.Item) -> some View {
        let ok = item.bytes <= limit
        return Button {
            if let d = store.data(for: item) { onPick(item, d); dismiss() }
        } label: {
            AnimatedPoster(url: store.url(for: item))
                .frame(height: 96).frame(maxWidth: .infinity)
                .background(Color.secondary.opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .opacity(ok ? 1 : 0.35)
        }
        .buttonStyle(.plain)
        .disabled(!ok)
        .contextMenu { Button("Remove", role: .destructive) { store.remove(item) } }
        .accessibilityLabel("GIF")
    }
}

/// The first frame of an animated file, decoded small. Browse grids never animate.
struct AnimatedPoster: View {
    let url: URL
    @State private var image: CGImage?
    var body: some View {
        Group {
            if let image { Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill) }
            else { Color.clear }
        }
        .task(id: url) {
            image = await Task.detached(priority: .utility) { () -> CGImage? in
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                return CGImageSourceCreateThumbnailAtIndex(src, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 256,
                ] as CFDictionary)
            }.value
        }
    }
}

// MARK: - Animated-aware media tile

/// `FeedImage`, except that an animated image (a GIF in a post or message) animates under the
/// calm-playback rules. Stills — the overwhelmingly common case — take the unchanged `FeedImage` path.
struct FeedMediaImage<Placeholder: View>: View {
    let ref: String
    var circleId: String?
    var maxDimension: CGFloat = 1200
    var contentMode: ContentMode = .fit
    var allowAnimation = true
    @ViewBuilder var placeholder: () -> Placeholder
    @State private var animated: Bool?

    var body: some View {
        Group {
            if allowAnimation, animated == true {
                AnimatedImageView(source: .media(ref: ref, circleId: circleId), role: .large,
                                  contentMode: contentMode, maxPixel: Int(min(maxDimension, 900)))
            } else {
                FeedImage(ref: ref, maxDimension: maxDimension, contentMode: contentMode, placeholder: placeholder)
            }
        }
        .task(id: ref) {
            guard allowAnimation, MediaKind(ref: ref) == .image else { return }
            animated = AnimatedRefIndex.shared.cached(ref)
            if animated == nil { animated = await AnimatedRefIndex.shared.isAnimated(ref) }
        }
        .onReceive(MediaArrivals.shared.$generation) { _ in
            guard allowAnimation, animated != true, MediaKind(ref: ref) == .image else { return }
            Task { if await AnimatedRefIndex.shared.isAnimated(ref) { animated = true } }
        }
    }
}

/// A lone picture in a message: a GIF shows whole, in its own shape inside `box`, with its play button on it; anything
/// else is drawn as before by `still`.
struct MessageGifTile<Still: View>: View {
    let ref: String
    var circleId: String?
    let box: CGSize
    let corner: CGFloat
    @ViewBuilder var still: () -> Still
    @State private var animated: Bool?

    var body: some View {
        Group {
            if animated ?? (AnimatedRefIndex.shared.cached(ref) == true) {
                let px = MediaStore.shared.pixelSize(ref) ?? CGSize(width: 4, height: 3)
                let scale = min(box.width / max(px.width, 1), box.height / max(px.height, 1))
                AnimatedImageView(source: .media(ref: ref, circleId: circleId), role: .large, contentMode: .fit, maxPixel: 900, corner: corner)
                    .frame(width: px.width * scale, height: max(px.height * scale, 44))
            } else {
                still()
            }
        }
        .task(id: ref) { animated = await AnimatedRefIndex.shared.isAnimated(ref) }
        .onReceive(MediaArrivals.shared.$generation) { _ in
            guard animated != true else { return }
            Task { if await AnimatedRefIndex.shared.isAnimated(ref) { animated = true } }
        }
    }
}

// MARK: - Reply attachments

/// A reply's image attachment: the usual 56 pt thumb, except an animated image (a GIF a person sent
/// as their reply) shows at reading size and animates under the calm-playback rules.
struct CommentImageTile<Still: View, More: View>: View {
    let ref: String
    let image: PlatformImage
    var circleId: String?
    @ViewBuilder var still: () -> Still
    /// The comment's own rows: this tile's long press replaces the comment's, so it has to carry them.
    @ViewBuilder var menu: () -> More
    @State private var animated = false

    var body: some View {
        Group {
            if animated {
                let aspect = min(2.0, max(0.5, image.size.height > 0 ? image.size.width / image.size.height : 1))
                AnimatedImageView(source: .media(ref: ref, circleId: circleId), role: .large, contentMode: .fit, maxPixel: 480, corner: 10)
                    .frame(width: 150 * aspect, height: 150)
            } else {
                still()
            }
        }
        .contextMenu {
            SaveToMyGifsButton(ref: ref)
            menu()
        }
        .task(id: ref) { animated = await AnimatedRefIndex.shared.isAnimated(ref) }
    }
}
