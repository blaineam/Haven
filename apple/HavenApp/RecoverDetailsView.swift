import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// "Recover details" for one post, or for everything I shared (Settings, Storage).
struct RecoverDetailsView: View {
    /// The photos and videos of one post; nil = all of mine.
    var post: [String]?

    @ObservedObject private var recover = RecoverDetails.shared
    @Environment(\.openURL) private var openURL
    @State private var showPicker = false
    @State private var pickFor: String?
    @State private var picked: PhotosPickerItem?
    @State private var wrongPick = false

    /// What is being worked on or has an answer, then the rest.
    private var refs: [String] {
        if let post { return post }
        let asked = recover.asking.keys.sorted()
        let started = recover.order.filter { !asked.contains($0) }
        let known = Set(asked + started)
        return asked + started + (recover.offered ?? []).filter { !known.contains($0) }
    }

    var body: some View {
        List {
            Section {
                intro
                if recover.access == .closed || recover.access == .partly { accessNote }
                if recover.running { progress } else { startButton }
            } footer: {
                Text("The post keeps its place, date, comments and reactions, and nobody gets an alert. Friends keep the copy they have until the better one is ready for them. If an original is gone, the post stays as it is.")
            }
            if !refs.isEmpty {
                Section { ForEach(refs, id: \.self) { row($0) } }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #endif
        .scrollContentBackground(.hidden)
        .background { HavenBackground() }
        .navigationTitle("Recover details")
        .havenInlineNavTitle()
        .task {
            recover.checkSizes(asked: true)
            if post == nil { await recover.scan() }
        }
        .photosPicker(isPresented: $showPicker, selection: $picked,
                      matching: pickFor.flatMap { MediaKind(ref: $0) } == .image ? .images : .videos,
                      preferredItemEncoding: .current)
        .onChange(of: picked) { _, item in
            guard let item, let ref = pickFor else { return }
            picked = nil
            Task {
                guard let file = try? await item.loadTransferable(type: RecoverPickedFile.self) else { return }
                if await !recover.use(file.url, for: ref) { wrongPick = true }
            }
        }
        .alert("That one looks different", isPresented: $wrongPick) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Haven only uses an original that shows the same as the post.")
        }
    }

    private var intro: some View {
        Label {
            Text("Haven finds the originals in your photo library, compresses them again with better quality, and updates the posts.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "wand.and.stars").foregroundStyle(HavenTheme.pink)
        }
    }

    @ViewBuilder private var startButton: some View {
        if let post {
            Button { Task { await recover.start(post, one: true) } } label: {
                Label("Recover details", systemImage: "sparkles")
            }
            .accessibilityIdentifier("recover.start")
        } else if recover.scanning || recover.offered == nil {
            HStack(spacing: 10) { ProgressView().controlSize(.small); Text("Checking your shared media…").foregroundStyle(.secondary) }
        } else if let offered = recover.offered, !offered.isEmpty {
            Button { Task { await recover.start(offered) } } label: {
                Label("Recover details (\(offered.count))", systemImage: "sparkles")
            }
            .accessibilityIdentifier("recover.start")
        } else if recover.asking.isEmpty {
            Label("Nothing you shared needs this.", systemImage: "checkmark.circle").foregroundStyle(.secondary)
        }
    }

    private var progress: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                switch recover.pause {
                case .call: Text("Waiting for your call to end")
                case .heat: Text("Waiting for this device to cool down")
                case nil: Text("\(recover.ledger.queue.count) left")
                }
                Text("Keep Haven open. If you leave, it goes on when you come back.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Stop") { recover.stop() }.buttonStyle(.borderless)
        }
    }

