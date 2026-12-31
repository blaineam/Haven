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
    @State private var comparing: Compared?
    private struct Compared: Identifiable { let id: String; let why: RecoverFlow.NoGain }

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
        .sheet(item: $comparing) { RecoverCompare(ref: $0.id, why: $0.why) }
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
            soFar
        } else if recover.scanning || recover.offered == nil {
            HStack(spacing: 10) { ProgressView().controlSize(.small); Text("Checking your shared media…").foregroundStyle(.secondary) }
        } else if let offered = recover.offered, !offered.isEmpty {
            Button { Task { await recover.start(offered) } } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Recover details (\(offered.count))", systemImage: "sparkles")
                    let all = offered.compactMap { recover.bytes[$0] }.reduce(0, +)
                    if all > 0 { Text("Together \(size(all)) now").font(.caption).foregroundStyle(.secondary) }
                }
            }
            .accessibilityIdentifier("recover.start")
            soFar
        } else if recover.asking.isEmpty {
            if recover.withoutOriginal == 0 {
                Label("Nothing you shared needs this.", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            }
            soFar
        }
        if post == nil, !recover.scanning, recover.withoutOriginal > 0 {
            Text("Left out because no original was found: \(recover.withoutOriginal). Haven looks again when your photo library changes.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// What the finished ones weighed, and weigh now.
    @ViewBuilder private var soFar: some View {
        let t = recover.tally
        if t.done > 0, t.before > 0 {
            Text(recover.running ? "So far \(size(t.before)) became \(size(t.after))" : "\(size(t.before)) became \(size(t.after))")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var progress: some View {
        let t = recover.tally
        return HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                if recover.stopping {
                    Text("Stopping after this one…")
                } else {
                    switch recover.pause {
                    case .call: Text("Waiting for your call to end")
                    case .heat: Text("Waiting for this device to cool down")
                    case nil: Text("\(t.done) of \(t.total) done")
                    }
                }
                ProgressView(value: overall(t)).progressViewStyle(.linear)
                soFar
                Text("Keep Haven open. If you leave, it goes on when you come back.").font(.caption).foregroundStyle(.secondary)
            }
            if !recover.stopping { Button("Stop") { recover.stop() }.buttonStyle(.borderless) }
        }
        .accessibilityIdentifier("recover.progress")
    }

    /// The one under way counts for as far as it is, so that one long video moves this bar too.
    private func overall(_ t: RecoverTally) -> Double {
        guard t.total > 0 else { return 0 }
        var part = 0.0
        for s in recover.steps.values { if case .compressing(let p) = s, p.pass == 1 { part = max(part, (p.fraction ?? 0) * 0.9) } else if case .compressing = s { part = 0.9 } }
        return min(1, (Double(t.done) + part) / Double(t.total))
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
                    status(recover.steps[ref], ref)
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

    @ViewBuilder private func status(_ step: RecoverDetails.Step?, _ ref: String) -> some View {
        switch step {
        case nil:
            Text(MediaKind(ref: ref) == .video ? "Video" : "Photo").foregroundStyle(.secondary)
            weight(ref)
        case .waiting:
            Text("Waiting").foregroundStyle(.secondary)
            weight(ref)
        case .looking: working("Looking for the original…")
        case .searching(let p):
            VStack(alignment: .leading, spacing: 4) {
                Text("Looking for the original…")
                ProgressView(value: p).progressViewStyle(.linear)
            }
        case .downloading(let p):
            VStack(alignment: .leading, spacing: 4) {
                Text("Downloading the original from iCloud…")
                ProgressView(value: p).progressViewStyle(.linear)
            }
        case .comparing: working("Comparing…")
        case .compressing(let pace):
            TimelineView(.periodic(from: .now, by: 1)) { _ in compressing(pace, quiet: pace.isQuiet(now: ProcessInfo.processInfo.systemUptime)) }
        case .finished(let r): outcome(r, ref)
        }
    }

    @ViewBuilder private func weight(_ ref: String) -> some View {
        if let b = recover.bytes[ref] { Text(verbatim: size(b)).font(.caption).foregroundStyle(.secondary) }
    }

    @ViewBuilder private func compressing(_ pace: RecoverPace, quiet: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let f = pace.fraction {
                Text(pace.pass > 1 ? "Compressing once more… \(percent(f))" : "Compressing… \(percent(f))").monospacedDigit()
                ProgressView(value: f).progressViewStyle(.linear)
            } else {
                working(pace.pass > 1 ? "Compressing once more…" : "Trying out the best settings…")
            }
            if quiet {
                Text("This one stopped moving. Haven starts it again by itself.").font(.caption).foregroundStyle(.orange)
            } else if let left = pace.left {
                Text(left < 60 ? "Less than a minute left" : "About \(Int((left / 60).rounded(.up))) min left").font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
    private func percent(_ f: Double) -> String { f.formatted(.percent.precision(.fractionLength(0))) }

    private func working(_ text: LocalizedStringKey) -> some View {
        HStack(spacing: 8) { ProgressView().controlSize(.small); Text(text) }
    }

    /// Why the new copy isn't used, in what was measured and nothing else.
    @ViewBuilder private func noGain(_ why: RecoverFlow.NoGain, _ ref: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Kept as it is", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            Group {
                if why.identical {
                    Text("Compressing the original again gave exactly the same file.")
                } else if let old = why.old, let new = why.new {
                    Text(new.mean < old.mean - 0.001
                         ? "Haven made a new copy and compared both with the original. The one in your post shows more: \(percent1(old.mean)) of the fine detail, the new one \(percent1(new.mean))."
                         : "Haven made a new copy and compared both with the original. It keeps \(percent1(new.mean)) of the fine detail, the one in your post \(percent1(old.mean)): too close to see.")
                } else {
                    Text("Haven made a new copy but couldn't compare the two on this device just now, and it isn't clearly larger. You can try again.")
                }
            }
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !why.identical, recover.still("new", of: ref) != nil, recover.still("old", of: ref) != nil {
                Button("Compare them yourself…") { comparing = .init(id: ref, why: why) }.font(.callout).buttonStyle(.borderless)
                    .accessibilityIdentifier("recover.compare")
            }
        }
    }
    private func percent1(_ f: Double) -> String { f.formatted(.percent.precision(.fractionLength(1))) }

    @ViewBuilder private func outcome(_ r: RecoverFlow.Result, _ ref: String) -> some View {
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
        case .noGain(let why): noGain(why, ref)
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

/// The posted copy, the new one and the original at the same moment, close up. All three move together.
struct RecoverCompare: View {
    let ref: String
    let why: RecoverFlow.NoGain
    @Environment(\.dismiss) private var dismiss
    @State private var pictures: [String: PlatformImage] = [:]
    @State private var zoom: CGFloat = 2
    @GestureState private var pinch: CGFloat = 1
    @State private var place = CGSize.zero           // in parts of the picture's own size
    @GestureState private var drag = CGSize.zero

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if MediaKind(ref: ref) == .video {
                        Text("The moment at which the copy in your post lost the most.").font(.callout).foregroundStyle(.secondary)
                    }
                    panes
                    HStack(spacing: 10) {
                        Image(systemName: "minus.magnifyingglass").accessibilityHidden(true)
                        Slider(value: $zoom, in: 1...6).accessibilityLabel(Text("Zoom"))
                        Image(systemName: "plus.magnifyingglass").accessibilityHidden(true)
                    }
                    .foregroundStyle(.secondary)
                    Button {
                        RecoverDetails.shared.useAnyway(ref)
                        dismiss()
                    } label: { Text("Use the new one anyway").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("recover.anyway")
                    Text("Haven makes it again and updates the post. Nobody gets an alert.").font(.caption).foregroundStyle(.secondary)
                }
                .padding()
            }
            .background { HavenBackground() }
            .navigationTitle("Compare")
            .havenInlineNavTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
        .macSheetFrame()
        .task {
            for name in ["old", "new", "original"] {
                guard let u = RecoverDetails.shared.still(name, of: ref) else { continue }
                let cg = await Task.detached { RecoverFrames.photo(u, longest: 1440) }.value
                pictures[name] = cg.map { PlatformImage(cgImage: $0) }
            }
        }
    }

    private var tall: Bool { (pictures["old"] ?? pictures["new"]).map { $0.size.height > $0.size.width } ?? true }

    @ViewBuilder private var panes: some View {
        let all = Group {
            pane("old", "In your post", why.oldBytes, why.old)
            pane("new", "New copy", why.newBytes, why.new)
            pane("original", "Original", nil, nil)
        }
        if tall { HStack(alignment: .top, spacing: 8) { all } } else { VStack(spacing: 12) { all } }
    }

    private func pane(_ name: String, _ title: LocalizedStringKey, _ bytes: Int?, _ kept: RecoverMatch.Kept?) -> some View {
        let picture = pictures[name], shape = pictures["old"].map { $0.size.width / max(1, $0.size.height) } ?? 0.5625
        return VStack(alignment: .leading, spacing: 4) {
            Color(.tertiarySystemFill)
                .aspectRatio(shape, contentMode: .fit)
                .overlay {
                    GeometryReader { g in
                        if let picture {
                            let z = min(8, max(1, zoom * pinch)), at = spot(g.size, z)
                            Image(platformImage: picture).resizable().interpolation(.none).scaledToFill()
                                .frame(width: g.size.width, height: g.size.height)
                                .scaleEffect(z).offset(at)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
                .overlay { GeometryReader { g in Color.clear.contentShape(Rectangle()).gesture(move(g.size)) } }
            Text(title).font(.caption.weight(.semibold))
            if let bytes { Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)).font(.caption2).foregroundStyle(.secondary) }
            if let kept { Text("\(kept.mean.formatted(.percent.precision(.fractionLength(1)))) of the detail").font(.caption2).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
    }

    /// Never past the edge of the picture.
    private func spot(_ size: CGSize, _ z: CGFloat) -> CGSize {
        let x = place.width * size.width + drag.width, y = place.height * size.height + drag.height
        let mx = size.width * (z - 1) / 2, my = size.height * (z - 1) / 2
        return CGSize(width: min(mx, max(-mx, x)), height: min(my, max(-my, y)))
    }
    private func move(_ size: CGSize) -> some Gesture {
        SimultaneousGesture(
            DragGesture(minimumDistance: 4).updating($drag) { v, s, _ in s = v.translation }.onEnded { v in
                let z = min(8, max(1, zoom)), mx = (z - 1) / 2
                place.width = min(mx, max(-mx, place.width + v.translation.width / max(1, size.width)))
                place.height = min(mx, max(-mx, place.height + v.translation.height / max(1, size.height)))
            },
            MagnifyGesture().updating($pinch) { v, s, _ in s = v.magnification }.onEnded { v in zoom = min(6, max(1, zoom * v.magnification)) })
    }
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
