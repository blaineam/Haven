//
//  VideoQualityCompare.swift
//  Haven
//
//  The plans screen's comparison: one clip sent both ways, free on the left and high quality on the right, with a handle to drag.
//
//  Both files are what `VideoEncoder.encode` made of the same original, unchanged: `.standard` for free, `.high` for Haven Plus. They were
//  never compressed again, cropped or retouched, and they run in step, so every frame shows the same moment on both sides. If the encoder's
//  settings change, make the two files again (docs/PLANS-VIDEO.md). They have no sound track, so music that is playing goes on.
//
//  The clip runs only while it is on screen. With Reduce Motion, in Low Power Mode, on a hot or an older device it is a still picture of one
//  moment, taken from the same two files; the handle works either way. The paywall hides its art from VoiceOver, so the card's words say it all.
//

import AVFoundation
import SwiftUI
import MillerSuite

/// The two files, and the rules that need no screen.
enum PlansVideo {
    static let free = "plans-video-free", high = "plans-video-high"
    static func url(_ name: String, in bundle: Bundle = .main) -> URL? { bundle.url(forResource: name, withExtension: "mp4") }

    /// The moment the still picture shows: a frame both versions have.
    static let stillAt = CMTime(value: 45, timescale: 30)
    /// The clip is put end to end this often, so it repeats without a gap and the two sides can't drift apart at the seam.
    static let repeats = 150

    /// The handle never leaves the picture.
    static func clamped(_ x: CGFloat) -> CGFloat { x.isFinite ? min(0.97, max(0.03, x)) : 0.5 }
    /// Where a finger at `x` puts the handle.
    static func split(at x: CGFloat, width: CGFloat) -> CGFloat { width > 0 ? clamped(x / width) : 0.5 }

    /// Two videos at once is nothing for a recent device. An old or a struggling one gets the still picture.
    static func plays(reduceMotion: Bool, still: Bool, lowPower: Bool, thermal: ProcessInfo.ThermalState, memory: UInt64) -> Bool {
        !reduceMotion && !still && !lowPower && thermal != .serious && thermal != .critical && memory > 3_000_000_000
    }
}

// MARK: - The view

struct VideoQualityCompare: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.suiteShowcaseStill) private var still
    @Environment(\.scenePhase) private var phase
    @StateObject private var player = PlansVideoPlayer()
    @State private var split: CGFloat = 0.5
    @State private var onScreen = false
    @State private var touched = false
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var thermal = ProcessInfo.processInfo.thermalState

    private var moves: Bool {
        PlansVideo.plays(reduceMotion: reduceMotion, still: still, lowPower: lowPower, thermal: thermal, memory: ProcessInfo.processInfo.physicalMemory)
    }
    private var runs: Bool { moves && onScreen && phase != .background }

    var body: some View {
        PlansVideoStage(split: split, player: player) { x, settled in
            touched = true
            if settled { withAnimation(.snappy(duration: 0.3)) { split = x } } else { split = x }
        }
        .background { GeometryReader { g in Color.clear.preference(key: Visible.self, value: Self.isVisible(g)) } }
        .onPreferenceChange(Visible.self) { v in Task { @MainActor in if onScreen != v { onScreen = v } } }
        .task { await player.loadStills() }
        .task(id: runs) { if runs { await player.play() } else { player.pause() } }
        .task(id: onScreen && moves) { await showTheHandle() }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).receive(on: DispatchQueue.main)) { _ in lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled }
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification).receive(on: DispatchQueue.main)) { _ in thermal = ProcessInfo.processInfo.thermalState }
        .onDisappear { player.pause() }
        .accessibilityHidden(true)
    }

    /// Once, when it first comes into view: the handle goes to and fro, so it is plain that it moves.
    private func showTheHandle() async {
        guard onScreen, moves, !touched else { return }
        try? await Task.sleep(for: .seconds(1.1))
        for (to, seconds) in [(0.24, 1.1), (0.76, 1.6), (0.5, 1.1)] {
            guard !Task.isCancelled, !touched else { return }
            withAnimation(.easeInOut(duration: seconds)) { split = to }
            try? await Task.sleep(for: .seconds(seconds + 0.25))
        }
        touched = true
    }

    private struct Visible: PreferenceKey {
        static let defaultValue = false
        static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
    }
    /// At least a quarter of it is inside the page.
    private static func isVisible(_ g: GeometryProxy) -> Bool {
        guard let page = g.bounds(of: .scrollView) else { return true }
        let me = CGRect(origin: .zero, size: g.size), seen = me.intersection(page)
        return !seen.isNull && me.height > 0 && seen.height > me.height * 0.25
    }
}

