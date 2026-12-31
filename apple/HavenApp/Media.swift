import SwiftUI
import AVFoundation
import AVKit
import CoreImage
import CoreLocation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import Photos

/// Save a post's media (photo or video) into the user's Photos library.
@MainActor
enum MediaSaver {
    static func save(_ ref: String) {
        guard let m = MediaStore.shared.item(ref) else { return }
        let imageURL = MediaStore.shared.storagePath(for: ref)
        let kind = m.kind
        let videoURL = m.videoURL
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else { return }
            PHPhotoLibrary.shared().performChanges {
                switch kind {
                case .video:
                    if let url = videoURL { PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: url) }
                case .image:
                    if let url = imageURL {
                        if AnimatedMedia.isGIF(url) { _ = AnimatedMedia.saveGIF(url) } else { PHAssetCreationRequest.creationRequestForAssetFromImage(atFileURL: url) }
                    }
                case .audio, .file:
                    break
                }
            } completionHandler: { _, _ in }
        }
    }
}

#if os(macOS)
/// Native macOS has no `UIVideoEditorController`, so this is a small AVFoundation trimmer:
/// preview the clip, pick a start/end with two sliders, and export the selected range to a new
/// MP4 (handed back via `onTrimmed`). Functional parity with the iOS system trim editor.
struct VideoTrimmer: View {
    let path: String
    var onTrimmed: (URL) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var player = AVPlayer()
    @State private var duration: Double = 0
    @State private var start: Double = 0
    @State private var end: Double = 0
    @State private var exporting = false

    var body: some View {
        VStack(spacing: 16) {
            VideoPlayer(player: player)
                .frame(minWidth: 420, minHeight: 280)
                .cornerRadius(12)

            if duration > 0 {
                VStack(spacing: 10) {
                    HStack {
                        Text("Start \(timeLabel(start))").font(.caption).monospacedDigit()
                        Slider(value: $start, in: 0...duration) { editing in
                            if !editing { if start > end - 0.5 { start = max(0, end - 0.5) }; seek(start) }
                        }
                    }
                    HStack {
                        Text("End \(timeLabel(end))").font(.caption).monospacedDigit()
                        Slider(value: $end, in: 0...duration) { editing in
                            if !editing { if end < start + 0.5 { end = min(duration, start + 0.5) }; seek(end) }
                        }
                    }
                    Text("Trimmed length: \(timeLabel(max(0, end - start)))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            } else {
                ProgressView()
            }

            HStack {
                Button("Cancel") { dismiss() }
                    .buttonStyle(GlassPillButtonStyle())
                Spacer()
                Button(exporting ? "Trimming…" : "Trim") { Task { await export() } }
                    .buttonStyle(BrandButtonStyle())
                    .frame(width: 150)   // the style fills its width; pin the confirm pill's size
                    .keyboardShortcut(.defaultAction)
                    .disabled(exporting || duration == 0)
                    .opacity(exporting || duration == 0 ? 0.5 : 1)
            }
        }
        .padding(20)
        .frame(minWidth: 460)
        .onAppear { load() }
        .onDisappear { player.pause(); player.replaceCurrentItem(with: nil) }   // release decode buffers
    }

    private func load() {
        let url = URL(fileURLWithPath: path)
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        Task {
            let secs = (try? await item.asset.load(.duration).seconds) ?? 0
            await MainActor.run { duration = secs.isFinite ? secs : 0; end = duration }
        }
    }

    private func seek(_ t: Double) {
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func timeLabel(_ t: Double) -> String {
        String(format: "%d:%02d", Int(t) / 60, Int(t) % 60)
    }

    private func export() async {
        guard end > start else { dismiss(); return }
        exporting = true
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let dst = FileManager.default.temporaryDirectory
            .appendingPathComponent("trim_\(UUID().uuidString).mp4")
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            exporting = false; dismiss(); return
        }
        session.outputURL = dst
        session.outputFileType = .mp4
        session.stripIdentifyingMetadata()   // trimmed clips are shared media too
        session.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            duration: CMTime(seconds: end - start, preferredTimescale: 600))
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { c.resume() }
        }
        if session.status == .completed { onTrimmed(dst) }
        exporting = false
        dismiss()
    }
}
#elseif targetEnvironment(macCatalyst)
/// Mac Catalyst has no UIVideoEditorController; trim isn't offered there (canTrim → false).
struct VideoTrimmer: UIViewControllerRepresentable {
    let path: String
    var onTrimmed: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    func makeUIViewController(context: Context) -> UIViewController {
        DispatchQueue.main.async { dismiss() }
        return UIViewController()
    }
    func updateUIViewController(_ vc: UIViewController, context: Context) {}
}
#else
/// The system video trimmer (UIVideoEditorController) wrapped for SwiftUI.
struct VideoTrimmer: UIViewControllerRepresentable {
    let path: String
    var onTrimmed: (URL) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIViewController {
        guard UIVideoEditorController.canEditVideo(atPath: path) else {
            DispatchQueue.main.async { dismiss() }
            return UIViewController()
        }
        let vc = UIVideoEditorController()
        vc.videoPath = path
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ vc: UIViewController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIVideoEditorControllerDelegate {
        let parent: VideoTrimmer
        init(_ parent: VideoTrimmer) { self.parent = parent }
        func videoEditorController(_ editor: UIVideoEditorController, didSaveEditedVideoToPath path: String) {
            parent.onTrimmed(URL(fileURLWithPath: path)); parent.dismiss()
        }
        func videoEditorControllerDidCancel(_ editor: UIVideoEditorController) { parent.dismiss() }
        func videoEditorController(_ editor: UIVideoEditorController, didFailWithError error: Error) { parent.dismiss() }
    }
}
#endif

extension AVAssetExportSession {
    /// Drop identifying metadata — GPS above all — from an exported video. EVERY video export that
    /// produces bytes we share must call this.
    ///
    /// `metadata = []` alone is NOT enough, and that was the actual bug: it governs only the movie's
    /// top-level metadata, while AVFoundation independently copies the source's location into the
    /// output's QuickTime **UserData `loci` box**. Verified with exiftool — an export with
    /// `metadata = []` still carried `UserData:LocationInformation` with the exact capture
    /// coordinates. `metadataItemFilter = .forSharing()` is the knob that actually removes it (it's
    /// Apple's own "safe to hand to someone else" filter: strips location/device/capture identifiers,
    /// keeps benign descriptive tags). Both are set here — the filter does the real work, and the
    /// empty array keeps us from ever propagating movie-level metadata a future filter might allow.
    func stripIdentifyingMetadata() {
        metadata = []
        metadataItemFilter = .forSharing()
    }
}

enum MediaKind: String {
    case image, video, audio, file
    var ext: String {
        switch self {
        case .image: return "jpg"
        case .video: return "mp4"
        case .audio: return "m4a"
        case .file:  return "zip"
        }
    }
    /// The kind is encoded in the ref prefix so a recipient knows how to render it. Matches
    /// `haven-p2p::mediaref::MediaKind::prefix` and Android's `LocalMedia` byte-for-byte.
    var prefix: String {
        switch self {
        case .image: return "img_"
        case .video: return "vid_"
        case .audio: return "aud_"
        case .file:  return "file_"
        }
    }
    /// The kind is encoded in the ref prefix so a recipient knows how to render it.
    init?(ref: String) {
        if ref.hasPrefix("img_") { self = .image }
        else if ref.hasPrefix("vid_") { self = .video }
        else if ref.hasPrefix("aud_") { self = .audio }
        else if ref.hasPrefix("file_") { self = .file }
        else { return nil }
    }
}

/// A piece of attached media held locally. Bytes are persisted to disk (so they
/// survive restarts) and are sealed E2E before they ever leave the device.
struct MediaItem: Identifiable {
    let id: String
    let kind: MediaKind
    let image: PlatformImage?   // the photo, or a video's poster frame
    let videoURL: URL?
}

/// Persistent, content-ref'd media store. Refs encode the kind (img_/vid_/aud_) so a
/// recipient who receives the bytes can reconstruct the item. Files live under
/// Application Support/haven-media so they survive app restarts and updates.
@MainActor
final class MediaStore: ObservableObject {
    static let shared = MediaStore()

    /// Decoded media is held in an NSCache, NOT a plain dictionary — a dictionary held every image ever
    /// viewed at full resolution (~26 MB each at 2560px) forever, which walked the app past the
    /// per-process memory limit and got it jetsam-killed (~3.5 GB OOM). NSCache bounds total decoded
    /// bytes, auto-evicts least-recently-used entries, and dumps everything on a memory warning. The
    /// bytes are always on disk under haven-media, so an eviction just means the next `item(_:)`
    /// re-decodes from the file — cheap, and bounded.
    private final class Boxed { let item: MediaItem; init(_ i: MediaItem) { item = i } }
    private let cache: NSCache<NSString, Boxed> = {
        let c = NSCache<NSString, Boxed>()
        c.totalCostLimit = 96 * 1024 * 1024   // ~96 MB of full-res media resident (the feed uses thumbnails;
                                              // full images are only the zoom viewer), then evict LRU
        return c
    }()
    private func cacheGet(_ ref: String) -> MediaItem? { cache.object(forKey: ref as NSString)?.item }
    private func cachePut(_ ref: String, _ item: MediaItem) {
        cache.setObject(Boxed(item), forKey: ref as NSString, cost: Self.decodedCost(item))
        // Persist the shape as soon as we have pixels (a photo, or a video's poster frame). The NSCache
        // evicts under pressure, but the feed still needs this ref's aspect to lay its card out at the
        // right height on the FIRST pass — otherwise the card resizes when the poster reloads and shoves
        // everything below it down the screen.
        if let s = item.image?.size, s.width > 0, s.height > 0 { recordPixelSize(ref, s) }
    }
    private func cacheRemove(_ ref: String) { cache.removeObject(forKey: ref as NSString) }
    /// Approximate decoded RAM footprint (≈4 bytes/pixel) so NSCache's cost accounting keeps total
    /// resident bytes under the limit. Audio/video shells (no decoded image) are near-free.
    private static func decodedCost(_ item: MediaItem) -> Int {
        guard let s = item.image?.size, s.width > 0, s.height > 0 else { return 4096 }
        return max(4096, Int(s.width * s.height) * 4)
    }
    /// Drop all decoded media from memory (factory reset, or to proactively relieve pressure).
    func clearMemoryCache() { cache.removeAllObjects(); thumbCache.removeAllObjects() }

    // MARK: - Captured location (opt-in)

    /// GPS coords extracted from a picked photo/video at import, kept on-device only. The raw
    /// metadata is stripped from the shared bytes; this coordinate is shared ONLY if the author
    /// flips the per-post "Show location" toggle (then it's reverse-geocoded into a `geo:` pin).
    private var locations: [String: CLLocationCoordinate2D] = [:]
    func setLocation(_ c: CLLocationCoordinate2D, for ref: String) { locations[ref] = c }
    func location(for ref: String) -> CLLocationCoordinate2D? { locations[ref] }
    /// Whether any of these refs carries a captured location (drives the compose toggle's visibility).
    func anyLocated(_ refs: [String]) -> Bool { refs.contains { locations[$0] != nil } }

    /// Pull a GPS coordinate out of raw image bytes (EXIF GPS dictionary), or nil if absent.
    /// `nonisolated` so picker decode queues can read EXIF without hopping to the MainActor.
    nonisolated static func gpsCoordinate(fromImageData data: Data) -> CLLocationCoordinate2D? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
        return gpsCoordinate(fromProperties: props)
    }