    private var accessNote: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(recover.access == .partly
                 ? "Haven can only see some of your photos, so it may not find every original."
                 : "Haven can't look in your photo library, so it can only use larger copies it still has. You can also choose an original yourself.")
                .font(.callout)
            Button("Open Settings") {
                #if os(iOS)
                if let u = URL(string: UIApplication.openSettingsURLString) { openURL(u) }
                #else
                if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") { openURL(u) }
                #endif
            }
            .buttonStyle(.borderless)
        }
    }

    // MARK: one photo or video

    @ViewBuilder private func row(_ ref: String) -> some View {
        if let source = recover.asking[ref] {
            RecoverQuestion(ref: ref, source: source)
        } else {
            HStack(spacing: 12) {
                RecoverThumb(ref: ref)
                VStack(alignment: .leading, spacing: 4) {
                    status(recover.steps[ref], video: MediaKind(ref: ref) == .video)
                    if mayPick(recover.steps[ref]) {
                        Button("Choose the original…") { pickFor = ref; showPicker = true }.font(.callout).buttonStyle(.borderless)
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func mayPick(_ step: RecoverDetails.Step?) -> Bool {
        switch step {
        case .finished(.gone), .finished(.noAccess), .finished(.later(.cloud)): true
        default: false
        }
    }

    @ViewBuilder private func status(_ step: RecoverDetails.Step?, video: Bool) -> some View {
        switch step {
        case nil: Text(video ? "Video" : "Photo").foregroundStyle(.secondary)
        case .waiting: Text("Waiting").foregroundStyle(.secondary)
        case .looking: working("Looking for the original…")
        case .downloading(let p):
            VStack(alignment: .leading, spacing: 4) {
                Text("Downloading the original from iCloud…")
                ProgressView(value: p).progressViewStyle(.linear)
            }
        case .comparing: working("Comparing…")
        case .compressing: working("Compressing…")
        case .finished(let r): outcome(r)
        }
    }

    private func working(_ text: LocalizedStringKey) -> some View {
        HStack(spacing: 8) { ProgressView().controlSize(.small); Text(text) }
    }

    @ViewBuilder private func outcome(_ r: RecoverFlow.Result) -> some View {
        switch r {
        case .better(let from, let to):
            VStack(alignment: .leading, spacing: 2) {
                Label("Details recovered", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                if from > 0 { Text(verbatim: "\(size(from)) → \(size(to))").font(.caption).foregroundStyle(.secondary) }
            }
        case .corrected(let from, let to):
            VStack(alignment: .leading, spacing: 2) {
                Label("Made the right size", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                if from > 0 { Text(verbatim: "\(size(from)) → \(size(to))").font(.caption).foregroundStyle(.secondary) }
            }
        case .tooLarge: note("The new copy came out too large, so the post stays as it is.")
        case .fine: Label("Already looks like the original", systemImage: "checkmark.circle").foregroundStyle(.secondary)
        case .noGain: Label("A new copy wouldn't look better", systemImage: "checkmark.circle").foregroundStyle(.secondary)
        case .gone: note("No original found. The post stays as it is.")
        case .noAccess: note("Haven can't look in your photo library.")
        case .notHere: note("This isn't on this device. Open the post to load it, then try again.")
        case .later(.cloud): note("iCloud didn't send the original. Try again later.")
        case .later(.wifi): note("The original is in iCloud. Try again on Wi-Fi.")
        case .later(.space): note("There isn't enough free space on this device.")
        case .later(.interrupted), .failed: note("This didn't work. The post stays as it is, and you can try again.")
        case .unused: note("No post of yours shows this any more.")
        case .ask: note("Is this the same?")
        }
    }
    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    private func size(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
}

/// Nearly sure isn't sure: the person sees both and decides.
private struct RecoverQuestion: View {
    let ref: String
    let source: RecoverSource
    @State private var original: PlatformImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Is this the same?").font(.headline)
            HStack(alignment: .top, spacing: 12) {
                side("In your post") { RecoverThumb(ref: ref, side: 130) }
                side("In Photos") {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10).fill(Color(.tertiarySystemFill))
                        if let original { Image(platformImage: original).resizable().scaledToFit() }
                    }
                    .frame(width: 130, height: 130).clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
            Text("If you used a filter, the recovered one won't have it.").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 16) {
                Button("Use this original") { RecoverDetails.shared.answer(ref, same: true) }.fontWeight(.semibold)
                Button("Keep the post as it is") { RecoverDetails.shared.answer(ref, same: false) }.foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
        .task {
            if case .photos(let id, _) = source.place, let cg = await RecoverDetails.shared.library.thumbnail(id) { original = PlatformImage(cgImage: cg) }
        }
    }

    private func side<V: View>(_ title: LocalizedStringKey, @ViewBuilder _ picture: () -> V) -> some View {
        VStack(alignment: .leading, spacing: 4) { picture(); Text(title).font(.caption).foregroundStyle(.secondary) }
            .accessibilityElement(children: .combine)
    }
}

private struct RecoverThumb: View {
    let ref: String
    var side: CGFloat = 56
    @State private var image: PlatformImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: side > 100 ? 10 : 8).fill(Color(.tertiarySystemFill))
            if let image {
                if side > 100 { Image(platformImage: image).resizable().scaledToFit() } else { Image(platformImage: image).resizable().scaledToFill() }
            }
            if MediaKind(ref: ref) == .video {
                Image(systemName: "play.fill").font(.caption).foregroundStyle(.white).shadow(radius: 3)
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: side > 100 ? 10 : 8))
        .task(id: ref) { image = await MediaStore.shared.thumbnailAsync(ref, maxDimension: side > 100 ? 360 : 160) }
        .accessibilityHidden(true)
    }
}

/// From a post's own menu.
struct RecoverDetailsSheet: View {
    /// As they were when this was opened: once one is recovered, the post names the new copy.
    @State private var refs: [String]
    @Environment(\.dismiss) private var dismiss
    init(refs: [String]) { _refs = State(initialValue: refs) }

    var body: some View {
        NavigationStack {
            RecoverDetailsView(post: refs)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .macSheetFrame()
    }
}

/// The picked file, copied where Haven can read it: the picker's own goes away.
private struct RecoverPickedFile: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { try copy($0) }
        FileRepresentation(importedContentType: .image) { try copy($0) }
    }
    private static func copy(_ received: ReceivedTransferredFile) throws -> RecoverPickedFile {
        let to = RecoverFrames.scratch(received.file.pathExtension)
        try FileManager.default.copyItem(at: received.file, to: to)
        return RecoverPickedFile(url: to)
    }
}
