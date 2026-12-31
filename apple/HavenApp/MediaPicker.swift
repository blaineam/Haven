import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

#if !os(macOS)

/// A friendly photo/video picker (Photos library). Works in the Simulator, so the
/// whole attach → seal → feed path is verifiable without a camera. Returns media
/// refs registered in `MediaStore`.
///
/// Every picked item gets its place in the draft the moment the person taps Add, before a byte has been read
/// (`PendingAttachment`), and each is swapped for the real thing as soon as IT is ready. A photo picked after a long
/// video shows up at once, in its place; it used to wait until every video before it was compressed. Items are
/// read and optimized OFF the main thread (`MediaStore.prepareImage`).
struct MediaPicker: UIViewControllerRepresentable {
    /// The draft's media list.
    @Binding var media: [String]
    /// Max items this pick may add (the composer's remaining slots under the per-post limit).
    var limit: Int = 30
    /// Plus's per-post higher-quality compression mode (photos and videos picked now).
    var highQuality: Bool = false
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())   // names the item picked; asks for no permission
        config.filter = .any(of: [.images, .videos])
        config.selectionLimit = max(1, limit)
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ vc: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: MediaPicker
        private var finished = false
        init(_ parent: MediaPicker) { self.parent = parent }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            // Tapping "Add" more than once before the picker dismissed fired this delegate twice, so
            // every selected item was added to the post 2× (the doubled photos/videos). Process the
            // selection exactly once.
            guard !finished else { return }
            finished = true
            let providers = results.map(\.itemProvider)
            // KICK OFF every transfer NOW, while the picker's data connection is still live — the in-flight
            // loads survive dismissal. THEN dismiss immediately, so a big video copy never leaves the
            // picker frozen on screen ("can't select a video or dismiss"). Loading AFTER dismiss fails —
            // the Photos picker's out-of-process connection is gone, so nothing attaches (the build-142
            // regression).
            guard !providers.isEmpty else { parent.dismiss(); return }
            var places = parent.media
            let tokens = DraftLanding.reserve(providers.count, in: &places)
            parent.media = places
            MediaProcessing.shared.announce(videos: providers.filter(Coordinator.isVideo).count)
            // The circle's optimize setting is main-actor state; read it once here and carry it to the
            // decode queue rather than hopping back for every item.
            let optimize = CircleSettingsStore.shared.autoOptimize(FeedStore.shared.activeCircleId)
            let draft = parent.$media
            for (token, result) in zip(tokens, results) {
                Coordinator.loadRefs(from: result.itemProvider, token: token, optimize: optimize, highQuality: parent.highQuality) { refs in
                    DispatchQueue.main.async {
                        RecoverDetails.remember(refs, from: result.assetIdentifier)
                        DraftLanding.settle(token, with: refs, in: draft)
                    }
                }
            }
            parent.dismiss()
        }

        /// Same choice `loadRefs` makes: a Live Photo is a picture.
        private static func isVideo(_ p: NSItemProvider) -> Bool {
            preferredImageType(p) == nil && p.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
        }

        /// Heavy image DECODE is serialized on this queue so picking many high-res photos can't decode
        /// them all into memory at once (a past OOM). The lightweight data/file transfers still overlap.
        /// `.userInitiated`: the person is watching placeholders and waiting on exactly this work.
        private static let decodeQueue = DispatchQueue(label: "haven.mediapicker.decode", qos: .userInitiated)

        /// The representation to ask the provider for. A rendered image (HEIC/JPEG) over a RAW one when
        /// the asset offers both; a ProRAW asset's `.current` representation is the 70 MB DNG, whose
        /// decode is the single most expensive thing this path can do. Nil when the item isn't an image.
        private static func preferredImageType(_ provider: NSItemProvider) -> String? {
            let images = provider.registeredTypeIdentifiers.compactMap(UTType.init).filter { $0.conforms(to: .image) }
            guard !images.isEmpty else {
                return provider.canLoadObject(ofClass: PlatformImage.self) ? UTType.image.identifier : nil
            }
            // A GIF, WebP or HEIC sequence before a still made from it.
            let animated = images.first { !$0.conforms(to: .png) && AnimatedMedia.movingType([$0.identifier]) != nil }
            return (animated ?? images.first { !$0.conforms(to: .rawImage) } ?? images[0]).identifier
        }

        /// Load one picker item to one or more stored media refs via completion handlers, so the
        /// transfer is initiated synchronously (connection still live) and survives the picker's
        /// dismissal. Videos return a bundle (poster + optimized + optional original).
        ///
        /// What it is made from is kept under `token` until it is ready (`PostingFiles`): Post can be tapped before
        /// that, and the post goes out even if Haven is quit in between.
        private static func loadRefs(from provider: NSItemProvider, token: String, optimize: Bool, highQuality: Bool = false,
                                     completion: @escaping ([String]) -> Void) {
            if let type = preferredImageType(provider) {
                // FILE representation: the bytes stay on disk and ImageIO decodes them straight to the
                // target size, so a 48 MP frame never has to exist in memory as pixels. The URL is only
                // valid inside the handler — copy it out first.
                provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                    guard let url else { loadImageData(from: provider, optimize: optimize, highQuality: highQuality, completion: completion); return }
                    guard let tmp = PostingFiles.place(url, for: token) else {
                        loadImageData(from: provider, optimize: optimize, highQuality: highQuality, completion: completion); return
                    }
                    decodeQueue.async {
                        let prepared = MediaStore.prepareImage(fileURL: tmp, optimize: optimize, highQuality: highQuality)
                        try? FileManager.default.removeItem(at: tmp)
                        guard let prepared else {
                            HavenLog.sync("picker: ImageIO could not read \(type); falling back to a decoded image")
                            loadImageData(from: provider, optimize: optimize, highQuality: highQuality, completion: completion); return
                        }
                        DispatchQueue.main.async { completion([MediaStore.shared.adopt(prepared)]) }
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                provider.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { url, _ in
                    guard let url else {
                        Task { @MainActor in MediaProcessing.shared.withdraw() }
                        completion([]); return
                    }
                    // Copy out of the temporary location before it's reclaimed.
                    guard let dest = PostingFiles.place(url, for: token) else {
                        Task { @MainActor in MediaProcessing.shared.withdraw() }
                        completion([]); return
                    }
                    Task { @MainActor in
                        let bundle = await MediaStore.shared.prepareVideo(url: dest, highQuality: highQuality, work: PostingFiles.work(token), stop: PostingFiles.stop(token))
                        completion(bundle.isEmpty ? [] : bundle.mediaRefs)
                    }
                }
            } else {
                completion([])
            }
        }

        /// Fallbacks for a provider that won't vend a file: the raw bytes (still prepared off-main,
        /// GPS intact), then — some providers only vend a decoded image — the legacy on-main path
        /// (no GPS available then).
        private static func loadImageData(from provider: NSItemProvider, optimize: Bool, highQuality: Bool = false,
                                          completion: @escaping ([String]) -> Void) {
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                decodeQueue.async {
                    if let data, let prepared = MediaStore.prepareImage(data: data, optimize: optimize, highQuality: highQuality) {
                        DispatchQueue.main.async { completion([MediaStore.shared.adopt(prepared)]) }
                    } else {
                        provider.loadObject(ofClass: PlatformImage.self) { obj, _ in
                            guard let img = obj as? PlatformImage else { completion([]); return }
                            DispatchQueue.main.async { completion([MediaStore.shared.addImage(img)]) }
                        }
                    }
                }
            }
        }
    }
}