    /// The same read, from ImageIO properties already in hand (the picker's file-backed path reads
    /// them once for the pixel size and reuses them here).
    nonisolated static func gpsCoordinate(fromProperties props: [CFString: Any]?) -> CLLocationCoordinate2D? {
        guard let props,
              let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any],
              let lat = gps[kCGImagePropertyGPSLatitude] as? Double,
              let lon = gps[kCGImagePropertyGPSLongitude] as? Double else { return nil }
        let latRef = gps[kCGImagePropertyGPSLatitudeRef] as? String ?? "N"
        let lonRef = gps[kCGImagePropertyGPSLongitudeRef] as? String ?? "E"
        return CLLocationCoordinate2D(latitude: latRef == "S" ? -lat : lat,
                                      longitude: lonRef == "W" ? -lon : lon)
    }

    /// The on-disk media directory. `nonisolated` so the orphan sweep (which walks the whole dir with
    /// FileManager only) can run off the main actor without hopping through the shared instance.
    /// COMPUTED ONCE. This was a `var`, so every access re-ran `FileManager.urls(for:in:)`,
    /// `createDirectory(...)` AND `setAttributes(...)` — two filesystem WRITE syscalls, on the
    /// calling thread, every time anyone asked where media lives.
    ///
    /// `fileURL(_:)` reads it, and `PostCard.body` calls `fileURL`/`hasLocalFile`/`storagePath` per
    /// media ref while rendering. So scrolling the feed issued createDirectory + setAttributes for
    /// every media ref on every body evaluation, on the main thread. A Time Profiler trace of a warm
    /// phone puts `MediaStore.dir`/`storageDir` at ~1400 samples directly under `PostCard.body`,
    /// alongside `fileURL` at 864 — the largest identifiable block of Haven's own code in the trace,
    /// and the reason the back of the phone got hot while browsing.
    ///
    /// The old comment justified the repetition as "re-applied each access so an already-existing
    /// dir gets upgraded too". Once per process launch achieves that upgrade just as well: the
    /// protection class is a property of the directory, not of the caller, and nothing removes it
    /// between accesses. `static let` is lazy and thread-safe, so the first caller still pays for
    /// the create + upgrade and every later caller pays nothing.
    nonisolated static let storageDir: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("haven-media", isDirectory: true)
        // Protect media at rest to match the in-transit E2EE: files created here inherit
        // "until first user authentication" (so the NSE/background can still read), not the weaker
        // process default.
        #if os(iOS)
        try? FileManager.default.createDirectory(
            at: d, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: d.path)
        #else
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        #endif
        // Decrypted media is plaintext at rest: never in a device backup (BackupPolicy).
        BackupPolicy.setExcluded(d, BackupPolicy.excludes(.plaintext, escrowEnabled: AccountStore.backupEscrowEnabled))
        return d
    }()
    private var dir: URL { Self.storageDir }
    private func fileURL(_ ref: String) -> URL? {
        // Refs come from other people's posts: only a well-formed ref may name a file, and the
        // file must land inside the store.
        guard MediaRef.isSafe(ref), let kind = MediaKind(ref: ref) else { return nil }
        return MediaRef.contained(in: dir, "\(ref).\(kind.ext)")
    }

    // MARK: - Content addressing
    //
    // A ref is the sha-256 of the media's PLAINTEXT, so the bytes a relay hands back can be held to
    // account for the ref the signed post named. This store used to mint `img_<UUID()>` — a random
    // name that says nothing about the bytes — and then rendered whatever arrived under it. A relay
    // operator (always an ordinary circle member) could therefore PUT one member's sealed photo at
    // another member's ref and every client would render it: the seal opens, the signature verifies,
    // and nothing ever compared the bytes to the ref. Signing the post but not binding its media
    // meant whoever stored the bytes chose what the post showed.
    //
    // The digest is over the plaintext, not the sealed bytes, because sealing is non-deterministic
    // (fresh key + nonce per seal, recipients vary with the roster) — a ciphertext address would
    // change on every re-seal and differ per device, orphaning the media its own post points at.
    // Plaintext hashing gives one stable address per photo on every platform. This mirrors
    // `haven-p2p::mediaref` exactly, and Android/desktop have minted these same sha-256 refs since
    // they shipped; iOS was the odd one out.

    nonisolated static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Stream a file's digest in 1 MB windows — a 600 MB video must never land in a `Data` whole
    /// (that single allocation is what traps in `__DataStorage.init`).
    nonisolated static func sha256Hex(fileAt url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        var hasher = SHA256()
        // Pool per iteration, around the READ: its buffers are autoreleased, which is what walked a
        // strip loop through the whole file's worth of RAM.
        while let chunk = autoreleasepool(invoking: { try? h.read(upToCount: 1024 * 1024) }), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The ref to publish for these bytes.
    nonisolated static func contentRef(_ kind: MediaKind, _ data: Data) -> String {
        "\(kind.prefix)\(sha256Hex(data))"
    }
    /// The ref to publish for a file already on disk (streamed).
    nonisolated static func contentRef(_ kind: MediaKind, fileAt url: URL) -> String? {
        sha256Hex(fileAt: url).map { "\(kind.prefix)\($0)" }
    }

    /// The ref's unique part with any kind prefix stripped — the content hash. NOT a storage key:
    /// it's kind-blind, so `img_X` and `vid_X` reduce to the same string (`fileURL` keeps the whole
    /// ref, kind included, which is what stops a photo and a video sharing one file).
    nonisolated static func bareId(_ ref: String) -> String {
        for p in ["img_", "vid_", "aud_", "file_", "v:", "i:", "a:"] where ref.hasPrefix(p) {
            return String(ref.dropFirst(p.count))
        }
        return ref
    }

    /// Can bytes be checked against this ref? True only for content addresses. The UUID refs this
    /// store used to mint carry no digest, so there is nothing to check and they are taken on faith
    /// — see `verify`.
    nonisolated static func isVerifiable(_ ref: String) -> Bool {
        guard !isSynthetic(ref) else { return false }
        let id = bareId(ref)
        return id.count == 64 && id.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    /// Do these bytes account for this ref? This is the check that makes a signed post's media
    /// actually its own.
    ///
    /// Legacy refs pass: real posts out there name `img_<uuid>`, there is no digest in them to hold
    /// bytes to, and the only alternative to accepting them is every existing post's media going
    /// blank. That hole is closed by construction — minting is content-addressed now, so the
    /// unverifiable population is exactly what was already minted, and it only shrinks. It also
    /// can't be used to downgrade: the ref comes from the author-signed post, so nobody can swap a
    /// verifiable ref for a legacy-shaped one without the author's key.
    nonisolated static func verify(_ ref: String, _ data: Data) -> Bool {
        guard isVerifiable(ref) else { return true }
        return sha256Hex(data) == bareId(ref)
    }
    /// `verify` for a plaintext file, streamed. An unreadable file under a verifiable ref fails closed.
    nonisolated static func verify(_ ref: String, fileAt url: URL) -> Bool {
        guard isVerifiable(ref) else { return true }
        return sha256Hex(fileAt: url) == bareId(ref)
    }

    /// A scratch file inside the protected media dir, for producing media before its ref is known.
    /// Content addressing inverts the old order: the bytes have to exist before they can be named.
    private func scratchURL(_ ext: String) -> URL {
        dir.appendingPathComponent("mint_\(UUID().uuidString).\(ext)")
    }

    /// Move a just-produced file to its content address and return the ref. The scratch file is
    /// always consumed. An identical file already in place is left alone — same bytes, same ref,
    /// so the put is idempotent (which is the other thing content addressing buys).
    private func adoptProduced(_ kind: MediaKind, from scratch: URL) -> String? {
        guard let ref = Self.contentRef(kind, fileAt: scratch), let dst = fileURL(ref) else {
            try? FileManager.default.removeItem(at: scratch)
            return nil
        }
        if FileManager.default.fileExists(atPath: dst.path) {
            try? FileManager.default.removeItem(at: scratch)
            HeldMediaIndex.shared.insert(dst.lastPathComponent)
            return ref
        }
        do { try FileManager.default.moveItem(at: scratch, to: dst) } catch {
            try? FileManager.default.removeItem(at: scratch)
            return nil
        }
        HeldMediaIndex.shared.insert(dst.lastPathComponent)
        return ref
    }

    /// Total bytes of synced media on disk (the `haven-media` dir), and the file count. Walked lazily
    /// off the caller's thread by the Settings screen so it never blocks. Photos/videos/audio dominate;
    /// the small event log lives elsewhere and isn't counted here.
    nonisolated func diskUsage() -> (bytes: Int64, files: Int) { Self.diskUsageOnDisk() }

    /// Pure directory walk — no MainActor / shared instance required.
    nonisolated static func diskUsageOnDisk() -> (bytes: Int64, files: Int) {
        let fm = FileManager.default
        let dir = storageDir
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey],
                                                       options: [.skipsHiddenFiles]) else { return (0, 0) }
        var total: Int64 = 0
        var count = 0
        for url in items {
            if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                total += Int64(size); count += 1
            }
        }
        return (total, count)
    }

    /// One stored blob on disk, keyed by its on-disk STEM (the ref for `img_`/`vid_`/`aud_` files, the
    /// bare hash for legacy/cross-platform files). Used by the cleanup screen and the local-limit sweep.
    /// Sendable so it crosses off the main actor.
    struct StoredBlob: Sendable, Identifiable {
        var id: String { ref }
        let ref: String        // on-disk stem — a real media ref (kind-prefixed) or a bare content hash
        let bytes: Int64
        let mtime: Date
    }

    /// Every stored media blob with its size + mtime, for the size-sorted cleanup screen and the
    /// local-limit sweep. Skips in-flight scratch (`mint_*`, `incoming_*.part`) and hidden files.
    /// `nonisolated static` so the walk runs off the main actor.
    nonisolated static func storedBlobs() -> [StoredBlob] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: storageDir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]) else { return [] }
        var out: [StoredBlob] = []
        for url in items {
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey])
            if vals?.isDirectory == true { continue }
            let name = url.lastPathComponent
            if name.hasPrefix("mint_") || name.hasPrefix("incoming_") { continue }   // producing / reassembling
            let stem = url.deletingPathExtension().lastPathComponent
            out.append(StoredBlob(ref: stem,
                                  bytes: Int64(vals?.fileSize ?? 0),
                                  mtime: vals?.contentModificationDate ?? .distantPast))
        }
        return out
    }

    /// The client sibling of the relay's retention: evict this device's cached blobs by AGE then SIZE
    /// (oldest first) until under the caps. Unlike the orphan sweep, a blob a live event still
    /// references IS eligible here — it just becomes a re-downloadable placeholder (the caller records
    /// such refs in the evicted set so they aren't auto-refetched). `pinnedStems` (device pins) and
    /// composer-staged/in-flight media (fresh mtime, grace window) are never touched. `inUse` is passed
    /// only to decide which evicted refs to record. Returns freed bytes/files + the referenced refs to
    /// mark evicted (keyed by on-disk stem → last-known size). `nonisolated static` — runs off-main.
    nonisolated static func performLimitSweep(maxDays: Int, maxGB: Int,
                                              pinnedStems: Set<String>, inUse: Set<String>,
                                              graceSeconds: TimeInterval = 48 * 3600,
                                              keepUnreferenced: Bool = false) -> (bytes: Int64, files: Int, evict: [String: Int64]) {
        guard maxDays > 0 || maxGB > 0 else { return (0, 0, [:]) }
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: storageDir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]) else { return (0, 0, [:]) }
        struct Cand { let url: URL; let stem: String; let bytes: Int64; let mtime: Date }
        let freshCutoff = Date().addingTimeInterval(-graceSeconds)
        var cands: [Cand] = []
        var pinnedBytes: Int64 = 0
        for url in items {
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey])
            if vals?.isDirectory == true { continue }
            let name = url.lastPathComponent
            if name.hasPrefix("mint_") || name.hasPrefix("incoming_") || name.hasPrefix(".") { continue }
            let stem = url.deletingPathExtension().lastPathComponent
            let bytes = Int64(vals?.fileSize ?? 0)
            let mtime = vals?.contentModificationDate ?? Date()
            if pinnedStems.contains(stem) { pinnedBytes += bytes; continue }   // device-pinned: never evict
            if mtime > freshCutoff { continue }                               // too fresh to judge
            // History missing: what no post names may be a missing post's only copy. The caps go on
            // working on media a post names, which can be downloaded again.
            if keepUnreferenced, storedStems(for: stem).isDisjoint(with: inUse) { continue }
            cands.append(Cand(url: url, stem: stem, bytes: bytes, mtime: mtime))
        }
        var freed: Int64 = 0, files = 0
        var evict: [String: Int64] = [:]
        var deleted = Set<URL>()
        func remove(_ c: Cand) {
            guard !deleted.contains(c.url) else { return }
            HeldMediaIndex.shared.remove(c.url.lastPathComponent)
            try? fm.removeItem(at: c.url); deleted.insert(c.url)
            freed += c.bytes; files += 1
            if !storedStems(for: c.stem).isDisjoint(with: inUse) { evict[c.stem] = c.bytes }
        }
        if maxDays > 0 {
            let ageCutoff = Date().addingTimeInterval(-Double(maxDays) * 86_400)
            for c in cands where c.mtime < ageCutoff { remove(c) }
        }
        if maxGB > 0 {
            let cap = Int64(maxGB) * 1_000_000_000
            let survivors = cands.filter { !deleted.contains($0.url) }.sorted { $0.mtime < $1.mtime }  // oldest first
            var total = pinnedBytes + survivors.reduce(0) { $0 + $1.bytes }
            var i = 0
            while total > cap, i < survivors.count { remove(survivors[i]); total -= survivors[i].bytes; i += 1 }
        }
        return (freed, files, evict)
    }

    // MARK: - Deletion & GC
    //
    // Blobs never deleted themselves: `purge_expired` drops the EVENTS, but the bytes under
    // haven-media lived forever (and unsent/expired posts left orphans). Deletion is ref-driven —
    // the engine hands back the purged events' media refs, the caller subtracts anything still
    // referenced by a live event in ANY circle, and what's left is removed here.

    /// Every on-disk basename STEM a ref could be stored under. Files here are `<ref>.<ext>` for
    /// kind-prefixed refs; the legacy single-letter schemes normalize onto the modern prefix and the
    /// bare hash is included defensively (other platforms store under it, and refs may arrive either
    /// way). Used both to DELETE a ref's file(s) and to build the sweep's keep-set — one definition,
    /// so the two can't drift.
    nonisolated static func storedStems(for ref: String) -> Set<String> {
        let id = bareId(ref)
        var out: Set<String> = [ref, id]
        if ref.hasPrefix("v:") { out.insert("vid_\(id)") }
        if ref.hasPrefix("i:") { out.insert("img_\(id)") }
        if ref.hasPrefix("a:") { out.insert("aud_\(id)") }
        if ref.hasPrefix("file_") { out.insert("file_\(id)") }
        return out
    }

    /// Remove a ref's blob from disk (every stem × every media ext, so a legacy-schemed duplicate
    /// goes too) and evict its decoded copies from memory. Only call with refs no live event
    /// references — the caller owns the in-use check. Returns the bytes freed.
    @discardableResult
    func delete(_ ref: String) -> Int64 {
        guard !Self.isSynthetic(ref) else { return 0 }
        let fm = FileManager.default
        var freed: Int64 = 0
        for stem in Self.storedStems(for: ref) {
            for ext in ["jpg", "mp4", "m4a", "zip"] {
                let url = dir.appendingPathComponent("\(stem).\(ext)")
                HeldMediaIndex.shared.remove(url.lastPathComponent)
                guard fm.fileExists(atPath: url.path) else { continue }
                if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                    freed += Int64(size)
                }
                try? fm.removeItem(at: url)
            }
        }
        cacheRemove(ref)
        sizeCache.removeValue(forKey: ref)
        // NSCache can't evict by key prefix and the thumb keys are "<ref>@<bucket>" — drop them all;
        // thumbnails re-derive from disk, and deletion is rare (expiry/sweep), not a hot path.
        thumbCache.removeAllObjects()
        return freed
    }

    /// How many media files the store holds, scratch excluded. Directory names only, no stat.
    nonisolated static func storedFileCount() -> Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: storageDir.path)) ?? [])
            .reduce(0) { $0 + (MediaSweepGuard.isScratch($1) ? 0 : 1) }
    }

    /// Delete every file whose stem no live event references (the caller passes the in-use stem set
    /// built from every circle's feed + comments + scheduled posts). A GRACE window skips anything
    /// modified recently: media staged in a composer but not yet posted, an in-flight `incoming_*.part`
    /// reassembly, and a `mint_*` scratch mid-produce all have fresh mtimes and no referencing event
    /// yet — age, not referencedness, is what makes those safe to judge. Static + nonisolated so the
    /// walk runs off the main actor; the caller clears the in-memory caches afterwards.
    ///
    /// `unasked`: nobody pressed anything (the weekly sweep). Then `MediaSweepGuard` decides what may go:
    /// nothing but scratch while this device's history is missing, or when most of the library would go.
    nonisolated static func performOrphanSweep(inUse: Set<String>, graceSeconds: TimeInterval = 48 * 3600,
                                               unasked: Bool = false, historyMissing: Bool = false) -> (bytes: Int64, files: Int) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: storageDir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            // NOT skipsHiddenFiles: the upload seals are `.seal-<ref>.tmp`, and a leading dot meant
            // no sweep in the app ever saw them. One 642 MB seal sat on a device for two days that
            // way. They matter more now that a FAILED upload deliberately keeps its seal so the retry
            // resumes against identical bytes — without a sweep that is an unbounded pile.
            options: []) else { return (0, 0) }
        let cutoff = Date().addingTimeInterval(-graceSeconds)
        var bytes: Int64 = 0
        var files = 0
        var skippedFresh = 0
        var stored = 0
        // Past the grace window with no referencing event anywhere: an orphan. This also retires
        // stale mint_/incoming_ scratch a crash left behind (their stems are never in a feed).
        // Collected first, deleted second: how MANY there are is part of whether any may go.
        var orphans: [String: (url: URL, size: Int64)] = [:]
        for url in items {
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey])
            if vals?.isDirectory == true { continue }
            let name = url.lastPathComponent
            if !MediaSweepGuard.isScratch(name) { stored += 1 }
            if let m = vals?.contentModificationDate, m > cutoff { skippedFresh += 1; continue }   // too fresh to judge
            if inUse.contains(url.deletingPathExtension().lastPathComponent) { continue }
            orphans[name] = (url, Int64(vals?.fileSize ?? 0))
        }
        let going = MediaSweepGuard.deletable(orphans: Array(orphans.keys), stored: stored,
                                              unasked: unasked, historyMissing: historyMissing)
        if going.count < orphans.count {
            HavenLog.sync("media GC: kept \(orphans.count - going.count) of \(stored) that no post names "
                + (historyMissing ? "(this device's history is missing)" : "(too many at once to be housekeeping)"))
        }
        for name in going {
            guard let o = orphans[name] else { continue }
            bytes += o.size
            files += 1
            HeldMediaIndex.shared.remove(name)
            try? fm.removeItem(at: o.url)
        }
        // SAY WHY A SWEEP FOUND NOTHING. A zero result was indistinguishable from a sweep that never
        // looked, which is exactly how a 48h grace hid gigabytes of orphans behind "Nothing to clean
        // up" for two rounds — the bytes were three hours old and every one was skipped as too fresh.
        HavenLog.sync("media GC: freed \(files), skipped \(skippedFresh) newer than "
            + "\(Int(graceSeconds / 3600))h, \(inUse.count) refs in use")
        return (bytes, files)
    }

    /// Reclaim leaked produce/reassembly scratch promptly. A `mint_*` (media being sealed for upload)
    /// or `incoming_*.part` (chunks being reassembled) is deleted on the normal path, but an
    /// interrupted operation orphans it: the app killed mid-export of a big video, or a download that
    /// keeps failing to reassemble — and each failed reassembly ATTEMPT mints a fresh `incoming_<uuid>`,
    /// so they accumulate. Nothing removes them promptly — the orphan sweep is weekly with a 48h grace,
    /// and the cleanup screen hides scratch entirely — so they surface as gigabytes of unaccountable
    /// used space (`diskUsage` counts them; `storedBlobs`/Manage-media does not). Anything WRITTEN in
    /// the last `grace` may be a live operation and is left alone; scratch stems are UUIDs, never a real
    /// ref, so no feed scan is needed. Cheap — safe to run at every launch.
    @discardableResult
    nonisolated static func sweepStaleScratch(grace: TimeInterval = 3600) -> (bytes: Int64, files: Int) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: storageDir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]) else { return (0, 0) }
        let cutoff = Date().addingTimeInterval(-grace)
        // Partials belonging to a RESUMABLE transfer are spared: they are 99%-complete downloads
        // waiting for the rest, not leaked scratch. Deleting them was the second half of why large
        // media never arrived — the transfer survived the relaunch in principle, and then this sweep
        // threw the bytes away. Spared until abandoned (no progress in `ReassemblyStore.expiry`),
        // after which they expire here so they can't accumulate either.
        let live = ReassemblyStore.liveParts()
        let abandoned = Date().timeIntervalSince1970 - ReassemblyStore.expiry
        var bytes: Int64 = 0
        var files = 0
        for url in items {
            let name = url.lastPathComponent
            // `.seal-` gets a much longer grace than produce/reassembly scratch: a seal is kept ON
            // PURPOSE between upload attempts (see SharedStore.backup), and `backup` itself remakes
            // one older than 24h. Reclaim past that, so an abandoned upload can't hoard its seal.
            let isSeal = name.hasPrefix(".seal-")
            guard isSeal || name.hasPrefix("mint_") || name.hasPrefix("incoming_") else { continue }
            if isSeal {
                let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                if let m = vals?.contentModificationDate, Date().timeIntervalSince(m) < 24 * 3600 { continue }
                bytes += Int64(vals?.fileSize ?? 0)
                files += 1
                try? fm.removeItem(at: url)
                continue
            }
            if let progressed = live[name], progressed > abandoned { continue }   // live reassembly
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            if let m = vals?.contentModificationDate, m > cutoff { continue }   // still being written
            bytes += Int64(vals?.fileSize ?? 0)
            files += 1
            try? fm.removeItem(at: url)
        }
        return (bytes, files)
    }

    /// `forceOptimize` ignores the circle's auto-optimize setting. Used by the re-optimize run, whose
    /// entire premise is that the setting was OFF (or the old encoder was in place) when these bytes
    /// were first shared — honouring it there would make the button a no-op for exactly the media it
    /// exists to fix.
    @discardableResult
    func addImage(_ image: PlatformImage, forceOptimize: Bool = false) -> String {
        // Optimize: downscale very large photos + compress, so they're light to send —
        // but keep it high-res (longest edge up to 2560, well above 1080p).
        let optimize = forceOptimize || CircleSettingsStore.shared.autoOptimize(FeedStore.shared.activeCircleId)
        // Bake EXIF orientation into the pixels: Android's BitmapFactory ignores the orientation tag,
        // so a portrait iPhone photo arrives sideways unless we normalize it to .up here.
        // Auto-optimize → 2048px JPEG @ 70% (small + universally compatible). Off → original quality.
        let img = Self.normalizedUp(optimize ? Self.downscale(image, maxDimension: Self.optimizedImageMaxDimension) : image)
        let quality: CGFloat = optimize ? Self.optimizedImageQuality : 0.95
        // The ref is minted from the ENCODED bytes we actually store and send — the same bytes a
        // recipient will hash — so it has to be produced before the ref exists.
        guard let data = img.jpegData(compressionQuality: quality) else {
            // No bytes, no content address. Keep the old shape (a ref is always returned) but make
            // it obviously kind-tagged and unfetchable rather than minting a bogus address.
            return "img_\(UUID().uuidString)"
        }
        let ref = Self.contentRef(.image, data)
        if let url = fileURL(ref) { try? data.write(to: url, options: .atomic) }
        cachePut(ref, MediaItem(id: ref, kind: .image, image: img, videoURL: nil))
        // Mint the tiny thumb companion (~256px, ≤32KB) for photos worth one: recipients render it
        // blurred behind the loading placeholder long before the full bytes land. The pairing
        // marker (`thumb:<ref>:<thumbRef>`) joins the SIGNED media list at post time — see
        // FeedStore.withThumbMarkers — so old clients simply ignore it (synthetic scheme).
        if data.count > 64 * 1024 { mintThumbCompanion(for: ref, from: img) }
        // A preview is worth minting as soon as the picture is meaningfully bigger than one. The
        // thumb's 64 KB threshold is unrelated to this tier and left alone; tying the preview to it
        // meant a 40 KB photo — far too big for a satellite pass — silently got no preview and so
        // could not cross at all.
        if data.count > PreviewCodec.maxBytes * 2 {
            mintPreviewCompanion(for: ref, from: img)
        }
        return ref
    }

    // MARK: - Off-main image preparation (the Photos picker path)

    /// Everything `addImage` computes — the stored JPEG, its content address, the decoded picture, the
    /// thumb + preview companions and the EXIF GPS — produced OFF the main thread from the picked
    /// file. `addImage` takes an already-decoded `PlatformImage`, which for a 48 MP photo meant ~190 MB
    /// of pixels decoded on the picker's completion, then redrawn (orientation), downscaled, JPEG-encoded,
    /// thumbed and AVIF-encoded, all on the main thread, one photo after another. Seven ProRAW frames
    /// froze the composer for the duration and left the phone hot for minutes afterwards.
    ///
    /// Here ImageIO decodes straight to the target size (`kCGImageSourceThumbnailMaxPixelSize`): a JPEG
    /// decodes at 1/2–1/8 scale and never materializes the full frame, a HEIC/DNG decodes once and
    /// scales inside ImageIO. Orientation is baked by `kCGImageSourceCreateThumbnailWithTransform`, so
    /// the result is always `.up` — the same promise `normalizedUp` makes for Android's sake.
    struct PreparedImage: @unchecked Sendable {   // PlatformImage is a reference type; built here, read on main
        let ref: String
        /// What is stored and sent: a JPEG, or an animated picture with all its frames.
        let jpeg: Data
        let image: PlatformImage
        let thumb: Data?
        let preview: Data?
        let location: CLLocationCoordinate2D?
        let pixelSize: CGSize
    }

    nonisolated static func prepareImage(fileURL: URL, optimize: Bool, highQuality: Bool = false) -> PreparedImage? {
        guard let src = CGImageSourceCreateWithURL(fileURL as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        guard CGImageSourceGetCount(src) > 1, let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe)
        else { return prepareImage(source: src, optimize: optimize, highQuality: highQuality) }
        return prepareImage(data: data, optimize: optimize, highQuality: highQuality)
    }

    nonisolated static func prepareImage(data: Data, optimize: Bool, highQuality: Bool = false) -> PreparedImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        // A GIF goes on moving, whatever becomes of its size: made a JPEG, it would be its first frame.
        var moving: Data?
        switch AnimatedMedia.ready(data, smaller: optimize, highQuality: highQuality && PlusTier.highQualityAllowed(entitled: PlusStore.entitledSnapshot)) {
        case .still: break
        case .moving(let made): moving = made
        case .tooLarge: moving = data
        }
        return prepareImage(source: src, optimize: optimize, highQuality: highQuality, moving: moving)
    }

    nonisolated static func prepareImage(source src: CGImageSource, optimize: Bool, highQuality: Bool = false, moving: Data? = nil) -> PreparedImage? {
        guard CGImageSourceGetCount(src) > 0 else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let w = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let h = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        let longest = max(w, h)
        var opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,   // never the embedded (tiny) EXIF thumb
            kCGImageSourceCreateThumbnailWithTransform: true,     // bake EXIF orientation into the pixels
            kCGImageSourceShouldCacheImmediately: true,
        ]
        // Auto-optimize → longest edge at the target. Off → the source's own size (ImageIO needs an
        // explicit ceiling to keep the transform; without one it caps at a small default).
        // Plus's per-post higher-quality mode raises the optimize target (composer opt-in; never read on receive).
        let hq = highQuality && PlusTier.highQualityAllowed(entitled: PlusStore.entitledSnapshot)
        let target = Double(hq ? PlusTier.highQualityImageMaxDimension : MediaOptimizationTarget.imageMaxDimension)
        let ceiling = optimize ? min(longest > 0 ? longest : target, target)
                               : longest
        if ceiling > 0 { opts[kCGImageSourceThumbnailMaxPixelSize] = Int(ceiling.rounded(.up)) }
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        if let moving {      // no companions, like every animated picture (`addAnimatedImage`)
            return PreparedImage(ref: contentRef(.image, moving), jpeg: moving, image: PlatformImage(cgImage: cg), thumb: nil, preview: nil,
                                 location: gpsCoordinate(fromProperties: props), pixelSize: CGSize(width: cg.width, height: cg.height))
        }
        let quality = optimize ? (hq ? PlusTier.highQualityImageQuality : MediaOptimizationTarget.imageQuality) : 0.95
        guard let jpeg = encodeJPEG(cg, quality: quality) else { return nil }
        let ref = contentRef(.image, jpeg)
        // Same thresholds as `addImage` — the companions are a property of the stored bytes.
        let thumb = jpeg.count > 64 * 1024 ? encodeThumbCompanion(fromJPEG: jpeg) : nil
        let preview = jpeg.count > PreviewCodec.maxBytes * 2 ? PreviewCodec.encode(cg) : nil
        return PreparedImage(ref: ref, jpeg: jpeg, image: PlatformImage(cgImage: cg),
                             thumb: thumb, preview: preview,
                             location: gpsCoordinate(fromProperties: props),
                             pixelSize: CGSize(width: cg.width, height: cg.height))
    }

    /// JPEG via ImageIO (no UIKit/AppKit drawing), safe on any thread.
    nonisolated static func encodeJPEG(_ image: CGImage, quality: CGFloat) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// The ≤32 KB, ~256 px thumb companion, cut from the ALREADY-ENCODED JPEG so it is exactly what
    /// `mintThumbCompanion` would produce from the stored picture — decoded at 256 px by ImageIO, so
    /// it costs a few milliseconds whatever the source was.
    nonisolated static func encodeThumbCompanion(fromJPEG jpeg: Data) -> Data? {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let small = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 256,
              ] as CFDictionary)
        else { return nil }
        return encodeThumbCompanion(from: small)
    }

    private nonisolated static func encodeThumbCompanion(from small: CGImage) -> Data? {
        var quality: CGFloat = 0.6
        guard var data = encodeJPEG(small, quality: quality) else { return nil }
        while data.count > 32 * 1024, quality > 0.25 {
            quality -= 0.15
            guard let d = encodeJPEG(small, quality: quality) else { break }
            data = d
        }
        return data.count <= 48 * 1024 ? data : nil
    }

    /// Land a prepared image: write the bytes, remember the picture, register its companions and
    /// its location. Cheap — a couple of ~MB atomic writes — which is all the main actor should pay
    /// per picked photo. Idempotent on the ref (same bytes, same address).
    @discardableResult
    func adopt(_ p: PreparedImage) -> String {
        if let url = fileURL(p.ref), !FileManager.default.fileExists(atPath: url.path) {
            try? p.jpeg.write(to: url, options: .atomic)
        }
        cachePut(p.ref, MediaItem(id: p.ref, kind: .image, image: p.image, videoURL: nil))
        if let t = p.thumb { registerThumbCompanion(for: p.ref, data: t) }
        if let v = p.preview { registerPreviewCompanion(for: p.ref, data: v) }
        if let c = p.location { setLocation(c, for: p.ref) }
        return p.ref
    }

    // MARK: - Animated images (GIF / animated WebP / APNG)

    /// Store an animated image's ORIGINAL bytes as a normal `img_` media ref — no re-encode, no
    /// companions: a JPEG pass would flatten it to its first frame. The same blob is sealed, backed
    /// up and fetched like any photo, so every other platform just sees an image whose bytes happen
    /// to be animated. Hashing + the write run off the main actor. Nil when the bytes are empty.
    func addAnimatedImage(data: Data) async -> String? {
        guard !data.isEmpty else { return nil }
        let ref = await Task.detached(priority: .userInitiated) { Self.contentRef(.image, data) }.value
        if has(ref) { return ref }
        guard await storeAsync(ref, data) else { return nil }
        return ref
    }

    // MARK: - Thumb companions (compose-time tiny previews — see MediaVariants `thumb:`)

    private static let thumbCompanionKey = "haven.media.thumbCompanions"
    private var thumbCompanions: [String: String] = {
        (SpilledDefaults.shared.dictionary(forKey: MediaStore.thumbCompanionKey) as? [String: String]) ?? [:]
    }()

    /// The thumb companion ref minted for a photo at compose time, if one exists.
    func thumbCompanion(_ ref: String) -> String? { thumbCompanions[ref] }

    // MARK: - The 512px AVIF preview tier (docs/PREVIEW-TIER-DESIGN.md)

    private static let previewCompanionKey = "haven.media.previewCompanions"
    private var previewCompanions: [String: String] = {
        (SpilledDefaults.shared.dictionary(forKey: MediaStore.previewCompanionKey) as? [String: String]) ?? [:]
    }()

    /// The 512px AVIF preview minted for a photo at attach time, if one exists.
    func previewCompanion(_ ref: String) -> String? { previewCompanions[ref] }

    /// True when `ref` IS a preview (rather than something that has one).
    ///
    /// Used by the upload queue to decide what may cross an ultra-constrained link. Only covers
    /// previews this device minted, which is exactly right: a device only ever uploads its own
    /// authored media.
    func isPreviewRef(_ ref: String) -> Bool { previewRefs.contains(ref) }

    /// May this blob cross an ultra-constrained link?
    ///
    /// A preview always may. So does anything ALREADY within the preview budget — a small picture is
    /// its own preview, and no preview is minted for one. Without this a 5 KB photo had nothing
    /// small enough to send and so sent nothing at all, which is the opposite of the intent: the
    /// tier exists to get a picture through, and that one already fits.
    func maySendOnUltraConstrained(_ ref: String) -> Bool {
        if previewRefs.contains(ref) { return true }
        guard let url = fileURL(ref),
              let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int
        else { return false }
        return size <= PreviewCodec.maxBytes
    }

    /// Reverse index of `previewCompanions`, kept in step on every mint. A `contains` on a Set
    /// rather than a linear scan of the dictionary's values, because the upload queue asks this for
    /// every job in every pass.
    private var previewRefs: Set<String> = {
        let map = (SpilledDefaults.shared.dictionary(forKey: MediaStore.previewCompanionKey) as? [String: String]) ?? [:]
        return Set(map.values)
    }()

    /// Encode + store the ≤8KB, 512px AVIF preview for `ref` and remember the pairing.
    ///
    /// This is the only media that will cross a satellite link, so it is minted at ATTACH time —
    /// before anyone knows what network the post will eventually go out on. Skipped silently when
    /// the encoder cannot fit the budget; "no preview for this item" is a valid answer and must
    /// never be read as permission to send the full media on a constrained link.
    ///
    /// **Storage note:** the ref uses the ordinary `.image` kind, so every existing path — content
    /// addressing, relay upload, eviction, the blob allow-list — treats it as the image it is. That
    /// means the bytes land at `<ref>.jpg` while actually being AVIF. Deliberate: every consumer
    /// sniffs the container (ImageIO on Apple, avif-coder on Android, the webview's own decoder on
    /// desktop) rather than trusting the extension, and inventing a new MediaKind would mean
    /// teaching every prefix check in the codebase about it for no functional gain.
    private func mintPreviewCompanion(for ref: String, from image: PlatformImage) {
        // SELF-HEAL. Skipping whenever a pairing exists made a phantom permanent: if the blob is
        // gone — a failed write, an eviction, a half-restored container — the map still names it, the
        // mint is skipped forever, and `withPreviewMarkers` silently emits no marker because its
        // `has` check fails. That photo can then NEVER carry a preview again, which is exactly what
        // stranded the mac stub: the same phantom pairing survived every fleet wipe (the companion
        // maps live in Preferences, which the wipe does not clear) and its posts shipped with
        // markers: [] run after run.
        if let existing = previewCompanions[ref], has(existing) { return }
        guard let data = PreviewCodec.encode(image) else { return }
        registerPreviewCompanion(for: ref, data: data)
    }

    /// Store already-encoded preview bytes for `ref` and remember the pairing (the off-main picker
    /// path encodes on its own queue and hands the bytes here).
    private func registerPreviewCompanion(for ref: String, data: Data) {
        if let existing = previewCompanions[ref], has(existing) { return }
        let previewRef = Self.contentRef(.image, data)
        // Record the pairing ONLY if the bytes actually landed. `try?` + an unconditional map write
        // produces a phantom companion: the map names a blob that does not exist, `withPreviewMarkers`
        // then correctly refuses to emit a marker (its `has` check fails), and the post ships with no
        // preview at all — silently. Observed on the mac stub, whose posts carried `markers: []` while
        // its companion maps held a perfectly-formed pairing.
        guard let previewURL = fileURL(previewRef) else { return }
        do { try data.write(to: previewURL, options: .atomic) } catch {
            HavenLog.net("preview companion write FAILED for \(ref.prefix(12)): \(error.localizedDescription)")
            return
        }
        previewCompanions[ref] = previewRef
        previewRefs.insert(previewRef)
        if previewCompanions.count > 2000 {   // same bound as thumbs: pairings matter until sealed
            previewCompanions = Dictionary(uniqueKeysWithValues: Array(previewCompanions.suffix(1000)))
            previewRefs = Set(previewCompanions.values)
        }
        SpilledDefaults.shared.set(previewCompanions, forKey: Self.previewCompanionKey)
    }

    /// Encode + store a ≤32KB, ~256px JPEG companion for `ref` and remember the pairing. Skipped
    /// silently when the encode can't get small enough — a "thumb" that isn't tiny is just waste.
    private func mintThumbCompanion(for ref: String, from image: PlatformImage) {
        // Same self-heal as the preview path: a pairing whose blob is gone must be re-minted, not
        // treated as proof the work was already done.
        if let existing = thumbCompanions[ref], has(existing) { return }
        let small = Self.downscale(image, maxDimension: 256)
        var quality: CGFloat = 0.6
        guard var data = small.jpegData(compressionQuality: quality) else { return }
        while data.count > 32 * 1024, quality > 0.25 {
            quality -= 0.15
            guard let d = small.jpegData(compressionQuality: quality) else { break }
            data = d
        }
        guard data.count <= 48 * 1024 else { return }
        registerThumbCompanion(for: ref, data: data)
    }

    /// Store already-encoded thumb bytes for `ref` and remember the pairing.
    private func registerThumbCompanion(for ref: String, data: Data) {
        if let existing = thumbCompanions[ref], has(existing) { return }
        let thumbRef = Self.contentRef(.image, data)
        // Same hazard as the preview path above: a swallowed write left the map naming a blob that
        // was never stored, so the post lost its thumb marker with no error anywhere.
        guard let thumbURL = fileURL(thumbRef) else { return }
        do { try data.write(to: thumbURL, options: .atomic) } catch {
            HavenLog.net("thumb companion write FAILED for \(ref.prefix(12)): \(error.localizedDescription)")
            return
        }
        thumbCompanions[ref] = thumbRef
        if thumbCompanions.count > 2000 {   // bound: old pairings only matter until the post is sealed
            thumbCompanions = Dictionary(uniqueKeysWithValues: Array(thumbCompanions.suffix(1000)))
        }
        SpilledDefaults.shared.set(thumbCompanions, forKey: Self.thumbCompanionKey)
    }

    /// Async because optimizing transcodes the video (AVAssetExportSession). Without
    /// this, full-size originals (often 50–200MB) are too big to seal + send P2P.
    ///
    /// `forceOptimize` is the re-optimize run re-driving media it ALREADY shared through this exact
    /// path — same encoder, same fallback ladder, same content-addressing. One implementation, so a
    /// future change to how Haven compresses automatically reaches old media too.
    ///
    /// Always cuts a poster still (uploaded as a separate `img_` so super-data-saver clients can
    /// render the card without the video bytes). When auto-optimize is on (default) the playable
    /// ref is the compressed copy; when the user also wants the camera original (`sendOriginal` or
    /// auto-optimize OFF), that rides alongside as an `orig:` companion — see `MediaVariants`.
    @discardableResult
    func addVideo(url src: URL, forceOptimize: Bool = false) async -> String {
        let bundle = await prepareVideo(url: src, forceOptimize: forceOptimize)
        return bundle.videoRef
    }

    /// Full video attach result: playable ref + optional poster/original + the media-array slice
    /// (including synthetic markers) a post or DM should publish. Prefer this over `addVideo` at
    /// compose time so the poster and original companions actually leave the device.
    struct PreparedVideo: Sendable {
        /// Playable optimized (or passthrough) video ref. Empty when the clip was refused.
        let videoRef: String
        let posterRef: String?
        let originalRef: String?
        /// Ready-to-append media list: poster, video, original, and the synthetic pairing markers.
        let mediaRefs: [String]
        var isEmpty: Bool { videoRef.isEmpty }
    }

    /// Encode + poster + optional original for a freshly attached video. See `addVideo` for the
    /// encoder ladder; this is the compose-time entry point that returns everything the post needs.
    /// `quiet`: nobody asked for this one just now, so no composer says that it is preparing a video.
    /// `highQuality`: Haven Plus's finer look, chosen for this post (never read on receive).
    /// `work`: where the finished pieces of a long video are kept, so that a second call goes on from them.
    /// `orNothing`: what is there already is better than a copy that could not be made small: then this is empty.
    /// `stop`: set when its author takes it back. Then nothing comes of it, and nobody is asked anything.
    func prepareVideo(url src: URL, forceOptimize: Bool = false, highQuality: Bool = false,
                      alsoOriginal: Bool? = nil, quiet: Bool = false, orNothing: Bool = false, work kept: URL? = nil, stop: StopFlag? = nil,
                      turn: UUID = UUID()) async -> PreparedVideo {
        let empty = PreparedVideo(videoRef: "", posterRef: nil, originalRef: nil, mediaRefs: [])
        // Transcode into scratch first: the ref is the digest of the FINAL bytes, so it can only be
        // known once the export has produced them.
        let scratch = scratchURL("mp4")
        try? FileManager.default.removeItem(at: scratch)
        var ok = false
        // Tell the UI something is happening. Attaching a video takes tens of seconds; without this
        // the composer sits blank and "working on it" is indistinguishable from "it didn't take".
        if !quiet { MediaProcessing.shared.begin("video") }
        defer { if !quiet { MediaProcessing.shared.end("video", turn) } }
        // HARD LIMIT first: no amount of encoding makes a feature film reasonable to hand a circle,
        // and every member pays to store and move whatever this produces.
        //
        // Not applied when re-optimizing: that clip is ALREADY shared and already costing the circle
        // its full size. Refusing to shrink it because it is long leaves everyone paying the larger
        // bill — the limit governs what you may newly hand a circle, not what you may improve.
        if !forceOptimize, let dur = try? await AVURLAsset(url: src).load(.duration) {
            if dur.seconds > Self.maxVideoSeconds {
                HavenLog.sync("video add: REJECTED — \(Int(dur.seconds))s exceeds the \(Int(Self.maxVideoSeconds))s limit")
                return empty
            }
            // Haven Plus: the composer rule for how long a clip YOU attach may be. Receiving is never checked.
            let allowed = await MainActor.run { PlusTier.mediaLimit(entitled: PlusStore.shared.entitled) }
            if dur.seconds > allowed {
                HavenLog.sync("video add: not attached — \(Int(dur.seconds))s is over the \(Int(allowed))s free limit")
                await MainActor.run { PlusStore.shared.present(.mediaLength) }
                return empty
            }
        }
        // Something being posted may be compressed off screen too, in pieces. Tidying up old posts waits for the app.
        let posting = !forceOptimize && !quiet
        let work = kept ?? (posting ? FileManager.default.temporaryDirectory.appendingPathComponent("pieces-\(UUID().uuidString)") : nil)
        defer { if kept == nil, let work { try? FileManager.default.removeItem(at: work) } }
        let wantOptimize = forceOptimize || CircleSettingsStore.shared.autoOptimize(FeedStore.shared.activeCircleId)
        // Always try to produce an optimized playable when possible. Auto-optimize OFF used to skip
        // the encoder entirely and ship the camera file as the only ref — recipients on data saver
        // then had no small copy, and "show original" had nothing to distinguish. Now the small copy
        // is the playable ref; the camera file rides as an optional companion.
        // Our own H.264 first — the only path that keeps to a SIZE. The preset
        // exports below cap dimensions and choose their own (much higher) bitrate, so they stay as
        // fallbacks for anything AVAssetWriter can't handle rather than the normal route.
        //
        // One video at a time: see `PreparationTurn`. The user's own pick goes before a clean-up of old posts.
        //
        // The whole ladder runs again when it was cut short or failed (`VideoShrink`); a camera file no longer goes
        // out in its place without a word.
        let inBytes = (try? src.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let seconds = (try? await AVURLAsset(url: src).load(.duration).seconds) ?? 0
        var encoded: VideoEncoder.Encoded?
        var chosen = false
        let look: VideoEncoderTargets.Look = highQuality && PlusTier.highQualityAllowed(entitled: PlusStore.entitledSnapshot) ? .high : .standard
        // Its sound right away, while whoever picked it is still looking: off screen iOS may not let us have it.
        if let work { Task { _ = await VideoEncoder.sound(of: src, in: work, stop: stop) } }
        shrinking: while true {
            await PreparationTurn.video.take(first: !forceOptimize)
            if !quiet { MediaProcessing.shared.started(turn) }
            ok = await VideoShrink.untilSmall(interruptions: { AppPresence.shared.timesLeft + BackgroundPosting.shared.turnedDown },
                                              untilOpen: { posting ? await BackgroundPosting.shared.untilMayEncode() : await AppPresence.shared.untilOpen() },
                                              stopped: { stop?.isSet == true }) {
                encoded = nil
                return await self.shrink(src, to: scratch, look: look, turn: turn, work: work, stop: stop, keep: { encoded = $0 })
            }
            await PreparationTurn.video.give()
            if stop?.isSet == true {
                try? FileManager.default.removeItem(at: scratch)
                HavenLog.sync("video add: taken back by its author")
                return empty
            }
            // Re-optimizing and imports have a file that is already shared, or nobody watching: as before.
            if ok || !wantOptimize || forceOptimize || VideoShrink.fineAsItIs(bytes: inBytes, seconds: seconds) { break }
            HavenLog.sync("video add: could not be made smaller, asking (\(inBytes / 1_048_576)MB, \(Int(seconds))s)")
            switch await Self.askAboutFullSize(inBytes) {
            case .tryAgain: continue shrinking
            case .fullSize: chosen = true; break shrinking
            case .leaveOut: try? FileManager.default.removeItem(at: scratch); return empty
            }
        }
        if !ok, orNothing {
            HavenLog.sync("video add: could not be made smaller, left as it was (\(inBytes / 1_048_576)MB, \(Int(seconds))s)")
            try? FileManager.default.removeItem(at: scratch)
            return empty
        }
        // Encoder failed entirely: share in the ORIGINAL format + quality (no transcode). Still do a
        // lossless passthrough remux to strip GPS/device metadata AND move the moov atom to the front
        // (faststart), so playback starts fast — neither changes the codec or quality.
        if !ok {
            try? FileManager.default.removeItem(at: scratch)
            ok = await Self.stripVideoMetadata(src, to: scratch)
        }
        // LAST RESORT — raw bytes, metadata and all. Only reachable when BOTH exports above failed,
        // i.e. AVFoundation can't export the asset at all; the alternative is a post whose video is
        // simply missing. This is the one path that can still carry the source's GPS, so it stays a
        // fallback and must never become the ordinary route.
        if !ok {
            try? FileManager.default.removeItem(at: scratch)
            try? FileManager.default.copyItem(at: src, to: scratch)
        }
        guard let ref = adoptProduced(.video, from: scratch), let dst = fileURL(ref) else {
            // A ref minted from a UUID rather than the bytes names a file that does not exist. The post
            // that carries it can never upload (nothing to send), never render (no video), and pins its
            // upload indicator forever — a ghost post that looks like a stuck transfer.
            HavenLog.sync("video add: export produced NOTHING addressable — this post will have no playable video")
            return empty
        }
        if chosen { VideoShrink.keepFullSize(ref) }
        // What actually shipped. Auto-optimize failing quietly and passing the original through is the
        // difference between a 20 MB upload and a 600 MB one, and until now nothing recorded which
        // happened — the only visible symptom was an upload that never finished.
        let outBytes = (try? dst.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        HavenLog.sync("video add: optimize=\(wantOptimize) \(inBytes / 1_048_576)MB → \(outBytes / 1_048_576)MB ref=\(ref.prefix(12))")
        // Prefer the frame the ENCODER already had. Re-decoding the file we just wrote is the step
        // that fails on device (see posterAsync): the app's video decode sessions are spoken for, so
        // AVAssetImageGenerator is refused for a file that is perfectly intact. The encoder tapped a
        // frame on its way past at no cost. Fall back to the generator for the paths that did not
        // run the encoder at all (passthrough remux, raw copy).
        var posterImage = encoded?.poster.map { PlatformImage(cgImage: $0) }
        if posterImage == nil { posterImage = await Self.posterAsync(for: dst) }
        cachePut(ref, MediaItem(id: ref, kind: .video, image: posterImage, videoURL: dst))

        // Always cut a poster JPEG from the playable file and store it as its own content-addressed
        // image. Super data saver (and Places) can then render the still without downloading the
        // video; the marker ties them together for "which poster goes with this video".
        var posterRef: String? = nil
        if let posterImage {
            posterRef = addImage(posterImage, forceOptimize: true)
        }

        // Keep the camera original when the user asked for it, or when auto-optimize is off (they
        // explicitly want the pristine file available). Strip metadata first so GPS never rides
        // along. Skip when the "optimized" ref is already the same bytes (encode failed → passthrough).
        let wantOriginal = alsoOriginal
            ?? ((SettingsStore.shared.sendOriginal && PlusStore.entitledSnapshot) || !wantOptimize)
        var originalRef: String? = nil
        if wantOriginal, !forceOptimize {
            let origScratch = scratchURL("mp4")
            try? FileManager.default.removeItem(at: origScratch)
            var origOk = await Self.stripVideoMetadata(src, to: origScratch)
            if !origOk {
                try? FileManager.default.removeItem(at: origScratch)
                try? FileManager.default.copyItem(at: src, to: origScratch)
                origOk = FileManager.default.fileExists(atPath: origScratch.path)
            }
            if origOk, let oRef = adoptProduced(.video, from: origScratch), oRef != ref,
               let oDst = fileURL(oRef) {
                cachePut(oRef, MediaItem(id: oRef, kind: .video, image: Self.poster(for: oDst), videoURL: oDst))
                originalRef = oRef
                HavenLog.sync("video add: original companion ref=\(oRef.prefix(12))")
            } else {
                try? FileManager.default.removeItem(at: origScratch)
            }
        }

        let mediaRefs = MediaVariants.composeVideoMedia(poster: posterRef, optimized: ref, original: originalRef)
        return PreparedVideo(videoRef: ref, posterRef: posterRef, originalRef: originalRef, mediaRefs: mediaRefs)
    }

    #if DEBUG
    /// Hosted tests: a phone whose encoder is taken away. Called before each step, false fails it.
    static var testEncoder: (@MainActor () async -> Bool)?
    #endif

    /// One go at making `src` small: at our own bitrate, then the two system exports.
    private func shrink(_ src: URL, to scratch: URL, look: VideoEncoderTargets.Look, turn: UUID, work: URL?, stop: StopFlag?,
                        keep: (VideoEncoder.Encoded?) -> Void) async -> Bool {
        #if DEBUG
        if let gate = Self.testEncoder, await !gate() { return false }
        #endif
        try? FileManager.default.removeItem(at: scratch)
        let tell: @Sendable (Double, Int) -> Void = { done, pass in
            Task { @MainActor in MediaProcessing.shared.report(done, pass: pass, of: turn) }
        }
        let posting = BackgroundPosting.shared, left = AppPresence.shared.timesLeft
        VideoEncoder.note = { HavenLog.sync($0) }
        var done: VideoEncoder.Encoded?
        if let work {
            // Never the graphics chip, on screen either: no iPhone lets it work off screen, and a video whose parts were made
            // both ways need not go together again.
            done = await VideoEncoder.encodeInPieces(src, to: scratch, work: work, look: look, stop: stop, route: {
                await MainActor.run { BackgroundPosting.shared.rights.encoding == nil ? nil : .direct }
            }, progress: tell)
            if done == nil {
                if stop?.isSet == true { return false }
                // Left in the middle of it: go on another way. What is finished is kept.
                if AppPresence.shared.timesLeft != left { return false }
                // Off screen the steps below would fail just the same.
                if !posting.rights.open {
                    if posting.rights.encoding != nil { posting.encodingRefused() }
                    return false
                }
                HavenLog.sync("video add: not in parts, all of it at once")
                MediaProcessing.shared.startedOver(turn)
            }
        }
        if done == nil {
            done = await VideoEncoder.encode(src, to: scratch, look: look, stop: stop, progress: tell, stopped: { await MainActor.run { AppPresence.shared.timesLeft != left } })
        }
        if let done {
            keep(done)
            HavenLog.sync("video add: encoded, SDR H.264, \(look)")
            return true
        }
        if stop?.isSet == true { return false }
        // Left meanwhile: the exports below need the graphics chip, and would fail for the same reason.
        if AppPresence.shared.timesLeft != left { return false }
        HavenLog.sync("video add: bitrate encode FAILED — falling back to the preset export")
        // 1080p H.264 with a faststart moov atom — small and universally playable, including on Androids that
        // can't decode the iPhone's native HEVC. Then a smaller preset: 720p is still a perfectly good
        // story/post, and it is enormously better than uploading the original.
        //
        // The system picks the rate for these, and it goes up with the frames of the source.
        // So they are measured like everything else, and one that is too large is no result.
        let length = await VideoEncoder.length(src)
        for preset in [AVAssetExportPreset1920x1080, AVAssetExportPreset1280x720, AVAssetExportPreset960x540] {
            try? FileManager.default.removeItem(at: scratch)
            if stop?.isSet == true { return false }
            let made = await Self.optimizeVideo(src, to: scratch, preset: preset, turn: turn)
            let bytes = VideoEncoder.size(scratch)
            var seconds = length
            if seconds <= 0 { seconds = await VideoEncoder.length(scratch) }
            let keeps = bytes > 0 && bytes <= VideoEncoderTargets.mostBytes(seconds: seconds, look: look)
            HavenLog.sync("video made: system export \(preset.suffix(9)) \(made ? "\(bytes / 1000) KB of \(Int(length)) s\(keeps ? "" : ", TOO LARGE")" : "failed")")
            if made, keeps { return true }
        }
        try? FileManager.default.removeItem(at: scratch)
        HavenLog.sync("video add: the system exports gave nothing either")
        return false
    }

    /// The system's exports (a story slide, a muted or filtered copy) choose their own size. One over the promise is
    /// compressed again; one made in Haven Plus's finer look may stay finer. False: it could not be, and the file is gone.
    private static func keptToSize(_ file: URL, like src: URL) async -> Bool {
        typealias Targets = VideoEncoderTargets
        let whole = await VideoEncoder.length(src), seconds = await VideoEncoder.length(file)
        let finer = VideoEncoder.size(src) > Targets.mostBytes(seconds: whole) && PlusTier.highQualityAllowed(entitled: PlusStore.entitledSnapshot)
        let look: Targets.Look = finer ? .high : .standard
        if VideoEncoder.size(file) <= Targets.mostBytes(seconds: seconds, look: look) { return true }
        VideoEncoder.note = { HavenLog.sync($0) }
        let smaller = file.deletingLastPathComponent().appendingPathComponent("fit-\(UUID().uuidString).mp4")
        let done = await VideoEncoder.encode(file, to: smaller, look: look)
        try? FileManager.default.removeItem(at: file)
        guard done != nil else { return false }
        return (try? FileManager.default.moveItem(at: smaller, to: file)) != nil
    }

    /// The video could not be made smaller: the person decides. Replaced in tests.
    static var askAboutFullSize: @MainActor (Int) async -> VideoShrink.Answer = { await FullSizeQuestion.ask(bytes: $0) }

    /// Zip one or more files/folders into a `file_` media ref for posts and DMs.
    @discardableResult
    func addFileArchive(urls: [URL], name: String = "attachment") -> String {
        guard let zipURL = FileArchive.zip(urls, preferredName: name) else {
            HavenLog.sync("file add: zip failed or empty")
            return ""
        }
        defer { try? FileManager.default.removeItem(at: zipURL) }
        guard let ref = adoptProduced(.file, from: zipURL) else {
            // adoptProduced moves the file; if it failed the defer still cleans the temp.
            HavenLog.sync("file add: adopt failed")
            return ""
        }
        // Re-point: adoptProduced moved zipURL → storage; cache a file shell (no image/video).
        if let dst = fileURL(ref) {
            cachePut(ref, MediaItem(id: ref, kind: .file, image: nil, videoURL: dst))
        }
        HavenLog.sync("file add: ref=\(ref.prefix(12))")
        return ref
    }

    /// Single-file convenience (already a zip, or any blob we store as `file_`).
    @discardableResult
    func addFile(url src: URL) -> String {
        // If it's already a zip, store as-is; otherwise wrap the single file in a zip so the
        // on-disk extension and the MediaKind stay consistent for every recipient.
        if src.pathExtension.lowercased() == "zip" {
            let scratch = scratchURL("zip")
            try? FileManager.default.removeItem(at: scratch)
            do { try FileManager.default.copyItem(at: src, to: scratch) } catch { return "" }
            guard let ref = adoptProduced(.file, from: scratch), let dst = fileURL(ref) else { return "" }
            cachePut(ref, MediaItem(id: ref, kind: .file, image: nil, videoURL: dst))
            return ref
        }
        return addFileArchive(urls: [src], name: src.deletingPathExtension().lastPathComponent)
    }

    /// Remux a video to drop its metadata (location, device, timestamps) without re-encoding.
    static func stripVideoMetadata(_ src: URL, to dst: URL) async -> Bool {
        let asset = AVURLAsset(url: src)
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            return false
        }
        export.outputURL = dst
        // .mp4 (not .mov/QuickTime): Android's MediaPlayer reliably plays MP4; some builds choke on MOV.
        export.outputFileType = .mp4
        export.stripIdentifyingMetadata()   // no location/maker metadata travels with shared media
        // FASTSTART: move the moov atom to the FRONT of the file. Android's VideoView/MediaPlayer needs the
        // moov early to initialize — a moov-at-the-end file (AVFoundation's default) often won't play or
        // stalls. This is a lossless container rewrite (no re-encode), so it's safe even for "share original".
        export.shouldOptimizeForNetworkUse = true
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            export.exportAsynchronously { cont.resume() }
        }
        return export.status == .completed
    }

    /// What "auto-optimize" actually targets for a still.
    ///
    /// Was 2048px @ 0.70. A phone screen is ~1200px wide and these are looked at in a feed, so 2048
    /// bought resolution nobody sees and made every photo roughly twice the bytes it needed. Cut to a
    /// size that is still comfortably sharp full-screen on any device.
    ///
    /// The numbers themselves live in `MediaOptimizationTarget` because two things now depend on
    /// them: this producer, and the probe that decides whether ALREADY-SHARED media needs rewriting.
    /// If those two ever held different values the re-optimize run would either re-encode its own
    /// output forever (probe stricter than producer) or never fire at all (looser). One definition,
    /// aliased here so every existing call site reads the same.
    static let optimizedImageMaxDimension = MediaOptimizationTarget.imageMaxDimension
    static let optimizedImageQuality = MediaOptimizationTarget.imageQuality

    static let storySlideMax: Double = 15.0   // max seconds per story slide
    static let storyMaxSlides = 5             // a long video splits into at most this many

    /// Split a long video into up to 5 consecutive ≤15s segments for a story. Photos and
    /// short videos pass through unchanged (returns [ref]).
    func splitStoryVideo(_ ref: String) async -> [String] {
        guard let m = item(ref), m.kind == .video, let src = storagePath(for: ref) else { return [ref] }
        let asset = AVURLAsset(url: src)
        let dur = ((try? await asset.load(.duration))?.seconds) ?? 0
        if dur <= Self.storySlideMax { return [ref] }
        let count = min(Self.storyMaxSlides, Int(ceil(dur / Self.storySlideMax)))
        var refs: [String] = []
        for i in 0..<count {
            let start = Double(i) * Self.storySlideMax
            let len = min(Self.storySlideMax, dur - start)
            if len <= 0.5 { break }
            if let seg = await exportSegment(asset: asset, of: src, start: start, duration: len) { refs.append(seg) }
        }
        return refs.isEmpty ? [ref] : refs
    }

    private func exportSegment(asset: AVAsset, of source: URL, start: Double, duration: Double) async -> String? {
        let scratch = scratchURL("mp4")
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPreset1920x1080) else { return nil }
        export.outputURL = scratch
        export.outputFileType = .mp4
        export.stripIdentifyingMetadata()   // a story slide is shared media like any other
        export.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                       duration: CMTime(seconds: duration, preferredTimescale: 600))
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            export.exportAsynchronously { c.resume() }
        }
        guard export.status == .completed, await Self.keptToSize(scratch, like: source) else {
            try? FileManager.default.removeItem(at: scratch)
            return nil
        }
        guard let newRef = adoptProduced(.video, from: scratch), let dst = fileURL(newRef) else { return nil }
        cachePut(newRef, MediaItem(id: newRef, kind: .video, image: Self.poster(for: dst), videoURL: dst))
        return newRef
    }

    /// Produce a muted copy of a video (audio track stripped); returns a new ref.
    func muteVideo(_ ref: String) async -> String? {
        guard let src = storagePath(for: ref) else { return nil }
        let asset = AVURLAsset(url: src)
        let comp = AVMutableComposition()
        guard let vTrack = try? await asset.loadTracks(withMediaType: .video).first,
              let compV = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return nil }
        let dur = (try? await asset.load(.duration)) ?? .zero
        try? compV.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: vTrack, at: .zero)
        if let xf = try? await vTrack.load(.preferredTransform) { compV.preferredTransform = xf }
        let scratch = scratchURL("mp4")
        guard let export = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality)
        else { return nil }
        export.outputURL = scratch
        export.outputFileType = .mp4
        export.stripIdentifyingMetadata()   // muting re-exports the movie — location rides along otherwise
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            export.exportAsynchronously { c.resume() }
        }
        guard export.status == .completed, await Self.keptToSize(scratch, like: src) else {
            try? FileManager.default.removeItem(at: scratch)
            return nil
        }
        guard let newRef = adoptProduced(.video, from: scratch), let dst = fileURL(newRef) else { return nil }
        cachePut(newRef, MediaItem(id: newRef, kind: .video, image: Self.poster(for: dst), videoURL: dst))
        return newRef
    }

    /// Adopt an externally-trimmed video file as a new ref.
    func importTrimmed(_ url: URL) -> String {
        let scratch = scratchURL("mp4")
        try? FileManager.default.removeItem(at: scratch)
        try? FileManager.default.copyItem(at: url, to: scratch)
        guard let ref = adoptProduced(.video, from: scratch), let dst = fileURL(ref) else {
            return "vid_\(UUID().uuidString)"
        }
        cachePut(ref, MediaItem(id: ref, kind: .video, image: Self.poster(for: dst), videoURL: dst))
        return ref
    }

    // MARK: - Filters

    /// Apply a `HavenFilter` to an existing media ref and return the ref of the filtered media
    /// to send. `.original` is a no-op (returns the same ref). For images the bytes are
    /// re-written in place under the same ref; for videos a new filtered ref is produced via a
    /// Core Image video composition export (the original ref is left untouched). All color math
    /// lives in `FilterEngine` — this only orchestrates storage. Returns the original ref on any
    /// failure so capture never breaks.
    @discardableResult
    func applyFilter(_ filter: HavenFilter, to ref: String) async -> String {
        guard filter != .original, let item = item(ref) else { return ref }
        switch item.kind {
        case .image:
            guard let img = item.image else { return ref }
            let filtered = FilterEngine.apply(filter, to: img)
            // A filter changes the bytes, so it changes the address: mint a NEW ref rather than
            // rewriting under the old one. Overwriting in place is exactly the thing a content
            // address forbids — the ref would name bytes that no longer exist, and a recipient
            // hashing what arrived would (rightly) reject it. Videos already worked this way.
            return storeFiltered(filtered) ?? ref
        case .video:
            return await filteredVideo(ref, filter: filter) ?? ref
        case .audio, .file:
            return ref
        }
    }

    /// Encode a filtered image under its own content address. Same optimize/quality rules as
    /// `addImage`, minus the orientation normalize (the source ref was already normalized).
    private func storeFiltered(_ image: PlatformImage) -> String? {
        let optimize = CircleSettingsStore.shared.autoOptimize(FeedStore.shared.activeCircleId)
        let img = optimize ? Self.downscale(image, maxDimension: Self.optimizedImageMaxDimension) : image
        let quality: CGFloat = optimize ? Self.optimizedImageQuality : 0.95
        guard let data = img.jpegData(compressionQuality: quality) else { return nil }
        let ref = Self.contentRef(.image, data)
        guard let url = fileURL(ref) else { return nil }
        do { try data.write(to: url, options: .atomic) } catch { return nil }
        cachePut(ref, MediaItem(id: ref, kind: .image, image: img, videoURL: nil))
        return ref
    }

    /// Export a new video ref with `filter` baked into every frame via
    /// `AVMutableVideoComposition(asset:applyingCIFiltersWithHandler:)`. Returns the new ref, or
    /// nil on failure (caller falls back to the unfiltered ref).
    private func filteredVideo(_ ref: String, filter: HavenFilter) async -> String? {
        guard let src = storagePath(for: ref) else { return nil }
        let spec = filter.spec
        let asset = AVURLAsset(url: src)
        // Per-frame CI pipeline reusing the exact same FilterEngine math as stills.
        let composition = AVMutableVideoComposition(asset: asset) { request in
            let source = request.sourceImage.clampedToExtent()
            let output = FilterEngine.apply(spec, to: source).cropped(to: request.sourceImage.extent)
            request.finish(with: output, context: nil)
        }
        let scratch = scratchURL("mp4")
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPreset1920x1080) else {
            return nil
        }
        try? FileManager.default.removeItem(at: scratch)
        export.outputURL = scratch
        export.outputFileType = .mp4
        export.shouldOptimizeForNetworkUse = true
        export.stripIdentifyingMetadata()   // a filter changes pixels, not metadata — strip it here too
        export.videoComposition = composition
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            export.exportAsynchronously { c.resume() }
        }
        guard export.status == .completed, await Self.keptToSize(scratch, like: src) else {
            try? FileManager.default.removeItem(at: scratch)
            return nil
        }
        guard let newRef = adoptProduced(.video, from: scratch), let dst = fileURL(newRef) else { return nil }
        cachePut(newRef, MediaItem(id: newRef, kind: .video, image: Self.poster(for: dst), videoURL: dst))
        return newRef
    }

    /// Downscale so the longest side is at most `maxDimension` (keeps aspect ratio).
    /// Cross-platform via `PlatformImage.downscaled` (Platform.swift).
    nonisolated static func downscale(_ image: PlatformImage, maxDimension: CGFloat) -> PlatformImage {
        image.downscaled(maxDimension: maxDimension)
    }

    /// Redraw an image so its pixels are upright (`.up` orientation), instead of relying on an EXIF
    /// orientation tag. Cross-platform decoders (Android BitmapFactory) ignore that tag, so without
    /// this a portrait iPhone photo shows up rotated 90° elsewhere.
    #if canImport(UIKit)
    static func normalizedUp(_ image: UIImage) -> UIImage {
        guard image.imageOrientation != .up else { return image }
        let fmt = UIGraphicsImageRendererFormat.default()
        fmt.scale = image.scale
        return UIGraphicsImageRenderer(size: image.size, format: fmt).image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
    }
    #else
    static func normalizedUp(_ image: PlatformImage) -> PlatformImage { image }
    #endif

    /// Transcode a video to a network-friendly 1080p H.264 MP4 (full HD, just
    /// re-encoded smaller than the camera original).
    /// True if the source video is HEVC/H.265 (which many non-Apple players can't decode).
    static func isHEVC(_ url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let descs = try? await track.load(.formatDescriptions), let desc = descs.first else { return false }
        let codec = CMFormatDescriptionGetMediaSubType(desc)
        return codec == kCMVideoCodecType_HEVC || codec == kCMVideoCodecType_HEVCWithAlpha
    }

    /// Longest video Haven will accept. Not a technical limit — a product one: without it a person
    /// can hand their circle a feature film, and every member's device pays to store and move it.
    static let maxVideoSeconds: Double = 15 * 60

    static func optimizeVideo(_ src: URL, to dst: URL,
                              preset: String = AVAssetExportPreset1920x1080, turn: UUID? = nil) async -> Bool {
        let asset = AVURLAsset(url: src)
        guard let export = AVAssetExportSession(asset: asset, presetName: preset) else {
            return false
        }
        export.outputURL = dst
        export.outputFileType = .mp4
        export.shouldOptimizeForNetworkUse = true
        // The DEFAULT share path — re-encoding does NOT drop the source's location; AVFoundation
        // copies it into the output. Without this, auto-optimize (on by default) shipped the capture
        // GPS to the circle while the non-default "share original" path was the one that tried to strip.
        export.stripIdentifyingMetadata()
        // BAKE the camera rotation into the pixels: a passthrough CI composition renders each frame in
        // its display orientation, so the output is upright with an identity transform. Otherwise the
        // rotation rides as track metadata that Android ignores → portrait iPhone video shows sideways.
        //
        // And at most 30 frames a second: the export's rate goes up with them.
        if let vTrack = try? await asset.loadTracks(withMediaType: .video).first,
           let natural = try? await vTrack.load(.naturalSize),
           let xf = try? await vTrack.load(.preferredTransform), let nominal = try? await vTrack.load(.nominalFrameRate),
           !xf.isIdentity || VideoEncoderTargets.capsFrameRate(nominal, at: 30) {
            // A custom videoComposition's renderSize OVERRIDES the 1920x1080 preset's downscale — so without
            // clamping it here, a portrait 4K clip re-encodes at full 4K (the 600MB "auto-optimize didn't
            // shrink it" bug; landscape clips took the identity-transform path and downscaled fine). Fit the
            // display-oriented size within 1920x1080 (preserve aspect, never upscale) and scale each frame
            // (already display-oriented by the composition) to that renderSize.
            let disp = natural.applying(xf)
            let dw = abs(disp.width), dh = abs(disp.height)
            // Clamp to the PRESET's box, not a hardcoded 1920x1080 — otherwise a 720p retry renders at
            // 1080p and the fallback that exists to shrink a too-big export doesn't actually shrink it.
            let box: (CGFloat, CGFloat)
            switch preset {
            case AVAssetExportPreset960x540:  box = (960, 540)
            case AVAssetExportPreset1280x720: box = (1280, 720)
            default:                          box = (1920, 1080)
            }
            let fit = dw > 0 && dh > 0 ? min(1, min(box.0 / max(dw, dh), box.1 / min(dw, dh))) : 1
            func even(_ v: CGFloat) -> CGFloat { let n = (v * fit).rounded(.down); return max(2, n - n.truncatingRemainder(dividingBy: 2)) }
            let renderW = even(dw), renderH = even(dh)
            let comp = AVMutableVideoComposition(asset: asset) { request in
                let src = request.sourceImage
                let s = min(renderW / src.extent.width, renderH / src.extent.height)
                request.finish(with: src.transformed(by: CGAffineTransform(scaleX: s, y: s)), context: nil)
            }
            comp.renderSize = CGSize(width: renderW, height: renderH)
            if VideoEncoderTargets.capsFrameRate(nominal, at: 30) {
                comp.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
                comp.frameDuration = CMTime(value: 1, timescale: 30)
            }
            export.videoComposition = comp
        }
        let watch = turn.map { reportProgress(of: export, turn: $0) }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            export.exportAsynchronously { cont.resume() }
        }
        watch?.cancel()
        return export.status == .completed
    }

    /// The export's own progress, shown on the "Preparing your video" card while it runs.
    private static func reportProgress(of export: AVAssetExportSession, turn: UUID) -> Task<Void, Never> {
        nonisolated(unsafe) let session = export   // `progress` is documented as safe to read while exporting
        return Task.detached {
            var last = -1.0, moved = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                let done = Double(session.progress), now = ProcessInfo.processInfo.systemUptime
                if done != last { last = done; moved = now }
                // One that stopped without failing would hold up this video and every one behind it.
                if now - moved > 90 { session.cancelExport(); return }
                await MainActor.run { MediaProcessing.shared.report(done, of: turn) }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }

    /// Audio reuses `videoURL` as the file URL.
    @discardableResult
    func addAudio(url src: URL) async -> String {
        MediaProcessing.shared.begin("recording")
        defer { MediaProcessing.shared.end("recording") }
        let scratch = scratchURL("m4a")
        try? FileManager.default.removeItem(at: scratch)
        // Re-encode to AAC rather than shipping whatever arrived. An in-app voice note is already
        // AAC so this is near-neutral, but anything shared IN can be WAV/AIFF/ALAC — uncompressed or
        // lossless, i.e. tens of megabytes of speech. Verified on real recordings before wiring:
        // 0.12 MB → 0.10 MB and 0.07 MB → 0.02 MB, duration exact.
        if !(await VideoEncoder.encodeAudio(src, to: scratch)) {
            // Falls back to the verbatim copy, so an asset AVFoundation can't read is still sendable.
            HavenLog.sync("audio add: AAC encode failed — keeping the original")
            try? FileManager.default.removeItem(at: scratch)
            try? FileManager.default.copyItem(at: src, to: scratch)
        }
        guard let ref = adoptProduced(.audio, from: scratch), let dst = fileURL(ref) else {
            return "aud_\(UUID().uuidString)"
        }
        cachePut(ref, MediaItem(id: ref, kind: .audio, image: nil, videoURL: dst))
        return ref
    }

    /// True if `ref` is a synthetic, non-fetchable attachment (e.g. a `geo:<lat>,<lon>,<label>`
    /// location pin) rather than real media bytes. Location shares ride inside a post's `media`
    /// array, but no peer or relay can EVER serve them — blobstore safe_path (core/haven-net) rejects
    /// ':' in a key component, so such a key was never storable — so the missing-media sweeps would
    /// re-enqueue a doomed S3-404 + ~30s iroh dial for them every cycle and `nbMediaPending` would
    /// never settle to 0. Real media refs are `img_`/`vid_`/`aud_` or a bare content hash; the legacy
    /// single-letter media schemes `v:`/`i:`/`a:` stay fetchable, so we key off a MULTI-char URI
    /// scheme (a ':' at index > 1) rather than a bare "contains ':'".
    nonisolated static func isSynthetic(_ ref: String) -> Bool {
        guard let i = ref.firstIndex(of: ":") else { return false }
        return ref.distance(from: ref.startIndex, to: i) > 1
    }

    /// Do we already hold the bytes for this ref?
    func has(_ ref: String) -> Bool {
        if cacheGet(ref) != nil { return true }
        return hasLocalFile(ref)
    }

    /// Raw bytes for a ref (to seal + send to a peer who's missing it).
    func rawBytes(_ ref: String) -> Data? {
        guard let url = fileURL(ref) else { return nil }
        return try? Data(contentsOf: url)
    }

    /// Store media bytes received from a peer, reconstructing the item for rendering.
    ///
    /// This is the inbound chokepoint — every relay restore, peer chunk transfer and own-device sync
    /// lands here — so this is where bytes are held to account for the ref that named them. Bytes
    /// that don't hash to a content-addressed ref are DROPPED, not stored: they are, by definition,
    /// not the media this post is about.
    @discardableResult
    ///
    /// `seeding`: the DEBUG demo seed importing its bundled assets — not inbound media, so it does not
    /// count toward `HavenPerf.mediaStoreOnMainCount` (which the e2e asserts stays 0).
    func store(_ ref: String, _ bytes: Data, seeding: Bool = false) -> Bool {
        guard let kind = MediaKind(ref: ref), let url = fileURL(ref) else { return false }
        guard Self.verify(ref, bytes) else {
            HavenLog.relay("media REJECTED \(ref.prefix(12)): \(bytes.count)B do not match its content address")
            return false
        }
        if !seeding { HavenPerf.shared.noteMediaStoreOnMain() }   // the synchronous path hashes + writes on main
        // ATOMIC (temp + rename): two lanes can land the same ref at once, and a plain write
        // truncates the live file before refilling it — a concurrent reader (the held-media probe, a
        // peer serve, the image decoder) then sees 0 bytes or half a blob and calls it corrupt.
        if (try? bytes.write(to: url, options: .atomic)) != nil { HeldMediaIndex.shared.insert(url.lastPathComponent) }
        landed(ref, kind: kind, url: url)
        return true
    }

    /// `store`, with the expensive part OFF the main actor: the SHA-256 over the whole blob and the
    /// file write run detached; only the cache bookkeeping comes back here. The inbound media paths
    /// (relay restore, push scratch) use this — `store` hashed, wrote and (for a video) waited on
    /// the serialized VideoToolbox poster queue on main, once per arriving blob.
    @discardableResult
    func storeAsync(_ ref: String, _ bytes: Data) async -> Bool {
        guard let kind = MediaKind(ref: ref), let url = fileURL(ref) else { return false }
        let outcome: (verified: Bool, written: Bool) = await Task.detached(priority: .utility) {
            HavenPerf.shared.checkMediaStoreOffMain()
            guard Self.verify(ref, bytes) else { return (false, false) }
            return (true, (try? bytes.write(to: url, options: .atomic)) != nil)   // atomic: see `store`
        }.value
        guard outcome.verified else {
            HavenLog.relay("media REJECTED \(ref.prefix(12)): \(bytes.count)B do not match its content address")
            return false
        }
        if outcome.written { HeldMediaIndex.shared.insert(url.lastPathComponent) }
        landed(ref, kind: kind, url: url)
        return true
    }

    /// Bytes for `ref` are now on disk: refresh the memory caches WITHOUT decoding anything here —
    /// an image decodes lazily (downsampled) when drawn, a video's poster generates off-main — and
    /// tell the media views (`MediaArrivals`), not the whole feed.
    private func landed(_ ref: String, kind: MediaKind, url: URL) {
        cacheRemove(ref)
        switch kind {
        case .image: break
        case .video: generatePosterInBackground(ref, url: url)
        case .audio: cachePut(ref, MediaItem(id: ref, kind: .audio, image: nil, videoURL: url))
        case .file:  cachePut(ref, MediaItem(id: ref, kind: .file, image: nil, videoURL: url))
        }
        MediaArrivals.shared.note(ref)
    }

    /// Off-main poster generation that re-caches the item when done (at most one per ref at a time).
    private func generatePosterInBackground(_ ref: String, url: URL, thenRefresh: Bool = false) {
        guard !posterInFlight.contains(ref) else { return }
        posterInFlight.insert(ref)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let poster = Self.poster(for: url)
            DispatchQueue.main.async {
                self.posterInFlight.remove(ref)
                if let poster { self.cachePut(ref, MediaItem(id: ref, kind: .video, image: poster, videoURL: url)) }
                if thenRefresh { MediaArrivals.shared.note(ref) }   // re-render so the now-cached poster shows
            }
        }
    }

    /// Final on-disk path for a ref (sender reads chunks from here).
    func storagePath(for ref: String) -> URL? { fileURL(ref) }

    /// Are this ref's bytes on disk? A cheap `stat` — used by the photo grid to decide between the image
    /// tile and the still-downloading tile WITHOUT decoding anything, which is what layout used to do.
    ///
    /// Answered from `HeldMediaIndex` when it has seen the file (no syscall), else a real `stat`
    /// whose positive answer is remembered. The missing-media sweep asks this for every variant of
    /// every post every few seconds; nearly every answer is "held", and each one used to be a stat
    /// on the main thread.
    func hasLocalFile(_ ref: String) -> Bool {
        guard let url = fileURL(ref) else { return false }
        return HeldMediaIndex.shared.held(url.lastPathComponent) {
            FileManager.default.fileExists(atPath: url.path)
        }
    }

    /// A fresh empty temp file for reassembling an incoming chunked transfer.
    func makeTempFile() -> URL {
        let u = dir.appendingPathComponent("incoming_\(UUID().uuidString).part")
        FileManager.default.createFile(atPath: u.path, contents: nil)
        return u
    }

    /// Move a fully-reassembled temp file into place under `ref` and cache the item.
    ///
    /// The other inbound chokepoint (chunked transfers, which never hold the blob in RAM). Verified
    /// by STREAMING the digest off the temp file — so a 600 MB video is checked without ever being
    /// materialized — and the temp is dropped rather than adopted on a mismatch. This is what binds
    /// chunked media: the chunks and their HVCHUNK1 manifest only carry the bytes, and any tamper in
    /// them lands here as a digest that doesn't match.
    @discardableResult
    func adopt(_ ref: String, from temp: URL) -> Bool {
        guard MediaKind(ref: ref) != nil, let dst = fileURL(ref) else { return false }
        HavenPerf.shared.noteMediaStoreOnMain()   // streaming digest on main — prefer `adoptAsync`
        guard Self.verify(ref, fileAt: temp) else {
            HavenLog.relay("media REJECTED \(ref.prefix(12)): reassembled bytes do not match its content address")
            try? FileManager.default.removeItem(at: temp)
            return false
        }
        // One rename over the target — never remove-then-move, whose gap made the ref look absent and
        // failed a second adopter's move outright (AtomicFile.replace).
        guard AtomicFile.replace(dst, with: temp) else {
            try? FileManager.default.removeItem(at: temp)
            return false
        }
        HeldMediaIndex.shared.insert(dst.lastPathComponent)
        MediaArrivals.shared.note(ref)
        // Do NOT eagerly decode the full image here. With own-device media sync, a burst of received blobs
        // each got decoded to a ~20MB bitmap on arrival → memory spike → iOS jetsam (SIGKILL) on launch.
        // Just drop any stale cache entry; item()/thumbnail() decode lazily (and downsampled) when rendered.
        cacheRemove(ref)
        return true
    }

    /// `adopt`, with the streaming digest and the move OFF the main actor — a reassembled 600 MB
    /// video hashed on main was a multi-second freeze at the moment it finished downloading.
    @discardableResult
    func adoptAsync(_ ref: String, from temp: URL) async -> Bool {
        guard MediaKind(ref: ref) != nil, let dst = fileURL(ref) else { return false }
        let name = dst.lastPathComponent
        let result: Bool? = await Task.detached(priority: .utility) { () -> Bool? in
            HavenPerf.shared.checkMediaStoreOffMain()
            guard Self.verify(ref, fileAt: temp) else {
                try? FileManager.default.removeItem(at: temp)
                return nil
            }
            guard AtomicFile.replace(dst, with: temp) else {   // one rename — see `adopt`
                try? FileManager.default.removeItem(at: temp)
                return false
            }
            HeldMediaIndex.shared.insert(name)
            return true
        }.value
        guard let result else {
            HavenLog.relay("media REJECTED \(ref.prefix(12)): reassembled bytes do not match its content address")
            return false
        }
        guard result else { return false }
        cacheRemove(ref)
        MediaArrivals.shared.note(ref)
        return true
    }

    /// A separate, bounded cache of DOWNSCALED thumbnails for feed tiles / avatars. Rendering a full-res
    /// 2560px photo in a 56–150px slot makes SwiftUI re-sample a huge bitmap on the main thread every
    /// scroll frame — that's the feed/You-tab scroll lag. Downscale once to ~maxDimension, cache, and the
    /// tiles draw a tiny bitmap instead. The full image stays available via item(_:) for the zoom viewer.
    /// Video refs whose poster is currently being generated off-main — so scroll doesn't kick off a second
    /// generation for the same tile on every frame. Touched only on the main thread.
    private var posterInFlight = Set<String>()
    /// Refs whose display size is currently being read off-main. Main thread only.
    private var sizeProbeInFlight = Set<String>()

    /// Read an image's pixel size from its header OFF the main thread and record it. ImageIO only parses
    /// the header (no decode), but it's still file I/O — doing it inline for every tile of a photo grid,
    /// on every layout pass, is what made those posts stutter.
    private func probeImageSize(_ ref: String, _ url: URL) {
        guard !sizeProbeInFlight.contains(ref) else { return }
        sizeProbeInFlight.insert(ref)
        Task.detached(priority: .utility) {
            var found: CGSize?
            if let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
               let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
               let w = props[kCGImagePropertyPixelWidth] as? CGFloat,
               let h = props[kCGImagePropertyPixelHeight] as? CGFloat, w > 0, h > 0 {
                let o = (props[kCGImagePropertyOrientation] as? Int) ?? 1
                found = (5...8).contains(o) ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
            }
            let size = found
            await MainActor.run {
                MediaStore.shared.sizeProbeInFlight.remove(ref)
                if let size {
                    MediaStore.shared.recordPixelSize(ref, size)
                    MediaArrivals.shared.note(ref)   // the media views re-lay out; the feed list is unchanged
                }
            }
        }
    }

    /// Read a video's DISPLAY size (natural size through its preferred transform, so a portrait clip reports
    /// tall) off the main thread and record it. Much cheaper than generating a poster, so the feed can commit
    /// to the correct card height early; the result is persisted, so a given video only ever settles once.
    private func probeVideoSize(_ ref: String, _ url: URL) {
        guard !sizeProbeInFlight.contains(ref) else { return }
        sizeProbeInFlight.insert(ref)
        Task.detached(priority: .utility) {
            var found: CGSize?
            let asset = AVURLAsset(url: url)
            if let track = try? await asset.loadTracks(withMediaType: .video).first,
               let natural = try? await track.load(.naturalSize),
               let transform = try? await track.load(.preferredTransform) {
                let r = natural.applying(transform)
                let s = CGSize(width: abs(r.width), height: abs(r.height))
                if s.width > 0, s.height > 0 { found = s }
            }
            let size = found
            await MainActor.run {
                MediaStore.shared.sizeProbeInFlight.remove(ref)
                if let size {
                    MediaStore.shared.recordPixelSize(ref, size)
                    MediaArrivals.shared.note(ref)   // re-render the media views at the now-known aspect
                }
            }
        }
    }
    private let thumbCache: NSCache<NSString, Boxed> = {
        let c = NSCache<NSString, Boxed>()
        c.totalCostLimit = 48 * 1024 * 1024   // ~48 MB of decoded thumbnails, then evict LRU
        return c
    }()
    func thumbnail(_ ref: String, maxDimension: CGFloat) -> PlatformImage? {
        let bucket = Int(maxDimension.rounded())
        let key = "\(ref)@\(bucket)" as NSString
        if let b = thumbCache.object(forKey: key) { return b.item.image }
        let kind = MediaKind(ref: ref)
        let t: PlatformImage?
        if kind == .image, let url = fileURL(ref), FileManager.default.fileExists(atPath: url.path) {
            // Decode a DOWNSAMPLED bitmap straight from the file (ImageIO never materializes the full 2560px
            // image — that spike OOM-jetsammed iOS on launch). SYNCHRONOUS here — this path is for NON-scroll
            // callers (comment chips, share). The feed's scroll hot path uses `FeedImage` (self-loading,
            // off-main), which is what keeps a fast flick from decoding on the main thread WITHOUT the
            // per-decode `scheduleRefresh` that rebuilt the whole feed and flashed already-shown media.
            t = Self.downsampled(at: url, maxPixel: maxDimension)
        } else if kind == .video, let url = fileURL(ref), FileManager.default.fileExists(atPath: url.path) {
            // Video poster generation (AVAssetImageGenerator) is EXPENSIVE and was running on the main thread
            // the first time each video tile scrolled into view — that's the scroll choppiness. If it's
            // already cached use it; otherwise generate OFF the main thread, cache, and nudge a refresh so the
            // tile fills in a moment later. Return nil now (the tile shows its loading placeholder briefly).
            if let poster = cacheGet(ref)?.image {
                t = max(poster.size.width, poster.size.height) <= maxDimension ? poster : Self.downscale(poster, maxDimension: maxDimension)
            } else {
                // Re-render only the media views (`MediaArrivals`) when it lands — not a feed rebuild.
                generatePosterInBackground(ref, url: url, thenRefresh: true)
                t = nil
            }
        } else if let full = item(ref)?.image {
            t = max(full.size.width, full.size.height) <= maxDimension ? full : Self.downscale(full, maxDimension: maxDimension)
        } else {
            t = nil
        }
        guard let thumb = t else { return nil }
        let mi = MediaItem(id: ref, kind: .image, image: thumb, videoURL: nil)
        thumbCache.setObject(Boxed(mi), forKey: key, cost: Self.decodedCost(mi))
        return thumb
    }

    /// Cache-only peek — no decode, no side effects. Lets a self-loading image show INSTANTLY when the
    /// thumbnail is already resident (no placeholder flash on media you've already seen).
    func cachedThumbnail(_ ref: String, maxDimension: CGFloat) -> PlatformImage? {
        thumbCache.object(forKey: "\(ref)@\(Int(maxDimension.rounded()))" as NSString)?.item.image
    }

    /// Decodes in flight, keyed ref@size. More than one view now wants the same bitmap — the tile draws it
    /// and the blurred backdrop behind the tile blurs it — and without this they each ran their own decode.
    /// For a video that second decode is an AVAssetImageGenerator poster pass, the expensive thing this
    /// whole path exists to keep off the scroll. Unstructured on purpose: one awaiter walking away (a lazy
    /// cell recycled mid-decode) must not cancel the decode the other awaiter is still waiting on.
    private var thumbTasks: [String: Task<PlatformImage?, Never>] = [:]

    /// Decode a downsampled thumbnail OFF the main thread and cache it, WITHOUT nudging any global feed
    /// refresh. `FeedImage` awaits this and swaps the result into JUST itself — so a fast scroll never
    /// decodes on the main thread AND a finished decode never re-renders (or flashes) the rest of the feed.
    /// Concurrent callers for the same ref+size share one decode (see `thumbTasks`).
    func thumbnailAsync(_ ref: String, maxDimension: CGFloat) async -> PlatformImage? {
        if let cached = cachedThumbnail(ref, maxDimension: maxDimension) { return cached }
        let key = "\(ref)@\(Int(maxDimension.rounded()))"
        if let inFlight = thumbTasks[key] { return await inFlight.value }
        guard let url = fileURL(ref), hasLocalFile(ref) else { return nil }
        let isVideo = (MediaKind(ref: ref) == .video)
        // A video's poster may already be resident from an earlier generation — downscale that (cheap,
        // and on the main actor where every other poster resize already happens) rather than running
        // AVAssetImageGenerator again just to land in a different size bucket.
        if isVideo, let poster = cacheGet(ref)?.image {
            let img = max(poster.size.width, poster.size.height) <= maxDimension
                ? poster : Self.downscale(poster, maxDimension: maxDimension)
            let mi = MediaItem(id: ref, kind: .video, image: img, videoURL: url)
            thumbCache.setObject(Boxed(mi), forKey: key as NSString, cost: Self.decodedCost(mi))
            return img
        }
        let task = Task { @MainActor [weak self] () -> PlatformImage? in
            let img: PlatformImage? = await Task.detached(priority: .userInitiated) {
                if isVideo {
                    guard let poster = Self.poster(for: url) else { return nil }
                    return max(poster.size.width, poster.size.height) <= maxDimension ? poster
                                                                                       : Self.downscale(poster, maxDimension: maxDimension)
                }
                // Disk-persisted feed thumbnail. A huge imported archive (full-res originals with
                // NO small companion — the desktop Instagram raw-fallback) otherwise re-decodes
                // multi-MB sources on every scroll-back once the 48 MB memory cache churns. That
                // decode is off-main, but the sustained CPU saturates and thermal-throttles the
                // phone into dropped frames — the "choppy since the Instagram import" jank plus the
                // heat. Decode to a thumbnail ONCE, keep the tiny JPEG on disk; re-scrolls reload it
                // for a fraction of the cost. Refs are content-addressed, so a cached thumb is
                // always valid.
                let bucket = Int(maxDimension.rounded())
                // Decoded HERE, off-main: `PlatformImage(data:)` is lazy, so the JPEG decode used to
                // happen at first draw — on the main thread, mid-scroll. ImageIO with
                // ShouldCacheImmediately hands back an already-decoded bitmap.
                if let disk = Self.thumbDiskURL(ref, bucket: bucket),
                   FileManager.default.fileExists(atPath: disk.path),
                   let cached = Self.downsampled(at: disk, maxPixel: maxDimension) {
                    return cached
                }
                guard let fresh = Self.downsampled(at: url, maxPixel: maxDimension) else { return nil }
                if let disk = Self.thumbDiskURL(ref, bucket: bucket),
                   let jpeg = fresh.jpegData(compressionQuality: 0.72) {
                    try? jpeg.write(to: disk, options: .atomic)
                }
                return fresh
            }.value
            guard let self else { return img }
            self.thumbTasks[key] = nil
            if let img {
                let mi = MediaItem(id: ref, kind: isVideo ? .video : .image, image: img, videoURL: isVideo ? url : nil)
                self.thumbCache.setObject(Boxed(mi), forKey: key as NSString, cost: Self.decodedCost(mi))
            }
            return img
        }
        // Registered before the first suspension point below, so a second caller arriving while this
        // decode runs joins it instead of starting its own.
        thumbTasks[key] = task
        return await task.value
    }

    /// Pixel dimensions of a media ref WITHOUT decoding the full bitmap — ImageIO reads just the header for
    /// images; videos use the (cached, off-main) poster if present, else a sane default. Used for feed
    /// aspect ratios during scroll, where decoding the full image only to read `.size` was a main-thread hitch.
    private var sizeCache: [String: CGSize] = [:]
    private var sizeCacheLoaded = false
    private var sizeCacheSavePending = false
    /// Where the ref→pixel-size map is persisted. Knowing a video's shape BEFORE its poster is (re)generated
    /// is what keeps the feed from resizing a card mid-scroll.
    /// v2: the v1 map holds video sizes taken from UNROTATED posters — a portrait clip written down
    /// as 1920x1080 — and `pixelSize` consults this map FIRST, so correcting the source without
    /// dropping the file would keep serving the wrong shape forever. A new name discards them once;
    /// each ref re-probes from its track, which is authoritative, and the old file is harmless.
    nonisolated static var sizeMapURL: URL { storageDir.appendingPathComponent("media-sizes-v2.json") }

    /// Load the persisted size map once. Without this, a video whose poster had been evicted from the
    /// NSCache (or any video after a relaunch) reported NO size, so the feed laid its card out at the 4:3
    /// fallback and then snapped to the real aspect the moment the poster finished decoding — the cards
    /// below it visibly jumped. The map is tiny (two numbers per ref) and survives eviction + relaunch.
    private func loadSizeCacheIfNeeded() {
        guard !sizeCacheLoaded else { return }
        sizeCacheLoaded = true
        var raw = (try? Data(contentsOf: Self.sizeMapURL))
            .flatMap { try? JSONDecoder().decode([String: [CGFloat]].self, from: $0) }
        if raw == nil {
            // MIGRATE THE v1 MAP, KEEPING PHOTOS.
            //
            // Only VIDEO entries were poisoned (a shape taken from an unrotated poster). Discarding
            // the whole file made every photo re-probe as well, so a feed of hundreds re-rendered
            // from the 4:3 fallback and every card resized as answers landed — the precise jank this
            // map exists to prevent, inflicted to fix a video bug. Photo entries were always read
            // from the image header with its EXIF orientation applied, so they are kept.
            let v1 = Self.storageDir.appendingPathComponent("media-sizes.json")
            raw = (try? Data(contentsOf: v1))
                .flatMap { try? JSONDecoder().decode([String: [CGFloat]].self, from: $0) }
                .map { $0.filter { MediaKind(ref: $0.key) == .image } }
        }
        guard let raw else { return }
        for (ref, wh) in raw where wh.count == 2 && wh[0] > 0 && wh[1] > 0 {
            if sizeCache[ref] == nil { sizeCache[ref] = CGSize(width: wh[0], height: wh[1]) }
        }
    }

    /// Remember a ref's pixel size (in-memory + on disk, debounced).
    func recordPixelSize(_ ref: String, _ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        loadSizeCacheIfNeeded()
        guard sizeCache[ref] != size else { return }
        sizeCache[ref] = size
        guard !sizeCacheSavePending else { return }
        sizeCacheSavePending = true
        let snapshot = sizeCache.mapValues { [$0.width, $0.height] }
        let url = Self.sizeMapURL
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) {
            if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: url, options: .atomic) }
            Task { @MainActor in MediaStore.shared.sizeCacheSavePending = false }
        }
    }

    /// `allowSyncRead: false` = never touch the filesystem on the caller's thread. A cache miss then
    /// returns nil (the caller uses a fallback aspect) and the real size is probed off-main and recorded.
    /// The photo GRID uses this: reading 10+ image headers inline, once per layout pass, was the jitter on
    /// big multi-photo posts. A grid tile's aspect only affects its width inside a horizontal scroller, so
    /// filling it in late costs nothing — unlike a single-media post, whose aspect sets the card's height.
    func pixelSize(_ ref: String, allowSyncRead: Bool = true) -> CGSize? {
        loadSizeCacheIfNeeded()
        if let s = sizeCache[ref] { return s }
        guard let kind = MediaKind(ref: ref), let url = fileURL(ref) else { return nil }
        if !allowSyncRead {
            if kind == .image { probeImageSize(ref, url) } else { probeVideoSize(ref, url) }
            return nil
        }
        if kind == .image,
           let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let w = props[kCGImagePropertyPixelWidth] as? CGFloat, let h = props[kCGImagePropertyPixelHeight] as? CGFloat,
           w > 0, h > 0 {
            // Honor EXIF orientation: for a 90°/270° rotation (values 5–8) the DISPLAYED image is
            // width↔height swapped from the raw pixels. Without this, a portrait photo that carries a
            // rotation tag (common for media from another device / a story) reports as landscape here, so
            // the feed sizes it into a short wide box even though it renders tall. (Orientation-baked
            // photos report 1, so this is a no-op for them.)
            let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
            let s = (5...8).contains(orientation) ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
            recordPixelSize(ref, s); return s
        }
        if kind == .video {
            // THE POSTER IS NOT AUTHORITATIVE ABOUT SHAPE, and recording it as if it were is what
            // broke carousel sizing.
            //
            // Poster generation walks a fallback ladder and its last rung is `transform: false` —
            // no rotation — because applying the transform is one of the things a clip AVFoundation
            // dislikes can fail on (the -11800/-12433 pairs all over an import log). A portrait phone
            // video is stored 1920x1080 with a 90° transform, so a poster cut on that rung comes back
            // LANDSCAPE, and taking its size recorded the clip as 1.778 when it is 0.562:
            //
            //   vid-aspect: vid_0146de sized=1.778 actual=0.562 (1080x1920)
            //   carousel: 5 items aspects=[1.78 1.78 0.56 0.56 0.56] chosen=0.80 uniform=no
            //
            // Two clips of five recorded backwards was enough to make the set look mixed, which
            // clamped the page shape, and to size the player 16:9 around a 9:16 frame — so the clip
            // drew as a sliver in the middle of a page shaped for nothing in particular.
            //
            // The TRACK is authoritative: `probeVideoSize` applies preferredTransform and records
            // that. So probe (cheap, async, once), and use the poster only as an interim hint for
            // this render — never written down, because MediaAspectStore is first-writer-wins and a
            // wrong first answer is permanent.
            probeVideoSize(ref, url)
            if let poster = cacheGet(ref)?.image, poster.size.width > 0 {
                return poster.size
            }
            // No poster yet (never viewed on this device). Reading the track's natural size is far cheaper
            // than generating a poster, so probe it off-main and record it — the card settles on its true
            // height as early as possible instead of sitting at the 4:3 fallback until poster decode lands.
            probeVideoSize(ref, url)
        }
        return nil
    }

    /// Disk cache dir for feed thumbnails (in Caches — iOS may evict it under pressure, which is
    /// correct: these are regenerable). Content-addressed refs never change, so a cached thumb for
    /// a ref is always valid — no invalidation needed.
    nonisolated static let thumbDiskDir: URL? = {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let d = caches.appendingPathComponent("haven-feed-thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    nonisolated static func thumbDiskURL(_ ref: String, bucket: Int) -> URL? {
        guard let dir = thumbDiskDir else { return nil }
        let safe = String(ref.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "_" })
        return dir.appendingPathComponent("\(safe)@\(bucket).jpg")
    }

    /// Decode a downsampled image directly from a file via ImageIO — peak memory is the THUMBNAIL size,
    /// not the full bitmap. This is the memory-safe way to make feed thumbnails.
    nonisolated static func downsampled(at url: URL, maxPixel: CGFloat) -> PlatformImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        #if canImport(UIKit)
        return UIImage(cgImage: cg)
        #else
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        #endif
    }

    func item(_ ref: String) -> MediaItem? {
        if let c = cacheGet(ref) { return c }
        guard let kind = MediaKind(ref: ref), let url = fileURL(ref), hasLocalFile(ref) else { return nil }
        switch kind {
        case .image:
            let item = MediaItem(id: ref, kind: .image, image: PlatformImage(contentsOfFile: url.path), videoURL: nil)
            cachePut(ref, item); return item
        case .video:
            // NEVER generate the video poster (AVAssetImageGenerator) on the calling thread — during scroll
            // that's a main-thread hitch the first time each video appears. Return with videoURL now (the
            // player + grid tiles don't need item().image; tiles get their poster from thumbnail(), which
            // generates off-main). Kick off an off-main poster generation that re-caches when ready.
            generatePosterInBackground(ref, url: url)
            return MediaItem(id: ref, kind: .video, image: nil, videoURL: url)   // not cached (would shadow the real poster)
        case .audio:
            let item = MediaItem(id: ref, kind: .audio, image: nil, videoURL: url)
            cachePut(ref, item); return item
        case .file:
            let item = MediaItem(id: ref, kind: .file, image: nil, videoURL: url)
            cachePut(ref, item); return item
        }
    }

    /// Can this video be trimmed? Native macOS has its own AVFoundation `VideoTrimmer`; iOS uses
    /// the system editor. Only Mac Catalyst has neither.
    func canTrim(_ ref: String) -> Bool {
        #if os(macOS)
        return storagePath(for: ref) != nil
        #elseif targetEnvironment(macCatalyst)
        return false
        #else
        guard let url = storagePath(for: ref) else { return false }
        return UIVideoEditorController.canEditVideo(atPath: url.path)
        #endif
    }

    /// Extract a poster frame so videos show something before playback.
    // Poster generation is a VideoToolbox decode, and VT sessions are a FINITE, PROCESS-WIDE
    // resource. Nothing here was serialized and nothing remembered a failure, so a video whose
    // poster failed once was retried by every feed refresh, forever — each attempt opening another
    // decode session. That exhausts VideoToolbox and then EVERY generation fails with
    // AVFoundation -11800 / NSOSStatusErrorDomain -12433, including for perfectly healthy files
    // (readable=true playable=true vTracks=1 dur=13.81 — the asset was never the problem). The
    // retry storm WAS the bug: it manufactured the failure it was retrying, and burned battery
    // doing it.
    //
    // So: one generation at a time, on our own serial queue, and a failure is remembered.
    // nonisolated: both are Sendable and thread-safe by construction (a serial queue and an
    // NSLock), but they live in a @MainActor type, so they inherit its isolation and every
    // `nonisolated static func` below trips a Swift 6 error on touching them. Same spelling already
    // used for `posterFailedPaths` two lines down — the point of these is to be reachable off-main.
    nonisolated private static let posterQueue = DispatchQueue(label: "haven.poster", qos: .userInitiated)
    nonisolated private static let posterFailLock = NSLock()
    nonisolated(unsafe) private static var posterFailedPaths: Set<String> = []

    /// A video we have already failed to get a frame out of. Asking again costs another decode
    /// session and returns the same nil.
    private nonisolated static func posterKnownBad(_ url: URL) -> Bool {
        posterFailLock.lock(); defer { posterFailLock.unlock() }
        return posterFailedPaths.contains(url.path)
    }

    private nonisolated static func notePosterBad(_ url: URL) {
        posterFailLock.lock(); defer { posterFailLock.unlock() }
        posterFailedPaths.insert(url.path)
        if posterFailedPaths.count > 512 { posterFailedPaths.removeFirst() }
    }

    /// Forget the negative cache for a ref whose bytes changed (re-download, re-optimize).
    nonisolated static func clearPosterFailure(for url: URL) {
        posterFailLock.lock(); defer { posterFailLock.unlock() }
        posterFailedPaths.remove(url.path)
    }

    /// Other work that decodes video pictures takes its turn here too (`RecoverFrames`).
    nonisolated static func onPosterQueue<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { c in posterQueue.async { c.resume(returning: body()) } }
    }

    /// Async entry point. Hops onto [posterQueue] rather than blocking a cooperative thread.
    nonisolated static func posterAsync(for url: URL) async -> PlatformImage? {
        if posterKnownBad(url) { return nil }
        return await withCheckedContinuation { cont in
            posterQueue.async { cont.resume(returning: generatePosterSerialized(url)) }
        }
    }

    /// Synchronous entry point for the non-async call sites. MUST NOT run on the main thread.
    nonisolated static func poster(for url: URL) -> PlatformImage? {
        if posterKnownBad(url) { return nil }
        return posterQueue.sync { generatePosterSerialized(url) }
    }

    /// The one real generator. ONLY ever called on [posterQueue], so at most one VideoToolbox
    /// session exists at a time. Blocking here is safe — it is our own serial queue, never the
    /// Swift-concurrency cooperative pool.
    private nonisolated static func generatePosterSerialized(_ url: URL) -> PlatformImage? {
        dispatchPrecondition(condition: .onQueue(posterQueue))
        // Try progressively PLAINER generator configurations, not just more timestamps.
        //
        // A healthy file (readable, playable, one video track, correct duration) failing with
        // AVFoundation -11800 / OSStatus -12433 is not a bad frame position — it is the generator
        // being asked for something it cannot produce. `maximumSize` makes it scale, and
        // `appliesPreferredTrackTransform` makes it rotate; either can push it onto a path the
        // decoder refuses. So: ask for the fancy version first, then drop the scale, then drop the
        // transform too. Whichever works, we take — and we log which one, so the next person knows
        // exactly which knob was the problem instead of guessing at four timestamps like I did.
        struct Config { let name: String; let transform: Bool; let maxSize: CGSize? }
        let configs = [
            Config(name: "transform+1080", transform: true, maxSize: CGSize(width: 1080, height: 1080)),
            Config(name: "transform+full", transform: true, maxSize: nil),
            Config(name: "plain", transform: false, maxSize: nil),
        ]
        var lastText = "none"
        for cfg in configs {
            let asset = AVURLAsset(url: url)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = cfg.transform
            if let m = cfg.maxSize { gen.maximumSize = m }
            gen.requestedTimeToleranceBefore = .positiveInfinity
            gen.requestedTimeToleranceAfter = .positiveInfinity
            let times = [0.1, 0.0, 0.5, 1.0].map {
                NSValue(time: CMTime(seconds: $0, preferredTimescale: 600))
            }
            let sem = DispatchSemaphore(value: 0)
            let box = PosterBox()
            // Capture the COUNT, not the [NSValue] array: NSValue isn't Sendable, and the closure
            // only ever needed how many timestamps were asked for.
            let timeCount = times.count
            gen.generateCGImagesAsynchronously(forTimes: times) { _, image, _, result, error in
                if result == .succeeded, let image, box.take(image) { sem.signal() }
                else if let error { box.note(error) }
                if box.finish(of: timeCount) { sem.signal() }
            }
            if sem.wait(timeout: .now() + 15) == .timedOut { gen.cancelAllCGImageGeneration() }
            if let img = box.image {
                if cfg.name != configs[0].name {
                    HavenLog.sync("poster OK for \(url.lastPathComponent) via '\(cfg.name)' — the default config is the one that fails here")
                }
                let out = PlatformImage(cgImage: img)
                // A full-size frame is a big bitmap; bring it down to poster scale ourselves rather
                // than asking the generator to do it (which is the step that may have failed).
                return cfg.maxSize == nil ? downscale(out, maxDimension: 1080) : out
            }
            lastText = "\(cfg.name): \(box.errorText)"
        }
        notePosterBad(url)
        HavenLog.sync("poster generation FAILED for \(url.lastPathComponent) in EVERY config; last=\(lastText) " +
            "— not retrying this file (each attempt costs a VideoToolbox session)")
        return nil
    }

    /// Tiny lock-guarded box so the generator's callbacks (which arrive on its own queue, once per
    /// requested time) can hand the first successful frame back to the waiting caller exactly once.
    private final class PosterBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _image: CGImage?
        private var _error: Error?
        private var done = 0
        private var signalled = false
        var image: CGImage? { lock.lock(); defer { lock.unlock() }; return _image }
        var errorText: String {
            lock.lock(); defer { lock.unlock() }
            let ns = _error as NSError?
            let under = (ns?.userInfo[NSUnderlyingErrorKey] as? NSError).map { "\($0.domain)/\($0.code)" } ?? "none"
            return "\(ns?.domain ?? "?")/\(ns?.code ?? 0) \(_error?.localizedDescription ?? "unknown") underlying=\(under)"
        }
        func take(_ img: CGImage) -> Bool {
            lock.lock(); defer { lock.unlock() }
            done += 1
            guard _image == nil else { return false }
            _image = img
            if signalled { return false }
            signalled = true
            return true
        }
        func note(_ e: Error) { lock.lock(); _error = e; done += 1; lock.unlock() }
        func finish(of total: Int) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard done >= total, !signalled else { return false }
            signalled = true
            return true
        }
    }



    /// Content-address a poster still for an **already stored** video without re-encoding the clip.
    /// Used by re-optimize's poster-only path: already-compressed videos that never published a
    /// `poster:` marker still need a still for super data saver / feed cards.
    @MainActor
    func ensurePosterImage(for videoRef: String) -> String? {
        guard MediaKind(ref: videoRef) == .video,
              let url = storagePath(for: videoRef),
              FileManager.default.fileExists(atPath: url.path),
              let img = Self.poster(for: url) else { return nil }
        return addImage(img, forceOptimize: true)
    }
}