/// Everything that moves with the handle. `Animatable`, so the picture's edge and the handle go together in an animation too.
private struct PlansVideoStage: View, Animatable {
    var split: CGFloat
    let player: PlansVideoPlayer
    let moved: @MainActor (_ to: CGFloat, _ settled: Bool) -> Void
    var animatableData: CGFloat { get { split } set { split = newValue } }

    var body: some View {
        GeometryReader { g in
            let x = g.size.width * split
            ZStack(alignment: .topLeading) {
                PlansVideoCanvas(split: split, player: player, moved: moved)
                Group {
                    Rectangle().fill(.white).frame(width: 2.5, height: g.size.height).shadow(color: .black.opacity(0.35), radius: 3)
                        .position(x: x, y: g.size.height / 2)
                    Color.clear.frame(width: 42, height: 42).background(.white, in: Circle()).shadow(color: .black.opacity(0.3), radius: 6, y: 2)
                        .overlay { HStack(spacing: 7) { Image(systemName: "chevron.left"); Image(systemName: "chevron.right") }.font(.system(size: 13, weight: .heavy)).foregroundStyle(Self.plus) }
                        .position(x: x, y: g.size.height * 0.52)
                    pill(Text("Free"), fill: AnyShapeStyle(.black.opacity(0.62)))
                        .padding(12).frame(width: g.size.width, height: g.size.height, alignment: .bottomLeading).opacity(split < 0.2 ? 0 : 1)
                    pill(Text("High quality"), fill: AnyShapeStyle(Self.plus))
                        .padding(12).frame(width: g.size.width, height: g.size.height, alignment: .bottomTrailing).opacity(split > 0.72 ? 0 : 1)
                }
                .allowsHitTesting(false)
            }
            .environment(\.layoutDirection, .leftToRight)   // the free side is on the left in every language: the handle is a place, not a text
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
    /// Haven's accent, as on the paywall's button.
    private static let plus = LinearGradient(colors: [Color(red: 0.486, green: 0.227, blue: 0.929), Color(red: 0.816, green: 0.129, blue: 0.498)], startPoint: .leading, endPoint: .trailing)
    private func pill(_ t: Text, fill: AnyShapeStyle) -> some View {
        t.font(.footnote.weight(.bold)).foregroundStyle(.white).lineLimit(1).padding(.horizontal, 11).padding(.vertical, 6).background(fill, in: Capsule())
    }
}

// MARK: - The two players

/// Runs both files on one clock. Each is a long row of the same clip, started for the same instant of the device's own clock, so they stay
/// on the same frame without being corrected.
@MainActor final class PlansVideoPlayer: ObservableObject {
    let free = AVPlayer(), high = AVPlayer()
    /// The same moment of both, once it has been read from the files.
    @Published private(set) var stills: (free: CGImage, high: CGImage)?
    private(set) var running = false
    private var loaded = false, wanted = false
    private var ends: NSObjectProtocol?
    private let bundle: Bundle

    init(bundle: Bundle = .main) {
        self.bundle = bundle
        for p in [free, high] {
            p.isMuted = true; p.automaticallyWaitsToMinimizeStalling = false; p.preventsDisplaySleepDuringVideoPlayback = false
            p.actionAtItemEnd = .pause
            #if os(iOS)
            p.allowsExternalPlayback = false
            #endif
        }
    }
    deinit { if let ends { NotificationCenter.default.removeObserver(ends) } }

    func loadStills() async {
        guard stills == nil, let a = PlansVideo.url(PlansVideo.free, in: bundle), let b = PlansVideo.url(PlansVideo.high, in: bundle) else { return }
        async let x = Self.still(a)
        async let y = Self.still(b)
        if let x = await x, let y = await y { stills = (x, y) }
    }
    private nonisolated static func still(_ url: URL) async -> CGImage? {
        let g = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        g.requestedTimeToleranceBefore = .zero; g.requestedTimeToleranceAfter = .zero; g.appliesPreferredTrackTransform = true
        return try? await g.image(at: PlansVideo.stillAt).image
    }

    func play() async {
        wanted = true
        guard !running, await load(), wanted else { return }
        let from = free.currentTime()
        await high.seek(to: from, toleranceBefore: .zero, toleranceAfter: .zero)
        await free.seek(to: from, toleranceBefore: .zero, toleranceAfter: .zero)
        async let x = free.preroll(atRate: 1)
        async let y = high.preroll(atRate: 1)
        _ = await (x, y)
        guard wanted, !Task.isCancelled else { return }
        let start = CMClockGetTime(CMClockGetHostTimeClock()) + CMTime(value: 8, timescale: 100)
        free.setRate(1, time: from, atHostTime: start); high.setRate(1, time: from, atHostTime: start)
        running = true
    }
    func pause() { wanted = false; guard running else { return }; running = false; free.pause(); high.pause() }

    private func load() async -> Bool {
        if !loaded {
            guard let a = PlansVideo.url(PlansVideo.free, in: bundle), let b = PlansVideo.url(PlansVideo.high, in: bundle),
                  let x = await Self.endless(a), let y = await Self.endless(b), !loaded else { return loaded }
            free.replaceCurrentItem(with: AVPlayerItem(asset: x)); high.replaceCurrentItem(with: AVPlayerItem(asset: y)); loaded = true
            // Ten minutes on the plans screen: from the top again.
            ends = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: free.currentItem, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.running else { return }
                    self.pause(); await self.free.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero); await self.play()
                }
            }
        }
        for _ in 0..<100 {      // both have to be ready, or one side would start late
            if free.status == .readyToPlay, high.status == .readyToPlay, free.currentItem?.status == .readyToPlay, high.currentItem?.status == .readyToPlay { return true }
            if free.currentItem?.status == .failed || high.currentItem?.status == .failed || Task.isCancelled { return false }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return false
    }
    /// The clip end to end. A composition holds no pictures of its own: it plays the file as it is.
    nonisolated static func endless(_ url: URL, times: Int = PlansVideo.repeats) async -> AVComposition? {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]), row = AVMutableComposition()
        guard let from = try? await asset.loadTracks(withMediaType: .video).first, let range = try? await from.load(.timeRange), range.duration > .zero,
              let to = row.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { return nil }
        for _ in 0..<times { guard (try? to.insertTimeRange(range, of: from, at: row.duration)) != nil else { return nil } }
        return row.copy() as? AVComposition
    }
}