#endif

#if os(macOS)

/// macOS photo/video picker — the **Photos library** (PHPickerViewController, macOS 13+), matching
/// iOS. (The file browser is a separate `FilePicker`, offered as the "Files…" attach option.)
struct MediaPicker: NSViewControllerRepresentable {
    /// The draft's media list; places are held in it as on iOS.
    @Binding var media: [String]
    /// Max items this pick may add (the composer's remaining slots under the per-post limit).
    var limit: Int = 30
    /// As on iOS, for videos; the Mac picker adds photos at full quality already.
    var highQuality: Bool = false
    @Environment(\.dismiss) private var dismiss

    func makeNSViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .any(of: [.images, .videos])
        config.selectionLimit = max(1, limit)
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateNSViewController(_ vc: PHPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: MediaPicker
        private var finished = false
        init(_ parent: MediaPicker) { self.parent = parent }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard !finished else { return }
            finished = true
            let providers = results.map(\.itemProvider)
            var places = parent.media
            let tokens = DraftLanding.reserve(providers.count, in: &places)
            parent.media = places
            let draft = parent.$media, highQuality = parent.highQuality
            let videos = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.movie.identifier) }.count
            MediaProcessing.shared.announce(videos: videos)
            // READ before dismissing — the item providers stop vending data once the picker is torn down, so
            // dismissing first attaches nothing. Compressing a video needs only its copy, so that comes after.
            Task { @MainActor [weak self] in
                var clips: [(token: String, file: URL, asset: String?)] = []
                for (token, result) in zip(tokens, results) {
                    let provider = result.itemProvider
                    if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                        let dest: URL? = await withCheckedContinuation { cont in
                            provider.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { url, _ in
                                guard let url else { cont.resume(returning: nil); return }
                                cont.resume(returning: PostingFiles.place(url, for: token))
                            }
                        }
                        if let dest { clips.append((token, dest, result.assetIdentifier)) } else {
                            MediaProcessing.shared.withdraw()
                            DraftLanding.settle(token, with: [], in: draft)
                        }
                    } else {
                        // As an image object only its first frame would be left.
                        if let data = await AnimatedMedia.data(from: provider), let ref = await AnimatedMedia.attach(data, highQuality: highQuality) {
                            RecoverDetails.remember([ref], from: result.assetIdentifier)
                            DraftLanding.settle(token, with: [ref], in: draft)
                            continue
                        }
                        var img: PlatformImage?
                        if provider.canLoadObject(ofClass: PlatformImage.self) {
                            img = await withCheckedContinuation { cont in
                                provider.loadObject(ofClass: PlatformImage.self) { obj, _ in cont.resume(returning: obj as? PlatformImage) }
                            }
                        }
                        let refs = img.map { [MediaStore.shared.addImage($0)] } ?? []
                        RecoverDetails.remember(refs, from: result.assetIdentifier)
                        DraftLanding.settle(token, with: refs, in: draft)
                    }
                }
                self?.parent.dismiss()
                for clip in clips {
                    let bundle = await MediaStore.shared.prepareVideo(url: clip.file, highQuality: highQuality, work: PostingFiles.work(clip.token),
                                                                            stop: PostingFiles.stop(clip.token))
                    RecoverDetails.remember(bundle.mediaRefs, from: clip.asset)
                    DraftLanding.settle(clip.token, with: bundle.mediaRefs, in: draft)
                }
            }
        }
    }
}

