import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

/// The files a picked photo or video is made ready from, kept until it is. They used to lie in the temporary folder,
/// known only to the picker that put them there, so quitting Haven lost them and the post with them.
///
/// Camera originals as they are, location and all: they never leave the device from here, are left out of backups, and go
/// the moment the small copy exists.
enum PostingFiles {
    nonisolated(unsafe) static var root: URL = {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("haven-posting", isDirectory: true)
    }()

    private static func dir(_ token: String) -> URL? {
        let name = String(token.dropFirst(PendingAttachment.prefix.count))
        // A name of our own making; never a path.
        guard PendingAttachment.isPending(token), UUID(uuidString: name) != nil else { return nil }
        return root.appendingPathComponent(name, isDirectory: true)
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var stops: [String: StopFlag] = [:]
    /// Set when the item's author takes it back, for whoever is making it ready, now or later.
    static func stop(_ token: String) -> StopFlag {
        lock.lock(); defer { lock.unlock() }
        if let s = stops[token] { return s }
        let s = StopFlag()
        stops[token] = s
        return s
    }
    /// Taken back: whatever is being made of it ends, and its files go.
    static func cancel(_ token: String) {
        stop(token).set(true)
        drop(token)
    }

    /// Copy `url` to where the item behind `token` is made ready.
    static func place(_ url: URL, for token: String) -> URL? {
        guard let dir = dir(token), !stop(token).isSet else { return nil }
        let ext = url.pathExtension.isEmpty ? "bin" : url.pathExtension
        let dest = dir.appendingPathComponent("source.\(ext)")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var top = root
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? top.setResourceValues(values)
            // Half a copy must never look like a whole one after a kill.
            let part = dir.appendingPathComponent("part.\(ext)")
            try? FileManager.default.removeItem(at: part)
            try FileManager.default.copyItem(at: url, to: part)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: part, to: dest)
            return dest
        } catch {
            HavenLog.sync("posting: could not keep a picked file (\(error.localizedDescription))")
            try? FileManager.default.removeItem(at: dir)
            return nil
        }
    }
    static func source(_ token: String) -> URL? {
        guard let dir = dir(token) else { return nil }
        return ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .first { $0.deletingPathExtension().lastPathComponent == "source" }
    }
    /// Where the finished pieces of a long video are kept.
    static func work(_ token: String) -> URL? { dir(token)?.appendingPathComponent("pieces", isDirectory: true) }
    static func drop(_ token: String) { if let d = dir(token) { try? FileManager.default.removeItem(at: d) } }
    /// Everything no waiting post needs: drafts that were never sent.
    static func sweep(keeping tokens: Set<String>) {
        let keep = Set(tokens.map { String($0.dropFirst(PendingAttachment.prefix.count)) })
        for d in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where !keep.contains(d.lastPathComponent) { try? FileManager.default.removeItem(at: d) }
    }
}

/// Where a picked item goes when it is ready: into the draft it was picked for, or into the post that draft became.
@MainActor
enum DraftLanding {
    /// Places being filled by whoever reserved them, in this run of the app.
    private(set) static var active: Set<String> = []

    static func reserve(_ n: Int, in media: inout [String]) -> [String] {
        let tokens = PendingAttachment.reserve(n, in: &media)
        active.formUnion(tokens)
        return tokens
    }
    static func settle(_ token: String, with refs: [String], in draft: Binding<[String]>) {
        active.remove(token)
        if !PostOutbox.shared.land(token, refs) { PendingAttachment.settle(token, with: refs, in: &draft.wrappedValue) }
        PostingFiles.drop(token)
    }
    #if DEBUG
    /// Hosted tests: as after a relaunch.
    static func forgetAll() { active = [] }
    #endif
}

/// Posts on their way out whose photos or videos are not ready yet. Tapping Post puts one here, and from then on it needs
/// nobody: it is prepared, sealed and handed to the upload queue, now or after a relaunch.
@MainActor
final class PostOutbox: ObservableObject {
    static let shared = PostOutbox()

    @Published private(set) var posts: [OutgoingPost] = []
    /// A picture of what is still being compressed, so the post is recognizable from the first moment.
    @Published private(set) var stills: [String: PlatformImage] = [:]
    private var preparing: Set<String> = []
    private var finishing: Set<String> = []
    /// The last posts that went out, and what became of them. "Discard post" can be tapped in the very moment one does.
    private var justOut: [(id: String, posted: [PostGroups.Member])] = []
    private let fileURL: URL
    /// The file exists but could not be read (locked device): never write over it.
    private var diskUnread = false