// MARK: - Media arrival signal

/// "Some media just landed on disk (or its poster / pixel size just became known)."
///
/// The narrow signal media views observe instead of the whole `FeedStore`. Media arriving used to
/// trigger a full feed rebuild (`scheduleRefresh`: an engine `feed()` read plus a deep compare of
/// every post) that almost always produced an identical list and so re-rendered nothing — the media
/// tiles only caught up when something unrelated happened to publish. This publishes once per burst
/// (coalesced), and only the views that draw media re-evaluate.
@MainActor
final class MediaArrivals: ObservableObject {
    static let shared = MediaArrivals()
    /// Bumps once per coalesced burst of arrivals. Views read it (or `onChange` it) to re-check.
    @Published private(set) var generation: UInt64 = 0
    /// Refs landed since the last publish, for observers that only care about one ref.
    private(set) var lastBatch: Set<String> = []
    private var pending: Set<String> = []
    private var flushScheduled = false

    func note(_ ref: String) {
        pending.insert(ref)
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let self else { return }
            self.flushScheduled = false
            self.lastBatch = self.pending
            self.pending.removeAll()
            self.generation &+= 1
        }
    }
}

// MARK: - Device pin (#2) — local retention exemption

/// DEVICE-LOCAL "keep on this device" set: media the user asked to retain here, exempt from EVERY
/// cleanup path (orphan sweep, the age/size limit sweep, and the cleanup screen marks it ineligible).
/// It is NOT synced to other devices and NOT hoisted anywhere in the feed — purely a local retention
/// exemption. Refs are stored verbatim; callers union each ref's on-disk stems into the sweep keep-set.
@MainActor
/// Stories you chose to KEEP — held on your profile after the 24h story window closes.
///
/// A story is an ordinary post with a 24h retention, so the event itself is purged on schedule
/// everywhere, for everyone. Keeping one therefore can't mean "stop it expiring": it means holding
/// your OWN snapshot of it, which is why this stores the story's content rather than a reference to
/// an event that is about to stop existing.
///
/// Keep deliberately does NOT re-publish. It used to turn the story into a permanent post, which put
/// it in the circle feed as a new thing everyone saw again — a different act from wanting to hold on
/// to it yourself. A kept story stays yours, on your profile, and still leaves the circle's story row
/// when its 24 hours are up.
final class KeptStoriesStore: ObservableObject {
    static let shared = KeptStoriesStore()