/// macOS file-browser picker (the "Files…" attach option) — photos, videos, arbitrary files, and
/// folders (folders are zipped). Same surface as the iOS Files importer.
struct FilePicker: View {
    var onPicked: ([String]) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Color.clear
            .onAppear {
                DispatchQueue.main.async {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.image, .movie, .item, .data, .archive]
                    panel.allowsMultipleSelection = true
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = true
                    panel.message = "Choose photos, videos, files, or folders to share"
                    panel.prompt = "Add"
                    guard panel.runModal() == .OK else { dismiss(); return }
                    let urls = panel.urls
                    Task { @MainActor in
                        onPicked(await MediaImport.importURLs(urls))
                        dismiss()
                    }
                }
            }.havenPausesPostAudio()
    }
}

#endif

/// Shared import path for Files-app / NSOpenPanel picks: images, videos (with poster/original
/// bundle), and everything else as a zipped `file_` attachment (folders included).
@MainActor
enum MediaImport {
    private static func type(_ url: URL) -> UTType? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
    }
    private static func isMedia(_ url: URL) -> Bool { type(url).map { $0.conforms(to: .movie) || $0.conforms(to: .image) } ?? false }

    /// What becomes one attachment each: every photo or video by itself, all other files together.
    static func batches(_ urls: [URL]) -> [[URL]] {
        let rest = urls.filter { !isMedia($0) }
        return urls.filter(isMedia).map { [$0] } + (rest.isEmpty ? [] : [rest])
    }
    /// A photo or video is copied to where it outlasts a quit (`PostingFiles`); other files stay where they are.
    static func keep(_ batch: [URL], for token: String) -> [URL] {
        guard batch.count == 1, let url = batch.first, isMedia(url) else { return batch }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return PostingFiles.place(url, for: token).map { [$0] } ?? batch
    }

    static func importURLs(_ urls: [URL], work: URL? = nil, stop: StopFlag? = nil) async -> [String] {
        var refs: [String] = []
        // Non-media files/folders are batched into ONE zip so attaching a folder + a PDF doesn't
        // produce two separate posts' worth of blobs when the user meant "these things".
        var archiveBatch: [URL] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            if isDir.boolValue {
                archiveBatch.append(url)
                continue
            }
            let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
            if let type, type.conforms(to: .movie) {
                let bundle = await MediaStore.shared.prepareVideo(url: url, work: work, stop: stop)
                if !bundle.isEmpty { refs.append(contentsOf: bundle.mediaRefs) }
            } else if let type, type.conforms(to: .image), let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                      let ref = await AnimatedMedia.attach(data) {
                refs.append(ref)
            } else if let type, type.conforms(to: .image), let img = Self.loadImage(url) {
                refs.append(MediaStore.shared.addImage(img))
            } else {
                // Not an image/movie — zip it (and any siblings in the batch).
                archiveBatch.append(url)
            }
        }
        if !archiveBatch.isEmpty {
            let name = archiveBatch.count == 1
                ? archiveBatch[0].deletingPathExtension().lastPathComponent
                : "files"
            let ref = MediaStore.shared.addFileArchive(urls: archiveBatch, name: name)
            if !ref.isEmpty { refs.append(ref) }
        }
        return refs
    }

    private static func loadImage(_ url: URL) -> PlatformImage? {
        #if os(macOS)
        return PlatformImage(contentsOf: url)
        #else
        if let data = try? Data(contentsOf: url) { return PlatformImage(data: data) }
        return PlatformImage(contentsOfFile: url.path)
        #endif
    }
}
