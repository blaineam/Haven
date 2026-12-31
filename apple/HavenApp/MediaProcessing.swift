import SwiftUI

/// Media currently being prepared for sending — encoding, filtering, splitting.
///
/// Attaching a video is not instant: a 67-second clip takes ~35 seconds to re-encode, and a Photos
/// pick can be far heavier still. Until now that window was completely silent. You chose a video, the
/// composer showed nothing, and there was no way to tell "working on it" from "it didn't take".
///
/// That gap cost real debugging time: when the encoder deadlocked, the symptom users reported was
/// "attaching a video never attaches anything" — indistinguishable from slow processing, because
/// nothing on screen separated the two. A visible in-progress state is a diagnostic, not just polish.
///
/// Counted rather than boolean so several attachments in flight resolve independently, and so a
/// failure that forgets to balance its `begin` can be seen rather than silently pinning the UI.
@MainActor
final class MediaProcessing: ObservableObject {
    static let shared = MediaProcessing()

    @Published private(set) var inFlight = 0
    /// What to call it on screen. Plural is handled by the view.
    @Published private(set) var label = "video"

    var isBusy: Bool { inFlight > 0 || videos.busy }

    /// All the videos under way as one bar that only moves forward (`PreparationProgress`).
    @Published private(set) var videos = PreparationProgress()

    /// Whose turn it is. Progress is told from another thread, so a last word from the video before could
    /// otherwise land on the next one's account.
    private var current: UUID?
    func started(_ id: UUID) { current = id }

    /// Work that is shown somewhere else than on the composer's card (Recover details).
    private var followers: [UUID: @MainActor (Double, Int) -> Void] = [:]
    func follow(_ id: UUID, _ tell: (@MainActor (Double, Int) -> Void)?) { followers[id] = tell }

    /// `pass`: a result still too large is encoded again; the bar goes on from where the first ended.
    func report(_ value: Double, pass: Int = 1, of id: UUID) {
        if let tell = followers[id] { return tell(value, pass) }
        guard id == current else { return }
        var v = videos
        v.report(value, pass: pass)
        if v != videos { videos = v }
    }

    func startedOver(_ id: UUID) {
        if id == current { videos.startOver() }
    }

    /// The picker knows how many videos are coming before the first has been read, so the count is right from
    /// the start instead of climbing as each one arrives.
    func announce(videos n: Int) { videos.announce(n) }
    /// An announced one that could not be read.
    func withdraw() { videos.withdraw() }
    func begin(_ what: String = "video") {
        if what == "video" { videos.begin() }
        label = what
        inFlight += 1
    }

    func end(_ what: String, _ id: UUID? = nil) {
        inFlight = max(0, inFlight - 1)
        guard what == "video" else { return }
        videos.end(wasCurrent: id == nil || id == current)
        if id == current { current = nil }
    }

    /// Run `body` with the indicator up, balanced however it exits.
    static func tracking<T>(_ what: String = "video", _ body: () async -> T) async -> T {
        await MainActor.run { MediaProcessing.shared.begin(what) }
        defer { Task { @MainActor in MediaProcessing.shared.end(what) } }
        return await body()
    }
}

/// `MediaProcessingCard` in the feed's composer, which has moved on once the post is sent: from then on the post in the
/// feed says it.
struct ComposerProcessingCard: View {
    let waiting: Bool
    @ObservedObject private var box = PostOutbox.shared
    var body: some View { if waiting || box.posts.isEmpty { MediaProcessingCard() } }
}

/// The card the composer shows while something is being prepared.
struct MediaProcessingCard: View {
    @ObservedObject private var processing = MediaProcessing.shared

    var body: some View {
        if processing.isBusy {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 1) {
                    let many = processing.videos.busy ? processing.videos.total : processing.inFlight
                    let what = processing.videos.busy ? "video" : processing.label
                    Text(many > 1 ? "Preparing \(many) \(what)s…" : "Preparing your \(what)…")
                        .font(.caption.weight(.medium))
                    // Says why it takes a moment, so a slow encode doesn't read as a stuck app.
                    Text("Compressing so it sends quickly")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    // How far along: a long video is minutes, and a bare spinner says nothing.
                    let v = processing.videos
                    if v.busy, v.measured {
                        HStack(spacing: 8) {
                            ProgressView(value: v.fraction).progressViewStyle(.linear)
                            Text(verbatim: (v.total > 1 ? "\(v.position)/\(v.total) · " : "")
                                    + v.fraction.formatted(.percent.precision(.fractionLength(0))))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }
}