    struct Kept: Codable, Identifiable, Equatable {
        let id: String            // the original event id, so a story is kept at most once
        let body: String
        let media: [String]
        let createdAt: UInt64
        /// When I kept it — the LWW clock for syncing this entry against a sibling's tombstone.
        /// Optional so records written before syncing existed still decode.
        var keptAt: UInt64?
        // Flattened rather than holding a TrackRefFfi: that's generated FFI glue, not a storage type,
        // and pinning a persisted format to it would break on the next binding regeneration.
        let musicCatalogId: String?
        let musicTitle: String?
        let musicArtist: String?
        let musicArtworkUrl: String?
        let musicDurationMs: UInt64?
    }

    @Published private(set) var kept: [Kept]
    /// Un-kept story ids and WHEN — so un-keeping propagates to my other devices instead of a
    /// sibling's copy quietly re-adding it. Absence is not removal; this codebase has already paid
    /// for that lesson once with additive-only self-sync.
    private(set) var removed: [String: UInt64]
    private let d = SpilledDefaults.shared
    private let key = "haven.stories.kept"
    private let removedKey = "haven.stories.kept.removed"

    private init() {
        if let data = d.data(forKey: key), let list = try? JSONDecoder().decode([Kept].self, from: data) {
            kept = list
        } else {
            kept = []
        }
        removed = (d.dictionary(forKey: removedKey) as? [String: NSNumber])?
            .mapValues { $0.uint64Value } ?? [:]
    }