    init(file: URL? = nil) {
        fileURL = file ?? {
            let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir.appendingPathComponent("haven-outbox.json")
        }()
        load()
        if file == nil, !diskUnread { PostingFiles.sweep(keeping: Set(posts.flatMap(\.tokens)).union(DraftLanding.active)) }
    }

    var hasWork: Bool { posts.contains { $0.hold == nil } }
    /// Ready files that no post names yet. No clean-up may take them.
    var refs: [String] { posts.flatMap(\.media).filter { !PendingAttachment.isPending($0) } }

    // MARK: in

    func send(_ body: String, media: [String], track: TrackRefFfi?, retentionSecs: UInt64?, muteVideo: Bool,
              to circleIds: [String], wantsLocation: Bool = false, highQuality: Bool = false, now: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000)) {
        var p = OutgoingPost(id: UUID().uuidString, body: body, media: media,
                             targets: circleIds.enumerated().map { .init(circleId: $1, createdAt: PostGroups.stagger(base: now, index: $0)) })
        p.track = track.map { .init(catalogId: $0.catalogId, title: $0.title, artist: $0.artist, artworkUrl: $0.artworkUrl, durationMs: $0.durationMs) }
        p.retentionSecs = retentionSecs
        p.muteVideo = muteVideo
        p.wantsLocation = wantsLocation
        p.highQuality = highQuality
        posts.append(p)
        save()
        for t in p.tokens { showStill(t) }
        resume()
    }

    /// Is `token`'s item for one of these? Then it has landed there.
    func land(_ token: String, _ refs: [String]) -> Bool {
        preparing.remove(token)
        guard let i = posts.firstIndex(where: { $0.media.contains(token) }) else { return false }
        posts[i].land(token, refs)
        stills[token] = nil
        save()
        if posts[i].hold != nil { tellAuthor(posts[i]) }
        resume()
        return true
    }

    // MARK: going on

    /// Take up whatever is not being worked on: at launch, when Haven is opened, on the heartbeat, in a window iOS opens.
    func resume() {
        if diskUnread { load() }
        for p in posts where p.hold == nil {
            for t in p.tokens where !DraftLanding.active.contains(t) && preparing.insert(t).inserted {
                showStill(t)
                Task { await self.prepare(t, highQuality: p.highQuality, circleId: p.targets.first?.circleId ?? "") }
            }
            if p.ready { Task { await self.finish(p.id) } }
        }
    }

    /// The picker that began this is gone (Haven was quit): do it from the kept file.
    private func prepare(_ token: String, highQuality: Bool, circleId: String) async {
        var refs: [String] = []
        if let url = PostingFiles.source(token) {
            if UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true {
                // As it was picked: made at another quality, the parts that are done already would be no use.
                refs = await MediaStore.shared.prepareVideo(url: url, highQuality: highQuality, work: PostingFiles.work(token),
                                                            stop: PostingFiles.stop(token)).mediaRefs
            } else {
                let optimize = CircleSettingsStore.shared.autoOptimize(circleId)
                if let made = await Task.detached(operation: { MediaStore.prepareImage(fileURL: url, optimize: optimize, highQuality: highQuality) }).value {
                    refs = [MediaStore.shared.adopt(made)]
                }
            }
        }
        _ = land(token, refs)
        PostingFiles.drop(token)
    }

    /// Everything is ready: seal it, once for each circle, and hand it on.
    private func finish(_ id: String) async {
        guard finishing.insert(id).inserted else { return }
        defer { finishing.remove(id) }
        let store = FeedStore.shared
        guard store.engineReady, var p = posts.first(where: { $0.id == id }), p.ready else { return }
        guard !p.isEmpty else { remove(id); return }
        if !p.scanned {
            var flagged: [String] = []
            if await SensitiveContentScanner.shared.isEnabledAsync() {
                for ref in p.media where await SensitiveContentScanner.shared.isSensitive(ref: ref) { flagged.append(ref) }
            }
            p.scanned = true
            p.flagged = flagged
            if !flagged.isEmpty { p.hold = .sensitive }
            guard update(p) else { return }
            if p.hold != nil { tellAuthor(p); return }
        }
        if p.wantsLocation {
            if let coord = p.media.lazy.compactMap({ MediaStore.shared.location(for: $0) }).first {
                let name = await SharedLocation.placeName(coord)
                p.media.insert(SharedLocation.ref(lat: coord.latitude, lon: coord.longitude, label: name), at: 0)
            }
            p.wantsLocation = false
            guard update(p) else { return }
        }
        if p.targets.count > 1 { store.shareSeal(of: p.media, with: p.targets.map(\.circleId)) }
        let track = p.track.map { TrackRefFfi(catalogId: $0.catalogId, title: $0.title, artist: $0.artist, artworkUrl: $0.artworkUrl, durationMs: $0.durationMs) }
        for i in p.targets.indices where !p.targets[i].done {
            let t = p.targets[i]
            switch await store.postOnce(p.body, media: p.media, music: track, retentionSecs: p.retentionSecs, muteVideo: p.muteVideo,
                                        circleId: t.circleId, createdAt: t.createdAt) {
            case .notNow: return   // the next `resume` goes on with the circles that are left
            case .posted(let eventId): p.targets[i].eventId = eventId
            case .circleGone: break
            }
            p.targets[i].done = true
            guard update(p) else {
                // Taken back in the moment it went out.
                if let e = p.targets[i].eventId { store.takeBack(e, circleId: t.circleId) }
                return
            }
        }
        for t in p.targets where t.eventId != nil { for ref in p.flagged { store.flagSensitive(circleId: t.circleId, ref: ref) } }
        let members = p.targets.compactMap { t in t.eventId.map { PostGroups.Member(circleId: t.circleId, eventId: $0) } }
        if members.count > 1 { PostGroups.shared.register(members) }
        justOut.append((id: id, posted: members))
        if justOut.count > 10 { justOut.removeFirst() }
        remove(id)
    }

    /// False: it was discarded meanwhile.
    private func update(_ p: OutgoingPost) -> Bool {
        guard let i = posts.firstIndex(where: { $0.id == p.id }) else { return false }
        posts[i] = p
        save()
        return true
    }
    private func remove(_ id: String) {
        guard let i = posts.firstIndex(where: { $0.id == id }) else { return }
        for t in posts.remove(at: i).tokens { PostingFiles.drop(t); stills[t] = nil }
        save()
    }

    // MARK: what its author says

    /// Post it the way it is now.
    func goOn(_ id: String) {
        guard let i = posts.firstIndex(where: { $0.id == id }) else { return }
        posts[i].hold = nil
        save()
        BackgroundPosting.shared.posted(posts[i].media)
        resume()
    }
    /// Gone, wherever it was: nothing goes on being made, sent or asked about, and circles it has reached lose it again.
    func discard(_ id: String) {
        guard let p = posts.first(where: { $0.id == id }) else {
            guard let i = justOut.firstIndex(where: { $0.id == id }) else { return }
            for m in justOut.remove(at: i).posted { FeedStore.shared.takeBack(m.eventId, circleId: m.circleId) }
            return
        }
        for t in p.tokens { PostingFiles.cancel(t) }
        remove(id)
        for t in p.targets { if let e = t.eventId { FeedStore.shared.takeBack(e, circleId: t.circleId) } }
        BackgroundPosting.shared.tookBack()
    }

    private func tellAuthor(_ p: OutgoingPost) {
        NotificationManager.shared.notify(title: String(localized: "Your post is waiting for you"),
                                          body: String(localized: "Open Haven to finish it"), dedupeKey: "outbox.\(p.id).\(p.hold?.rawValue ?? "")")
    }

    // MARK: pictures and disk

    private func showStill(_ token: String) {
        guard stills[token] == nil, let url = PostingFiles.source(token) else { return }
        // Sharp across the whole card; a big set is shown as small tiles.
        let side = (posts.first { $0.media.contains(token) }?.media.count ?? 1) > 10 ? 480 : 1200
        Task {
            let image: CGImage? = await Task.detached(priority: .userInitiated) {
                if UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true {
                    let g = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                    g.appliesPreferredTrackTransform = true
                    g.maximumSize = CGSize(width: side, height: side)
                    return try? await g.image(at: .zero).image
                }
                guard let s = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                return CGImageSourceCreateThumbnailAtIndex(s, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: side] as CFDictionary)
            }.value
            if let image, posts.contains(where: { $0.media.contains(token) }) { stills[token] = PlatformImage(cgImage: image) }
        }
    }

    func wipe() {
        posts = []; stills = [:]; justOut = []
        diskUnread = false
        SealedSidecar.remove(fileURL)
        PostingFiles.sweep(keeping: [])
    }

    private func load() {
        switch SealedSidecar.read(fileURL, vault: StateVault.shared) {
        case .absent: diskUnread = false
        case .blocked: diskUnread = true
        case .data(let d):
            diskUnread = false
            if let kept = try? JSONDecoder().decode([OutgoingPost].self, from: d) {
                let have = Set(posts.map(\.id))
                posts = kept.filter { !have.contains($0.id) } + posts
            }
        }
    }
    private func save() {
        if diskUnread { load() }
        guard !diskUnread, let d = try? JSONEncoder().encode(posts) else { return }
        // Holds what someone is about to post: sealed at rest, like everything they have posted.
        SealedSidecar.write(d, to: fileURL, vault: StateVault.shared)
    }
}