// MARK: - The picture

/// The two versions on top of each other, the free one cut off at the handle, and the hand that moves it.
@MainActor final class PlansVideoLayers {
    let root = CALayer(), cut = CALayer(), highStill = CALayer(), freeStill = CALayer(), high: AVPlayerLayer, free: AVPlayerLayer
    init(_ player: PlansVideoPlayer) {
        high = AVPlayerLayer(player: player.high); free = AVPlayerLayer(player: player.free)
        for l in [highStill, freeStill] { l.contentsGravity = .resizeAspectFill; l.masksToBounds = true }
        for l in [high, free] { l.videoGravity = .resizeAspectFill }
        for l in [highStill, high, cut] { root.addSublayer(l) }
        for l in [freeStill, free] { cut.addSublayer(l) }
        cut.masksToBounds = true; root.masksToBounds = true
        root.backgroundColor = CGColor(red: 0.137, green: 0.067, blue: 0.227, alpha: 1)
    }
    func lay(_ size: CGSize, split: CGFloat, stills: (free: CGImage, high: CGImage)?) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let all = CGRect(origin: .zero, size: size)
        for l in [highStill, freeStill, high, free] as [CALayer] where l.frame != all { l.frame = all }
        cut.frame = CGRect(x: 0, y: 0, width: size.width * split, height: size.height)
        if let stills, highStill.contents == nil { highStill.contents = stills.high; freeStill.contents = stills.free }
        CATransaction.commit()
    }
}