    private func nowMs() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }

    func isKept(_ id: String) -> Bool { kept.contains { $0.id == id } }

    /// Keep a story: snapshot it and PIN its media, so the blobs survive the cleanup sweeps that
    /// would otherwise reclaim them once the event is gone. Without the pin, a kept story would
    /// become a row of "no longer available" placeholders — kept in name only.
    func keep(id: String, body: String, media: [String], createdAt: UInt64, music: TrackRefFfi?) {
        guard !isKept(id) else { return }
        kept.append(Kept(id: id, body: body, media: media, createdAt: createdAt, keptAt: nowMs(),
                         musicCatalogId: music?.catalogId, musicTitle: music?.title,
                         musicArtist: music?.artist, musicArtworkUrl: music?.artworkUrl,
                         musicDurationMs: music?.durationMs))
        removed.removeValue(forKey: id)   // re-keeping clears the tombstone
        PinnedMediaStore.shared.pin(media)
        save()
    }

    /// Stop keeping it — and release the pin, so the blobs are eligible for cleanup again.
    func unkeep(_ id: String) {
        guard let i = kept.firstIndex(where: { $0.id == id }) else { return }
        let media = kept[i].media
        kept.remove(at: i)
        removed[id] = nowMs()   // tombstone, so a sibling doesn't re-add it on the next sync
        unpinIfUnused(media)
        save()
    }

    /// Point a saved story at newly-encoded media. `keptAt` moves forward so my other devices take
    /// this snapshot over their copy.
    @discardableResult
    func replaceMedia(id: String, media: [String]) -> Bool {
        guard let i = kept.firstIndex(where: { $0.id == id }) else { return false }
        let old = kept[i]
        kept[i] = Kept(id: id, body: old.body, media: media, createdAt: old.createdAt,
                       keptAt: max(nowMs(), (old.keptAt ?? 0) + 1),
                       musicCatalogId: old.musicCatalogId, musicTitle: old.musicTitle,
                       musicArtist: old.musicArtist, musicArtworkUrl: old.musicArtworkUrl,
                       musicDurationMs: old.musicDurationMs)
        PinnedMediaStore.shared.pin(media)
        unpinIfUnused(old.media)
        save()
        return true
    }

    /// Release pins for blobs no OTHER kept story still needs (a story shared twice can share refs).
    private func unpinIfUnused(_ media: [String]) {
        let stillNeeded = Set(kept.flatMap(\.media))
        PinnedMediaStore.shared.unpin(media.filter { !stillNeeded.contains($0) })
    }

    // MARK: Self-sync (per-entry LWW, tombstoned)

    /// What to publish to my other devices.
    func syncPayload() -> Data? {
        guard !kept.isEmpty || !removed.isEmpty else { return nil }
        let wire = Wire(kept: kept, removed: removed)
        return try? JSONEncoder().encode(wire)
    }

    /// Merge a sibling's state. Per ENTRY, not wholesale: keeping a story on my phone and a different
    /// one on my Mac must end with both kept, which a last-writer-wins collection would not do.
    /// A tombstone beats an entry only if it is NEWER — so re-keeping something later still wins.
    func applySynced(_ data: Data) {
        guard let wire = try? JSONDecoder().decode(Wire.self, from: data) else { return }
        var changed = false
        for (id, ts) in wire.removed where (removed[id] ?? 0) < ts {
            removed[id] = ts; changed = true
        }
        for entry in wire.kept {
            let entryAt = entry.keptAt ?? entry.createdAt
            if (removed[entry.id] ?? 0) > entryAt { continue }   // un-kept more recently than kept
            if let i = kept.firstIndex(where: { $0.id == entry.id }) {
                if (kept[i].keptAt ?? 0) < entryAt { kept[i] = entry; changed = true }
            } else {
                kept.append(entry); PinnedMediaStore.shared.pin(entry.media); changed = true
            }
        }
        // Apply tombstones that are newer than my own copy.
        for (id, ts) in removed {
            if let i = kept.firstIndex(where: { $0.id == id }), (kept[i].keptAt ?? 0) < ts {
                let media = kept[i].media
                kept.remove(at: i); unpinIfUnused(media); changed = true
            }
        }
        if changed { save() }
    }

    private struct Wire: Codable {
        let kept: [Kept]
        let removed: [String: UInt64]
    }

    func toggle(id: String, body: String, media: [String], createdAt: UInt64, music: TrackRefFfi?) {
        if isKept(id) { unkeep(id) } else { keep(id: id, body: body, media: media, createdAt: createdAt, music: music) }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(kept) { d.set(data, forKey: key) }
        // Bound the tombstones: they only need to outlive a sibling being offline, not forever.
        if removed.count > 500 {
            removed = Dictionary(uniqueKeysWithValues:
                removed.sorted { $0.value > $1.value }.prefix(250).map { ($0.key, $0.value) })
        }
        d.set(removed.mapValues { NSNumber(value: $0) }, forKey: removedKey)
        objectWillChange.send()
    }
}