// MARK: - In the feed

/// Your post, in your own feed from the moment you tap Post, while its videos are still being made smaller.
struct OutgoingPostCards: View {
    let circleId: String
    @ObservedObject private var box = PostOutbox.shared

    var body: some View {
        ForEach(box.posts.filter { p in p.targets.contains { $0.circleId == circleId && !$0.done } }.reversed()) { p in
            OutgoingPostCard(post: p)
        }
    }
}

struct OutgoingPostCard: View {
    let post: OutgoingPost
    @ObservedObject private var box = PostOutbox.shared
    @ObservedObject private var profile = ProfileStore.shared
    @ObservedObject private var processing = MediaProcessing.shared
    @ObservedObject private var background = BackgroundPosting.shared
    @State private var askDiscard = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                HavenAvatar(image: profile.avatar, emoji: profile.emoji, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("You").font(.subheadline.weight(.semibold))
                    Text(status).font(.caption).foregroundStyle(post.hold == nil ? Color.secondary : Color.orange)
                        .accessibilityIdentifier("outgoing.status")
                }
                Spacer(minLength: 0)
                Button { askDiscard = true } label: { Image(systemName: "xmark").font(.caption.weight(.semibold)).padding(8) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel(Text("Don't send this post"))
            }
            if !post.body.isEmpty { Text(post.body).fixedSize(horizontal: false, vertical: true) }
            OutgoingMedia(media: post.media, stills: box.stills, progress: progress)
            if post.hold == nil {
                Text(leaving).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else { question }
        }
        .havenCard()
        .accessibilityIdentifier("outgoing.post")
        .confirmationDialog("Don't send this post?", isPresented: $askDiscard, titleVisibility: .visible) {
            Button("Discard post", role: .destructive) { withAnimation(HavenTheme.smooth) { box.discard(post.id) } }
            Button("Keep sending", role: .cancel) {}
        }
    }

    private var status: String {
        switch post.hold {
        case .missing: return String(localized: "Waiting for you")
        case .sensitive: return String(localized: "Waiting for you")
        case nil: return String(localized: "Still sending")
        }
    }

    /// Exactly what happens when they leave now.
    private var leaving: String {
        #if os(iOS)
        return background.continued
            ? String(localized: "You can leave Haven. This keeps going without you.")
            : String(localized: "If you leave now, this may pause until you open Haven again. Nothing gets lost.")
        #else
        return String(localized: "Making it smaller so it loads fast for your friends.")
        #endif
    }

    /// What the strip on the picture says while something is still being made ready.
    private var progress: (line: String, fraction: Double?)? {
        guard post.hold == nil else { return nil }
        let v = processing.videos
        guard post.waiting > 0 else { return (String(localized: "Uploading"), nil) }
        guard v.busy, v.measured else { return (String(localized: "Preparing attachment"), nil) }
        return (v.total > 1 ? String(localized: "Making video \(v.position) of \(v.total) smaller") : String(localized: "Making your video smaller"), v.fraction)
    }

    @ViewBuilder private var question: some View {
        Text(post.hold == .sensitive
             ? "On-device analysis flagged one or more attachments as sensitive. If you send, they'll be blurred for everyone in the circle until each person taps to reveal."
             : "Something you picked couldn't be added. You can send the rest without it.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        HStack {
            if !post.isEmpty {
                Button(post.hold == .sensitive ? "Send anyway" : "Send without it") { box.goOn(post.id) }
                    .buttonStyle(.borderedProminent).tint(HavenTheme.pink)
                    .accessibilityIdentifier("outgoing.goOn")
            }
            Button("Discard post", role: .destructive) { box.discard(post.id) }.buttonStyle(.bordered)
        }
        .font(.caption.weight(.semibold))
    }
}
