import SwiftUI

/// ONE animated-image view for every GIF, animated WebP and animated emoji in the app — the single
/// place the "calm animation" rules are applied (docs/GIFS-AND-CUSTOM-EMOJI.md ▸ AnimationPolicy):
///
/// - plays when ≥ 50 % visible, for a finite run (max(2 loops, 3 s), capped 6 s), then rests on the
///   poster (frame 0) — we step frames with our own clock precisely so the run is enforced, which
///   `UIImage.animatedImage` / a looping `CGImageSource` cannot do;
/// - a ▶ badge on large images when resting, tap to replay;
/// - at most one *large* image plays at a time (the most visible), inline emoji play together;
/// - re-entry after ≥ 1 s off screen replays; Reduce Motion / Low Power / Low Data / the Motion
///   setting turn Automatic into tap-to-play or never.
struct AnimatedImageView: View {
    enum Role: Equatable { case large, inline }

    let source: AnimatedSource
    var role: Role = .large
    var contentMode: ContentMode = .fit
    var maxPixel: Int = 1200
    var corner: CGFloat = 0

    @ObservedObject private var motion = MotionStore.shared
    @ObservedObject private var coord = AnimationCoordinator.shared
    @State private var image: AnimatedImage?
    @State private var playback = PlaybackState()
    @State private var runToken = 0
    @State private var lastFrame: CGRect = .zero
    @State private var id = UUID().uuidString

    private var effective: AnimationPolicy.Effective { motion.effective }
    private var isLarge: Bool { role == .large }
    private var animatedImage: Bool { image?.isAnimated ?? false }

    var body: some View {
        ZStack {
            if let image {
                if image.isAnimated, effective != .never {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !playback.isPlaying)) { ctx in
                        frameImage(image, now: ctx.date.timeIntervalSinceReferenceDate)
                    }
                } else if let cg = image.poster {
                    still(cg)
                }
            } else {
                Color.secondary.opacity(0.08)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .overlay(alignment: .bottomTrailing) {
            if isLarge, animatedImage, effective != .never, !playback.isPlaying {
                Button { replay() } label: {
                    Image(systemName: "play.fill")
                        .font(.caption.weight(.bold)).foregroundStyle(.white)
                        .padding(7).background(.black.opacity(0.55), in: Circle())
                }
                .buttonStyle(.plain)
                .padding(8)
                .accessibilityLabel("Play animation")
                .accessibilityIdentifier("gif.play")
            }
        }
        .onGlobalFrameChange { frameChanged($0) }
        .task(id: source) { await load() }
        .onReceive(MediaArrivals.shared.$generation) { _ in if image == nil { Task { await load() } } }
        .onChange(of: coord.largeWinner) { _, w in if w == id { grant() } }
        .onChange(of: coord.policyEpoch) { _, _ in policyChanged() }
        // Back on screen at the same place (a tab, a recycled row): the frame did not change, so nothing else says so.
        .onAppear { frameChanged(lastFrame) }
        .onDisappear {
            coord.forgetLarge(id: id)
            coord.setState(id: id, animated: false, playing: false, large: isLarge)
            playback.visibilityChanged(visible: false, now: now, canAutoplay: false)
            runToken += 1
        }
    }

    private var now: TimeInterval { Date().timeIntervalSinceReferenceDate }

    @ViewBuilder private func still(_ cg: CGImage) -> some View {
        Image(decorative: cg, scale: 1).resizable().aspectRatio(contentMode: contentMode)
    }

    @ViewBuilder private func frameImage(_ image: AnimatedImage, now: TimeInterval) -> some View {
        let cg: CGImage? = {
            guard let elapsed = playback.elapsed(now: now) else { return image.poster }
            let f = AnimationPolicy.frame(atElapsed: elapsed, delays: image.delays)
            return f.finished ? image.poster : image.frames[min(f.index, image.frames.count - 1)]
        }()
        if let cg { still(cg) }
    }

    // MARK: loading

    private func load() async {
        if let hit = AnimatedImageCache.shared.cached(source, maxPixel: maxPixel) { image = hit; reportState(); frameChanged(lastFrame); return }
        if case .media(let ref, let circle) = source, !MediaStore.shared.has(ref) {
            FeedStore.shared.requestMedia(ref, circleId: circle)
        }
        let img = await AnimatedImageCache.shared.load(source, maxPixel: maxPixel)
        guard !Task.isCancelled else { return }
        image = img
        reportState()
        frameChanged(lastFrame)
    }

    // MARK: visibility / playback

    private func frameChanged(_ frame: CGRect) {
        lastFrame = frame
        print("DBG", role, frame, Viewport.fraction(of: frame), animatedImage); guard animatedImage else { return }
        let f = Viewport.fraction(of: frame)
        let vis = f >= 0.5
        let auto = effective == .autoplay
        if isLarge { coord.reportLarge(id: id, fraction: f, wantsToPlay: auto && (vis ? true : !playback.consumed)) }
        if vis != playback.visible {
            playback.visibilityChanged(visible: vis, now: now, canAutoplay: auto && (!isLarge || coord.largeWinner == id))
            if isLarge { coord.reportLarge(id: id, fraction: f, wantsToPlay: auto && !playback.consumed) }
            syncRun()
        }
    }

    private func grant() {
        guard effective == .autoplay else { return }
        playback.grantAutoplay(now: now)
        syncRun()
    }

    private func policyChanged() {
        if effective != .autoplay {
            playback.stop(); runToken += 1; reportState()
        } else {
            // Back to Automatic: treat the image as newly seen.
            playback = PlaybackState(); frameChanged(lastFrame)
        }
    }

    private func replay() {
        playback.tapped(now: now)
        syncRun()
    }

    /// Start the finish timer for a run that is in progress, and publish the state for QA.
    private func syncRun() {
        runToken += 1
        let token = runToken
        if playback.isPlaying, let image {
            let remaining = max(0, image.runDuration - (playback.elapsed(now: now) ?? 0))
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                guard token == runToken, playback.isPlaying else { return }
                playback.finished()
                if isLarge { coord.reportLarge(id: id, fraction: Viewport.fraction(of: lastFrame), wantsToPlay: false) }
                reportState()
            }
        }
        reportState()
    }

    private func reportState() {
        coord.setState(id: id, animated: animatedImage && effective != .never, playing: playback.isPlaying, large: isLarge)
    }
}

// MARK: - Convenience

/// An animated (or static) custom emoji / reaction sticker at a fixed height.
struct CustomEmojiImage: View {
    let source: AnimatedSource
    var height: CGFloat = 20
    var corner: CGFloat = 0
    var body: some View {
        AnimatedImageView(source: source, role: .inline, contentMode: .fit, maxPixel: Int(height * 3), corner: corner)
            .frame(height: height)
    }
}