final class PinnedMediaStore: ObservableObject {
    static let shared = PinnedMediaStore()
    @Published private(set) var refs: Set<String>
    private let d = SpilledDefaults.shared
    private let key = "haven.media.pinned"

    private init() { refs = Set(d.stringArray(forKey: key) ?? []) }

    func isPinned(_ ref: String) -> Bool { refs.contains(ref) }
    func anyPinned(_ rs: [String]) -> Bool { rs.contains { refs.contains($0) } }
    var count: Int { refs.count }

    func pin(_ rs: [String]) {
        for r in rs where !MediaStore.isSynthetic(r) { refs.insert(r) }
        save()
    }
    func unpin(_ rs: [String]) {
        for r in rs { refs.remove(r) }
        save()
    }
    func togglePin(_ rs: [String]) { if anyPinned(rs) { unpin(rs) } else { pin(rs) } }

    /// On-disk stems of every pinned ref — unioned into the orphan-sweep and limit-sweep keep-sets so a
    /// pinned blob is never deleted, whatever its age/referencedness.
    func inUseStems() -> Set<String> {
        var s = Set<String>()
        for r in refs { s.formUnion(MediaStore.storedStems(for: r)) }
        return s
    }

    private func save() { d.set(Array(refs), forKey: key) }
}

// MARK: - Evicted set (#3/#4) — deliberately-removed, do-not-auto-refetch