#if os(macOS)
struct PlansVideoCanvas: NSViewRepresentable {
    let split: CGFloat
    @ObservedObject var player: PlansVideoPlayer
    let moved: @MainActor (CGFloat, Bool) -> Void
    func makeNSView(context: Context) -> Canvas { Canvas(player) }
    func updateNSView(_ v: Canvas, context: Context) { v.moved = moved; v.split = split; v.stills = player.stills; v.needsLayout = true }

    final class Canvas: NSView {
        let layers: PlansVideoLayers
        var split: CGFloat = 0.5, stills: (free: CGImage, high: CGImage)?
        var moved: (@MainActor (CGFloat, Bool) -> Void)?
        init(_ player: PlansVideoPlayer) { layers = PlansVideoLayers(player); super.init(frame: .zero); layer = layers.root; wantsLayer = true }
        required init?(coder: NSCoder) { nil }
        override func layout() { super.layout(); layers.lay(bounds.size, split: split, stills: stills) }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        private func at(_ e: NSEvent) -> CGFloat { PlansVideo.split(at: convert(e.locationInWindow, from: nil).x, width: bounds.width) }
        override func mouseDown(with event: NSEvent) { moved?(at(event), true) }
        override func mouseDragged(with event: NSEvent) { moved?(at(event), false) }
    }
}
#else
struct PlansVideoCanvas: UIViewRepresentable {
    let split: CGFloat
    @ObservedObject var player: PlansVideoPlayer
    let moved: @MainActor (CGFloat, Bool) -> Void
    func makeUIView(context: Context) -> Canvas { Canvas(player) }
    func updateUIView(_ v: Canvas, context: Context) { v.moved = moved; v.split = split; v.stills = player.stills; v.setNeedsLayout() }

    final class Canvas: UIView, UIGestureRecognizerDelegate {
        let layers: PlansVideoLayers
        var split: CGFloat = 0.5, stills: (free: CGImage, high: CGImage)?
        var moved: (@MainActor (CGFloat, Bool) -> Void)?
        init(_ player: PlansVideoPlayer) {
            layers = PlansVideoLayers(player); super.init(frame: .zero)
            layer.addSublayer(layers.root)
            let pan = UIPanGestureRecognizer(target: self, action: #selector(drag)); pan.delegate = self; pan.maximumNumberOfTouches = 1
            addGestureRecognizer(pan); addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap)))
        }
        required init?(coder: NSCoder) { nil }
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin(); CATransaction.setDisableActions(true); layers.root.frame = bounds; CATransaction.commit()
            layers.lay(bounds.size, split: split, stills: stills)
        }
        @objc private func drag(_ g: UIPanGestureRecognizer) { if g.state == .began || g.state == .changed { moved?(PlansVideo.split(at: g.location(in: self).x, width: bounds.width), false) } }
        @objc private func tap(_ g: UITapGestureRecognizer) { moved?(PlansVideo.split(at: g.location(in: self).x, width: bounds.width), true) }
        /// Sideways moves the handle. Up and down stays the page's, so the card never holds up scrolling.
        override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard let pan = g as? UIPanGestureRecognizer else { return true }
            let v = pan.velocity(in: self); return abs(v.x) > abs(v.y)
        }
    }
}
#endif