/// Refs whose LOCAL blob was deliberately removed (cleanup screen selection of a still-referenced item,
/// or the age/size limit sweep) while the EVENT still lives. The missing-media sweep must NOT auto-refetch
/// these — that would silently undo the space the user just freed — so they render as an explicit
/// "Download X MB" placeholder and are re-fetched only on tap. Keyed by on-disk stem → last-known bytes
/// (for the placeholder label). DEVICE-LOCAL, persisted as JSON in UserDefaults.
@MainActor
/// Media I've asked to be told about when it comes back.
///
/// A relay sweeps media on the operator's retention, and a post outlives its blob — so "No longer
/// available" is a permanent dead end even though the AUTHOR usually still has the original sitting
/// on their device. This records that I want it, so I can be told when it returns.
///
/// Deliberately just a local set of refs: the REQUEST itself travels as a sealed frame through the
/// circle's mailbox, which is already store-and-forward, so an author who is offline for a week
/// receives it the moment they next sync. Nothing needs to be parked on a relay by hand.
final class MediaWantedStore: ObservableObject {
    static let shared = MediaWantedStore()
    @Published private(set) var wanted: Set<String>
    /// The subset a PERSON asked for by tapping "Notify me when it's back".
    ///
    /// Only these earn a notification. `wanted` alone cannot answer "did the user ask for this?",
    /// because the held-but-unreadable sweep asks automatically — it repairs media constantly and
    /// nobody needs to be told, they need the picture to appear. Sharing one set is why a night of
    /// automatic repair arrived as a stack of "X put back the media you asked for" for media the
    /// user had never heard of. (Android split these in 1.2.1; Apple and desktop were left behind.)
    ///
    /// PERSISTED, unlike Android's in-memory equivalent: an author can be offline for a week, and a
    /// manual ask that stops earning its notification because the app restarted is the same bug
    /// from the other side.
    @Published private(set) var manuallyWanted: Set<String>
    private let d = SpilledDefaults.shared
    private let key = "haven.media.wanted"
    private let manualKey = "haven.media.wanted.manual"

    private init() {
        wanted = Set(d.stringArray(forKey: key) ?? [])
        manuallyWanted = Set(d.stringArray(forKey: manualKey) ?? [])
    }

    func isWanted(_ ref: String) -> Bool { wanted.contains(ref) }

    /// Did a person ask for this one? Drives both the notification and the "we'll tell you when
    /// it's back" promise in the UI — neither should appear for an automatic repair.
    func isManuallyWanted(_ ref: String) -> Bool { manuallyWanted.contains(ref) }

    func add(_ ref: String, manual: Bool = false) {
        if manual, !manuallyWanted.contains(ref) {
            manuallyWanted.insert(ref)
            if manuallyWanted.count > 500 { manuallyWanted.removeFirst() }
            d.set(Array(manuallyWanted), forKey: manualKey)
        }
        guard !wanted.contains(ref) else { return }
        wanted.insert(ref)
        // Bounded: a user who taps this on everything shouldn't grow an unbounded list, and the
        // oldest asks are the least likely to still matter.
        if wanted.count > 500 { wanted.removeFirst() }
        d.set(Array(wanted), forKey: key)
    }

    /// Consume the manual flag: true only if a PERSON asked for this ref. Clears it either way, so
    /// one ask earns at most one notification.
    func takeManual(_ ref: String) -> Bool {
        guard manuallyWanted.contains(ref) else { return false }
        manuallyWanted.remove(ref)
        d.set(Array(manuallyWanted), forKey: manualKey)
        return true
    }

    /// It arrived (or the ask is moot) — stop tracking it.
    func clear(_ ref: String) {
        if manuallyWanted.contains(ref) {
            manuallyWanted.remove(ref)
            d.set(Array(manuallyWanted), forKey: manualKey)
        }
        guard wanted.contains(ref) else { return }
        wanted.remove(ref)
        d.set(Array(wanted), forKey: key)
    }
}

final class EvictedMediaStore: ObservableObject {
    static let shared = EvictedMediaStore()
    @Published private(set) var sizes: [String: Int64]
    private let d = SpilledDefaults.shared
    private let key = "haven.media.evicted"

    private init() {
        if let data = d.data(forKey: key),
           let m = try? JSONDecoder().decode([String: Int64].self, from: data) { sizes = m }
        else { sizes = [:] }
    }

    /// Matches on the ref itself AND its bare hash, so an event ref (`img_<hash>`) resolves an eviction
    /// recorded under a bare-hash on-disk stem (cross-platform files) and vice-versa.
    func contains(_ ref: String) -> Bool { sizes[ref] != nil || sizes[MediaStore.bareId(ref)] != nil }
    func size(_ ref: String) -> Int64? { sizes[ref] ?? sizes[MediaStore.bareId(ref)] }

    func mark(_ ref: String, bytes: Int64) {
        sizes[ref] = bytes
        if sizes.count > 8000 { sizes = Dictionary(sizes.prefix(4000).map { ($0.key, $0.value) }, uniquingKeysWith: { a, _ in a }) }
        save()
    }
    func clear(_ ref: String) {
        var changed = sizes.removeValue(forKey: ref) != nil
        if sizes.removeValue(forKey: MediaStore.bareId(ref)) != nil { changed = true }
        if changed { save() }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(sizes) { d.set(data, forKey: key) }
    }
}

// MARK: - Missing-media placeholder (#3)

/// Whatever wears this keeps `ref` at the front of the downloads for as long as it is shown.
struct LoadsFirst: ViewModifier {
    let ref: String
    @State private var viewID = UUID()
    func body(content: Content) -> some View {
        content
            .onAppear { if !MediaStore.shared.hasLocalFile(ref) { FeedStore.shared.setOnScreen(ref, true, by: viewID) } }
            .onDisappear { FeedStore.shared.setOnScreen(ref, false, by: viewID) }
            .onChange(of: ref) { old, new in
                FeedStore.shared.setOnScreen(old, false, by: viewID)
                if !MediaStore.shared.hasLocalFile(new) { FeedStore.shared.setOnScreen(new, true, by: viewID) }
            }
    }
}

/// A graceful placeholder for a referenced blob whose bytes aren't on disk. Honest states:
///  • deliberately evicted (cleanup / limit sweep) → a "Download N MB" affordance (re-fetches on tap);
///  • actively downloading → a spinner, with chunk progress (i/n) for large chunked blobs;
///  • no relay known for the circle yet → "Finding a relay…" (nothing was asked, so nothing is missing);
///  • relays reachable but empty → "Waiting for sender…" (their device hasn't uploaded it yet);
///  • retries exhausted / relay swept it → "No longer available" (Retry + Ask-for-it-back).
/// Media that's simply still syncing keeps the plain "still loading" spinner — but ONLY when there is
/// no `thumb:` companion to show. When one is held the tile is simply the picture, sharp and
/// chrome-free, waiting for `FeedImage` to cross-dissolve the full-res over it: small then big, never
/// "obscured then revealed". (And the layout doesn't jump when the full bytes land.)
struct MissingMediaPlaceholder: View {
    let ref: String
    var isVideo: Bool = false
    /// Which post this blob belongs to, and who wrote it. Needed to ask the AUTHOR to put it back
    /// (and to deep-link the notification when they do). Absent where a placeholder isn't rendered
    /// inside a post — the ask simply isn't offered there rather than guessing at an author.
    var postContext: (circleId: String, postId: String, authorShort: String)?
    /// The post's full media list — how the placeholder finds this ref's `thumb:` companion.
    var mediaList: [String] = []
    /// Actions only (download / ask the author) — never read reactively, so not observed: every
    /// FeedStore publish re-rendered every placeholder on screen. What this view DOES draw from is
    /// observed below, plus `MediaArrivals` so it clears the moment the bytes land.
    private var feed: FeedStore { FeedStore.shared }
    @State private var viewID = UUID()
    @ObservedObject private var arrivals = MediaArrivals.shared
    @ObservedObject private var transfer = MediaTransferState.shared   // spinner / i-of-n / waiting / gone
    @ObservedObject private var evicted = EvictedMediaStore.shared
    @ObservedObject private var wanted = MediaWantedStore.shared

    /// The held companion image behind the placeholder: the 512px AVIF preview if the post declared
    /// one, else the ≤32KB thumb.
    ///
    /// Preview first on purpose. It is twice the thumb's resolution at a quarter of its bytes, and
    /// on a constrained link it may be the ONLY thing that arrived — a photo sent from a dead zone
    /// ships the preview and queues everything else (`docs/PREVIEW-TIER-DESIGN.md` §4.2), so this is
    /// what the recipient looks at while the full copy is still on the sender's phone.
    private var thumbImage: PlatformImage? {
        for s in MediaVariants.stills(for: ref, in: mediaList) where MediaStore.shared.hasLocalFile(s) {
            if let img = MediaStore.shared.thumbnail(s, maxDimension: 512) { return img }
        }
        return nil
    }

    var body: some View {
        ZStack {
            if bytesPresent {
                // The media is HERE. Draw nothing at all — not even the grey fill.
                //
                // `FeedImage` keeps this view mounted underneath the photo to cross-dissolve into it,
                // and in a carousel the blurred letterbox backdrop is `FeedImage`'s own `.background`.
                // An opaque fill here therefore sits BETWEEN the backdrop and the photo and paints the
                // letterbox flat grey — which is exactly what happened to the carousel backdrop. The
                // fill only ever existed to stop an empty tile looking broken, and a tile whose bytes
                // are on disk is not empty.
                Color.clear
            } else if let img = thumbImage {
                // SHARP, and with nothing over it. The thumb IS the picture, just smaller — blurring
                // it and dropping a scrim + a status line on top made a post that was loading fine
                // look broken. It sits here until the full-res bytes cross-fade in over it
                // (`FeedImage`), which is the whole progressive-loading story: small then big, never
                // "obscured then revealed".
                //
                // FIT, NOT FILL — and that difference is a card wider than the phone.
                //
                // `.scaledToFill()` returns a size that COVERS its proposal, so for any thumb wider
                // in aspect than the page it was handed it reported a width LARGER than that page.
                // Nothing upstream shrinks an oversized child: the page's `.frame(maxWidth:
                // .infinity)` grows to fit the child instead, and the `.clipShape` after it then
                // clips to the grown width — so the whole POST rendered wider than the screen, with
                // the thumb magnified and cut off at both edges. Only posts whose full-size bytes
                // had not landed reached this branch (once they land `FeedImage` draws instead),
                // which is why one post in a feed was broken and the post below it was fine.
                //
                // `.scaledToFit()` can never exceed its proposal. It is also what the full-res image
                // cross-fading in over this one uses — every caller of this placeholder renders
                // `contentMode: .fit` — so the small version now occupies exactly the rect the big
                // one will, and the swap stops re-framing the picture.
                Image(platformImage: img).resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(.secondarySystemFill))
            }
            content
        }
        .onAppear { if !bytesPresent { feed.setOnScreen(ref, true, by: viewID); VideoStreams.shared.watch(ref, in: mediaList) } }
        .onDisappear { feed.setOnScreen(ref, false, by: viewID) }
        .onChange(of: ref) { old, new in   // the author made it smaller while it was on screen
            feed.setOnScreen(old, false, by: viewID)
            if !MediaStore.shared.hasLocalFile(new) { feed.setOnScreen(new, true, by: viewID); VideoStreams.shared.watch(new, in: mediaList) }
        }
    }

    /// Over the still of a video that is not here yet. Without a word on it, a still looks like a photo; the button also
    /// loads one that waits (a hot phone).
    @ViewBuilder private var videoStatus: some View {
        if transfer.downloading.contains(ref) {
            VStack(spacing: 6) {
                ProgressView().progressViewStyle(.circular).tint(.white)
                if let p = transfer.restoreProgress[ref], p.total > 1 {
                    Text(Double(p.done) / Double(p.total), format: .percent.precision(.fractionLength(0)))
                        .font(.caption2.monospacedDigit()).foregroundStyle(.white)
                }
            }
            .padding(14).background(RoundedRectangle(cornerRadius: 14).fill(Color.black.opacity(0.45)))
        } else {
            Button { feed.downloadEvicted(ref) } label: {
                Image(systemName: "play.circle.fill").font(.system(size: 50))
                    .foregroundStyle(.white.opacity(0.92)).shadow(radius: 6)
            }
            .buttonStyle(.plain).accessibilityLabel("Play")
        }
    }

    /// White reads on a photo; secondary reads on the plain fill.
    private var overlayStyle: Color { thumbImage != nil ? .white : .secondary }

    /// The bytes are actually on disk. Trust the filesystem over the in-flight bookkeeping: if a
    /// `downloadingMedia` entry is ever left behind (a path that returns without clearing it, a
    /// restore that lands via a different route than the one that set the flag), the spinner would
    /// otherwise sit on top of media that finished — reported from the field as "media obviously
    /// downloaded and blurred, with a loading status hanging over it for a while".
    private var bytesPresent: Bool { MediaStore.shared.hasLocalFile(ref) }

    @ViewBuilder private var content: some View {
        if bytesPresent {
            // Present but the parent still had us on screen — show the preview WITHOUT any chrome;
            // the real view swaps in on the next refresh. No spinner over finished media.
            EmptyView()
        } else if isVideo, thumbImage != nil, !transfer.unavailable.contains(ref), evicted.size(ref) == nil {
            videoStatus
        } else if thumbImage != nil,
                  transfer.downloading.contains(ref) || transfer.waitingForSender.contains(ref) || transfer.findingRelay.contains(ref),
                  !transfer.unavailable.contains(ref) {
            // We are holding a picture of it and it is on its way. Show the picture. A spinner and a
            // "Waiting for sender…" caption over a photo that is visibly there reads as an error, and
            // it is not one — nothing here needs the user to do anything. The full-res version
            // cross-fades in when it lands.
            EmptyView()
        } else if transfer.downloading.contains(ref) {
            // No thumb to show, so the tile would be a blank grey box: say something.
            VStack(spacing: 8) {
                ProgressView()
                if let p = transfer.restoreProgress[ref], p.total > 1 {
                    Text("Downloading… \(p.done)/\(p.total)").font(.caption).foregroundStyle(overlayStyle)
                }
            }
        } else if transfer.findingRelay.contains(ref), !transfer.unavailable.contains(ref) {
            // This device knows no relay for the circle yet (a freshly installed device that has not
            // learned one), so nothing was asked and nothing is "missing" — say what is really
            // happening instead of blaming the sender. Android/desktop parity.
            VStack(spacing: 8) {
                ProgressView()
                Text("Finding a relay…").font(.caption).foregroundStyle(overlayStyle)
            }
        } else if transfer.waitingForSender.contains(ref), !transfer.unavailable.contains(ref) {
            // The relays answered and none holds it — the SENDER hasn't uploaded it yet. A different
            // truth from "downloading" (we aren't) and from "gone" (it never arrived anywhere). Only
            // said out loud when there is no thumb, i.e. when the tile is otherwise empty.
            VStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath").font(.title3).foregroundStyle(overlayStyle)
                Text("Waiting for sender…").font(.caption).foregroundStyle(overlayStyle)
            }
        } else if transfer.unavailable.contains(ref) {
            VStack(spacing: 8) {
                Image(systemName: "wifi.slash").font(.title2).foregroundStyle(.secondary)
                Text("No longer available").font(.caption).foregroundStyle(.secondary)
                Button("Retry") { feed.downloadEvicted(ref) }
                    .font(.caption.weight(.semibold)).buttonStyle(.borderless).tint(HavenTheme.pink)
                // A relay's retention swept this, but the AUTHOR probably still has the original.
                // Asking them is the difference between "gone" and "gone from the relay".
                // isManuallyWanted, not isWanted: the automatic sweep marks refs wanted too, and
                // showing "we'll tell you when it's back" for one of those promises a notification
                // that deliberately never comes — and hides the button that would earn it.
                if wanted.isManuallyWanted(ref) {
                    Label("We'll tell you when it's back", systemImage: "bell.fill")
                        .font(.caption2).foregroundStyle(.secondary)
                } else if let ctx = postContext {
                    Button {
                        feed.requestMediaWhenAvailable(ref: ref, circleId: ctx.circleId,
                                                       postId: ctx.postId, authorShort: ctx.authorShort,
                                                       manual: true)
                    } label: {
                        Label("Notify me when it's back", systemImage: "bell")
                    }
                    .font(.caption.weight(.semibold)).buttonStyle(.borderless).tint(HavenTheme.pink)
                }
            }
        } else if let bytes = evicted.size(ref) {
            Button { feed.downloadEvicted(ref) } label: {
                VStack(spacing: 8) {
                    Image(systemName: isVideo ? "arrow.down.circle.fill" : "arrow.down.circle.fill")
                        .font(.system(size: 34)).foregroundStyle(HavenTheme.pink)
                    Text("Download \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))")
                        .font(.caption.weight(.semibold)).foregroundStyle(.primary)
                    Text("Removed to save space").font(.caption2).foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
        } else if thumbImage != nil {
            // We are holding the picture and no bookkeeping flag says anything is wrong: the bytes are
            // simply not here YET. That is the ordinary progressive-load case and it needs no chrome —
            // the sharp thumb is already on screen and `FeedImage` cross-dissolves the full-res over it
            // when it lands, so the media just gets sharper on its own.
            //
            // This branch used to fall through to the spinner below, which is how a perfectly healthy,
            // perfectly visible photo ended up wearing "Media still loading…". A status line only earns
            // its place when the tile would otherwise be empty.
            EmptyView()
        } else {
            VStack(spacing: 8) {
                ProgressView()
                Text(isVideo ? "Video still loading…" : "Media still loading…")
                    .font(.caption).foregroundStyle(overlayStyle)
            }
        }
    }
}

// MARK: - Cleanup screen (#1) — size-sorted inventory

/// One row of the "Manage media" screen: a stored blob, its size, and the post/DM it belongs to
/// (best-effort). `isOrphan` = no live event references it (safe to delete freely). `isPinned` = kept
/// on this device, so it's shown as ineligible for cleanup.
struct MediaInventoryRow: Identifiable, Sendable {
    var id: String { ref }
    let ref: String
    let bytes: Int64
    let mtime: Date
    let kind: MediaKind?
    let circleId: String?
    let circleName: String
    let snippet: String?
    let eventMs: UInt64
    let isOrphan: Bool
    let isPinned: Bool
}

/// The size-sorted storage manager: every cached photo/video/audio blob, largest first, each mapped to
/// the post/DM it belongs to (or flagged as unused). Multi-select to free space; per-item "Keep on this
/// device" pins a blob so no cleanup ever removes it. Deleting frees only the LOCAL bytes — the post
/// stays and re-renders as a downloadable placeholder.
struct MediaCleanupView: View {
    @ObservedObject private var pinned = PinnedMediaStore.shared
    @State private var rows: [MediaInventoryRow] = []
    @State private var loading = true
    @State private var selection = Set<String>()
    @State private var working = false
    @State private var lastResult: String?

    private var totalBytes: Int64 { rows.reduce(0) { $0 + $1.bytes } }
    private var pinnedBytes: Int64 { rows.filter(\.isPinned).reduce(0) { $0 + $1.bytes } }
    private var selectedBytes: Int64 { rows.filter { selection.contains($0.ref) }.reduce(0) { $0 + $1.bytes } }

    var body: some View {
        ZStack {
            HavenBackground()
            if loading {
                ProgressView("Measuring…")
            } else if rows.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "internaldrive").font(.largeTitle).foregroundStyle(.secondary)
                    Text("No cached media").foregroundStyle(.secondary)
                }
            } else {
                List {
                    Section {
                        ForEach(rows) { row in rowView(row) }
                    } header: {
                        Text("\(rows.count) item\(rows.count == 1 ? "" : "s") · \(fmt(totalBytes))"
                             + (pinnedBytes > 0 ? " · \(fmt(pinnedBytes)) kept" : ""))
                    } footer: {
                        Text("Frees space on this device only — posts re-download on demand. Kept items stay.")
                    }
                }
                #if os(iOS)
                .listStyle(.insetGrouped)
                #endif
                .scrollContentBackground(.hidden)
            }
        }
        .navigationTitle("Manage media")
        .havenInlineNavTitle()
        .safeAreaInset(edge: .bottom) {
            if !selection.isEmpty {
                Button {
                    Task { await deleteSelected() }
                } label: {
                    HStack {
                        if working { ProgressView().tint(.white) }
                        Text(working ? "Removing…" : "Remove \(selection.count) · frees \(fmt(selectedBytes))")
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(BrandButtonStyle())
                .disabled(working)
                .padding()
                .background(.ultraThinMaterial)
            }
        }
        .task { await reload() }
    }

    @ViewBuilder private func rowView(_ row: MediaInventoryRow) -> some View {
        let selected = selection.contains(row.ref)
        HStack(spacing: 12) {
            // Selection toggle (pinned rows are ineligible — no checkbox).
            if row.isPinned {
                Image(systemName: "pin.fill").foregroundStyle(HavenTheme.pink).frame(width: 24)
            } else {
                Button {
                    if selected { selection.remove(row.ref) } else { selection.insert(row.ref) }
                } label: {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3).foregroundStyle(selected ? HavenTheme.pink : .secondary)
                }
                .buttonStyle(.plain).frame(width: 24)
            }
            thumb(row)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.circleName).font(.subheadline.weight(.medium)).lineLimit(1)
                if let s = row.snippet, !s.isEmpty {
                    Text(s).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else if row.isOrphan {
                    Text("Not linked to any post").font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    Text(fmt(row.bytes)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    Text("·").font(.caption2).foregroundStyle(.secondary)
                    Text(row.mtime, format: .relative(presentation: .named))
                        .font(.caption2).foregroundStyle(.secondary)
                    if row.isPinned {
                        Text("· Kept").font(.caption2.weight(.semibold)).foregroundStyle(HavenTheme.pink)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard !row.isPinned else { return }
            if selected { selection.remove(row.ref) } else { selection.insert(row.ref) }
        }
        .swipeActions(edge: .leading) {
            Button {
                pinned.togglePin([row.ref])
                Task { await reloadPinnedFlags() }
            } label: {
                Label(row.isPinned ? "Unkeep" : "Keep", systemImage: row.isPinned ? "pin.slash" : "pin")
            }.tint(HavenTheme.pink)
        }
    }

    @ViewBuilder private func thumb(_ row: MediaInventoryRow) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(Color(.tertiarySystemFill))
            if row.kind == .audio {
                Image(systemName: "waveform").foregroundStyle(.secondary)
            } else if let img = MediaStore.shared.thumbnail(row.ref, maxDimension: 120) {
                Image(platformImage: img).resizable().scaledToFill()
            } else {
                Image(systemName: row.kind == .video ? "video.fill" : "photo.fill").foregroundStyle(.secondary)
            }
            if row.kind == .video {
                Image(systemName: "play.circle.fill").foregroundStyle(.white.opacity(0.9)).shadow(radius: 2)
            }
        }
        .frame(width: 48, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func fmt(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

    private func reload() async {
        loading = true
        rows = await FeedStore.shared.mediaInventory()
        // Prune selections that no longer exist.
        selection = selection.intersection(Set(rows.map(\.ref)))
        loading = false
    }
    /// Re-fetch just the pinned flags without a full re-measure (after a pin toggle).
    private func reloadPinnedFlags() async {
        let pinnedRefs = pinned.refs
        rows = rows.map { r in
            MediaInventoryRow(ref: r.ref, bytes: r.bytes, mtime: r.mtime, kind: r.kind, circleId: r.circleId,
                              circleName: r.circleName, snippet: r.snippet, eventMs: r.eventMs,
                              isOrphan: r.isOrphan, isPinned: pinnedRefs.contains(r.ref))
        }
        // A newly-pinned row can't stay selected.
        selection = selection.subtracting(pinnedRefs)
    }

    private func deleteSelected() async {
        working = true
        let chosen = rows.filter { selection.contains($0.ref) && !$0.isPinned }
        let freed = await FeedStore.shared.deleteSelectedMedia(chosen)
        lastResult = "Freed \(fmt(freed))"
        selection.removeAll()
        working = false
        await reload()
    }
}

/// A self-loading feed thumbnail. Shows the cached bitmap instantly if it's resident, otherwise decodes it
/// OFF the main thread (`thumbnailAsync`) and swaps it into JUST this view — never a global feed refresh.
/// That's what lets a fast scroll neither hitch (no main-thread decode) NOR flash (a finished decode
/// re-renders only this cell, not the whole feed + every blurred backdrop). `.task(id: ref)` reloads it
/// correctly when a lazy cell is reused for a different post.
struct FeedImage<Placeholder: View>: View {
    let ref: String
    var maxDimension: CGFloat = 1200
    var contentMode: ContentMode = .fit
    @ViewBuilder var placeholder: () -> Placeholder
    @State private var img: PlatformImage?
    @State private var loadedRef: String?
    @State private var shown = false   // drives an OPACITY-only fade (never a layout animation)

    var body: some View {
        // ZStack, not a Group that swaps branches: the placeholder holds the thumbnail, so swapping
        // it OUT the instant the full-res image mounts cut to an empty tile and then faded the photo
        // in from nothing. Keeping it underneath and fading its opacity to 0 makes the same moment a
        // cross-dissolve from the small version to the big one.
        //
        // Fade via opacity ONLY — an `.animation(value:)`/`.transition` on a view being INSERTED into
        // a scrolling LazyVStack bleeds into the cell's LAYOUT and jitters the scroll position. Both
        // layers here are permanently mounted, so nothing about this can move layout.
        ZStack {
            placeholder()
                .opacity(shown ? 0 : 1)
                .allowsHitTesting(!shown)
            if let img, loadedRef == ref {
                Image(platformImage: img).resizable().aspectRatio(contentMode: contentMode)
                    .opacity(shown ? 1 : 0)
                    .onAppear { withAnimation(.easeOut(duration: 0.22)) { shown = true } }
            }
        }
        .task(id: ref) {
            shown = false
            if let cached = MediaStore.shared.cachedThumbnail(ref, maxDimension: maxDimension) {
                img = cached; loadedRef = ref; shown = true; return   // already resident → no fade needed
            }
            img = nil; loadedRef = nil
            let decoded = await MediaStore.shared.thumbnailAsync(ref, maxDimension: maxDimension)
            if !Task.isCancelled { img = decoded; loadedRef = ref }
        }
    }
}

// MARK: - Composer attachment tile

/// The preview tile for one staged attachment, shared by the post composer and the DM composer.
///
/// It draws something for EVERY attachment, unconditionally. Both trays used to require a decoded
/// bitmap before they drew anything, with no final `else` — so an attachment with no pixels to show
/// simply vanished from the composer. A freshly compressed video hits that exactly: `prepareVideo`
/// caches the item with `image: nil` whenever `AVAssetImageGenerator` can't cut a poster frame from
/// the encoded file, and `thumbnail(_:maxDimension:)` then returns nil now AND on every retry. The
/// clip was attached and would have posted fine — the composer just never said so, which from the
/// outside is indistinguishable from the attach having failed. (The DM tray additionally showed
/// nothing at all for files, and iterated the raw ref list so companion markers appeared as chips.)
///
/// A tile you can't see is an attachment you don't trust. So: the picture when there is one, a
/// labelled glyph when there isn't.
/// The tile a picked item occupies while it is still being read and optimized off-main: the same
/// footprint as `ComposerAttachmentTile`, a spinner, and the word "Preparing" so the person can see
/// the picker did take their selection. One per item; retired as each one lands.
struct ComposerPendingTile: View {
    var size: CGFloat = 56
    var cornerRadius: CGFloat = 10

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color(.tertiarySystemFill))
            .overlay {
                VStack(spacing: 3) {
                    ProgressView().controlSize(.small)
                    if size >= 56 {
                        Text("Preparing").font(.system(size: 9)).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(width: size, height: size)
            .accessibilityLabel(Text("Preparing attachment"))
    }
}

struct ComposerAttachmentTile: View {
    let ref: String
    /// The whole staged list, so a video can borrow the poster/thumb companion its bundle declared.
    var media: [String] = []
    var size: CGFloat = 56
    /// Observed so the tile upgrades from glyph to poster the moment an off-main poster generation
    /// finishes and calls `scheduleRefresh()`.
    @ObservedObject private var feed = FeedStore.shared

    var body: some View {
        Group {
            if let img = previewImage {
                Image(platformImage: img).resizable().scaledToFill()
            } else {
                Rectangle().fill(Color(.tertiarySystemFill)).overlay { glyphStack }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    /// Refs we have already reported as having no preview. Returns true the FIRST time only.
    private static let missLock = NSLock()
    nonisolated(unsafe) private static var reportedMisses: Set<String> = []
    private static func notePreviewMiss(_ ref: String) -> Bool {
        missLock.lock(); defer { missLock.unlock() }
        guard !reportedMisses.contains(ref) else { return false }
        reportedMisses.insert(ref)
        if reportedMisses.count > 256 { reportedMisses.removeFirst() }
        return true
    }

    private var previewImage: PlatformImage? {
        // Prefer the poster/thumb companion the bundle already declared. For a just-encoded video that
        // JPEG is a content-addressed image sitting on disk RIGHT NOW, while `thumbnail(ref:)` has to
        // run AVAssetImageGenerator against the video off-main and returns nil until it lands.
        let companion = MediaVariants.poster(for: ref, in: media) ?? MediaVariants.thumb(for: ref, in: media)
        if let c = companion, let img = MediaStore.shared.thumbnail(c, maxDimension: 160) { return img }
        if let img = MediaStore.shared.thumbnail(ref, maxDimension: 160) { return img }
        // Nothing to draw. Say exactly WHICH lookup came up empty — a tile that silently falls back
        // to its glyph is indistinguishable from a tile whose poster merely hasn't landed yet, and
        // guessing between those has already cost two wrong fixes.
        //
        // ONCE PER REF. A SwiftUI body re-evaluates constantly, and this fired on every pass — dozens
        // of identical lines a second in the console, which is the same "diagnostic that is itself a
        // cost" problem as the poster retry storm below it.
        guard Self.notePreviewMiss(ref) else { return nil }
        HavenLog.sync("composer tile: no preview for \(ref.prefix(16)) " +
            "kind=\(MediaKind(ref: ref).map(String.init(describing:)) ?? "nil") " +
            "companion=\(companion?.prefix(16) ?? "none") " +
            "companionOnDisk=\(companion.map { MediaStore.shared.hasLocalFile($0) } ?? false) " +
            "refOnDisk=\(MediaStore.shared.hasLocalFile(ref)) " +
            "cachedItemImage=\(MediaStore.shared.item(ref)?.image != nil) " +
            "media=\(media.map { String($0.prefix(12)) })")
        return nil
    }

    @ViewBuilder private var glyphStack: some View {
        let kind = MediaKind(ref: ref)
        VStack(spacing: 2) {
            Image(systemName: Self.glyph(kind)).font(.title3).foregroundStyle(.secondary)
            Text(Self.label(kind)).font(.system(size: 9)).foregroundStyle(.secondary)
        }
    }

    static func glyph(_ kind: MediaKind?) -> String {
        switch kind {
        case .video: return "video.fill"
        case .audio: return "waveform"
        case .image: return "photo"
        case .file:  return "doc.zipper"
        case nil:    return "paperclip"
        }
    }

    static func label(_ kind: MediaKind?) -> String {
        switch kind {
        case .video: return "Video"
        case .audio: return "Voice"
        case .image: return "Photo"
        case .file:  return "File"
        case nil:    return "Attached"
        }
    }
}
