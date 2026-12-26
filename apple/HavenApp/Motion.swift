import SwiftUI
import Combine
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// Settings ▸ Motion, the decoded-animation cache and the arbiter that keeps ONE large GIF playing.
// The pure rules live in EmojiGrammar.swift (AnimationPolicy / PlaybackState / AnimationArbiter);
// this file is the app glue: where the settings, the system conditions and the screen are read.

/// Settings ▸ Motion ▸ Play GIFs, plus the system conditions that quiet animation regardless.
@MainActor
final class MotionStore: ObservableObject {
    static let shared = MotionStore()
    private static let key = "haven.motion.playGifs"

    @Published var mode: GifPlayMode {
        didSet {
            guard mode != oldValue else { return }
            UserDefaults.standard.set(mode.rawValue, forKey: Self.key)
            AnimationCoordinator.shared.policyChanged()
        }
    }

    private var bag = Set<AnyCancellable>()

    private init() {
        var mode = GifPlayMode(rawValue: UserDefaults.standard.integer(forKey: Self.key)) ?? .automatic
        #if DEBUG
        if UITestMode.isOn { mode = ProcessInfo.processInfo.environment["HAVEN_MOTION"] == "tap" ? .tapToPlay : .automatic }
        #endif
        self.mode = mode
        // Reduce Motion / Low Power / Low Data change while the app runs; republish so views re-read.
        let nc = NotificationCenter.default
        var names: [Notification.Name] = [.NSProcessInfoPowerStateDidChange]
        #if os(iOS)
        names.append(UIAccessibility.reduceMotionStatusDidChangeNotification)
        #elseif os(macOS)
        names.append(NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
        #endif
        for n in names {
            let center: NotificationCenter = {
                #if os(macOS)
                if n == NSWorkspace.accessibilityDisplayOptionsDidChangeNotification { return NSWorkspace.shared.notificationCenter }
                #endif
                return nc
            }()
            center.publisher(for: n).receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.objectWillChange.send(); AnimationCoordinator.shared.policyChanged()
            }.store(in: &bag)
        }
        LowDataMonitor.shared.$effective.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.objectWillChange.send(); AnimationCoordinator.shared.policyChanged()
        }.store(in: &bag)
    }

    var context: MotionContext {
        #if os(iOS)
        let reduce = UIAccessibility.isReduceMotionEnabled
        #elseif os(macOS)
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #else
        let reduce = false
        #endif
        return MotionContext(mode: mode, reduceMotion: reduce,
                             lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                             lowData: LowDataMonitor.shared.effective != .normal)
    }

    var effective: AnimationPolicy.Effective { AnimationPolicy.effective(context) }

    /// The QA driver's `motion` op: "auto" | "tap" | "never".
    func setMode(qa name: String) {
        switch name {
        case "tap": mode = .tapToPlay
        case "never": mode = .never
        default: mode = .automatic
        }
    }

    var qaName: String {
        switch mode { case .automatic: return "auto"; case .tapToPlay: return "tap"; case .never: return "never" }
    }
}

/// Settings ▸ Motion.
struct MotionSection: View {
    @ObservedObject private var motion = MotionStore.shared

    var body: some View {
        Section {
            Picker("Play GIFs", selection: $motion.mode) {
                Text("Automatically").tag(GifPlayMode.automatic)
                Text("Tap to play").tag(GifPlayMode.tapToPlay)
                Text("Never").tag(GifPlayMode.never)
            }
            .accessibilityIdentifier("settings.motion.playGifs")
        } header: { Text("Motion") }
        footer: {
            Text("GIFs and animated emoji play for a few seconds when they scroll into view, then rest. Reduce Motion, Low Power Mode and Low Data Mode switch Automatically to Tap to play.")
        }
    }
}

// MARK: - Viewport

enum Viewport {
    /// The visible area of the key window in the window's own coordinate space (the one
    /// `GeometryProxy.frame(in: .global)` reports in).
    @MainActor static var bounds: CGRect {
        #if os(iOS)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive } ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let w = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first
        return w?.bounds ?? UIScreen.main.bounds
        #else
        if let v = NSApp.keyWindow?.contentView { return CGRect(origin: .zero, size: v.bounds.size) }
        return CGRect(x: 0, y: 0, width: 1200, height: 900)
        #endif
    }

    @MainActor static func fraction(of frame: CGRect) -> Double {
        guard frame.width > 0, frame.height > 0 else { return 0 }
        let i = frame.intersection(bounds)
        guard !i.isNull else { return 0 }
        return Double((i.width * i.height) / (frame.width * frame.height))
    }
}

// MARK: - Decode cache

/// Where an animated image's bytes come from.
enum AnimatedSource: Hashable, Sendable {
    /// A sealed media ref held by `MediaStore` (circle emoji, GIF attachments, GIF reactions).
    case media(ref: String, circleId: String?)
    /// A relay pack image: already verified and cached on disk by `RelayEmojiPacks`.
    case file(key: String, path: String)
    /// Decoded in memory only and inserted by its owner (Klipy cards: Klipy's rules forbid keeping its media on disk).
    case memory(key: String)

    var key: String {
        switch self { case .media(let r, _): return r; case .file(let k, _): return k; case .memory(let k): return k }
    }
}

@MainActor
final class AnimatedImageCache {
    static let shared = AnimatedImageCache()
    private let cache: NSCache<NSString, AnimatedImage> = {
        let c = NSCache<NSString, AnimatedImage>(); c.totalCostLimit = 64 * 1024 * 1024; return c
    }()
    private var inflight: [String: Task<AnimatedImage?, Never>] = [:]

    private func k(_ s: AnimatedSource, _ px: Int) -> String { "\(s.key)@\(px)" }

    func cached(_ s: AnimatedSource, maxPixel: Int) -> AnimatedImage? { cache.object(forKey: k(s, maxPixel) as NSString) }

    /// Decoded image for `source`, longest edge ≤ `maxPixel`. Reads and decodes off the main actor.
    /// Nil while the bytes are not on this device yet (the caller asks for them and retries on arrival).
    func load(_ s: AnimatedSource, maxPixel: Int) async -> AnimatedImage? {
        if let hit = cached(s, maxPixel: maxPixel) { return hit }
        let key = k(s, maxPixel)
        if let t = inflight[key] { return await t.value }
        let url: URL?
        switch s {
        case .media(let ref, _): url = MediaStore.shared.hasLocalFile(ref) ? MediaStore.shared.storagePath(for: ref) : nil
        case .file(_, let path): url = FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil
        case .memory: url = nil   // only ever a cache hit; the owner inserts the decoded image
        }
        guard let url else { return nil }
        let task = Task.detached(priority: .userInitiated) { () -> AnimatedImage? in
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            return AnimatedImageDecoder.decode(data, maxPixel: maxPixel)
        }
        inflight[key] = task
        let img = await task.value
        inflight[key] = nil
        if let img { cache.setObject(img, forKey: key as NSString, cost: max(1, img.cost)) }
        return img
    }

    /// A decoded image that has no file behind it (see `AnimatedSource.memory`).
    func insertMemory(_ img: AnimatedImage, key: String, maxPixel: Int) {
        cache.setObject(img, forKey: "\(key)@\(maxPixel)" as NSString, cost: max(1, img.cost))
    }

    func clear() { cache.removeAllObjects() }
}

/// Whether a stored media ref is an animated image — sniffed once from its first bytes, remembered.
@MainActor
final class AnimatedRefIndex {
    static let shared = AnimatedRefIndex()
    private var known: [String: Bool] = [:]

    /// Cached answer, or nil if not sniffed yet.
    func cached(_ ref: String) -> Bool? { known[ref] }

    func isAnimated(_ ref: String) async -> Bool {
        if let k = known[ref] { return k }
        guard MediaKind(ref: ref) == .image, MediaStore.shared.hasLocalFile(ref),
              let url = MediaStore.shared.storagePath(for: ref) else { return false }
        let r = await Task.detached(priority: .utility) { () -> Bool in
            guard let h = try? FileHandle(forReadingFrom: url) else { return false }
            defer { try? h.close() }
            let head = (try? h.read(upToCount: 64 * 1024)) ?? Data()
            return AnimatedImageSniffer.isAnimated(head)
        }.value
        known[ref] = r
        return r
    }
}

// MARK: - Coordinator (arbiter + QA counters)

@MainActor
final class AnimationCoordinator: ObservableObject {
    static let shared = AnimationCoordinator()

    /// The one large image allowed to play right now.
    @Published private(set) var largeWinner: String?

    private var large: [String: AnimationArbiter.Candidate] = [:]
    /// Bumped when the global policy changes so every image re-reads it.
    @Published private(set) var policyEpoch = 0

    // QA counters (docs/GIFS-AND-CUSTOM-EMOJI.md ▸ dump `emoji.motion`).
    private var playing: Set<String> = []
    private var resting: Set<String> = []
    private var playingLarge: Set<String> = []
    private(set) var maxPlayingLarge = 0

    func policyChanged() { policyEpoch += 1; recompute() }

    func reportLarge(id: String, fraction: Double, wantsToPlay: Bool) {
        let c = AnimationArbiter.Candidate(id: id, fraction: fraction, wantsToPlay: wantsToPlay)
        guard large[id] != c else { return }
        large[id] = c
        recompute()
    }

    func forgetLarge(id: String) {
        guard large.removeValue(forKey: id) != nil else { return }
        recompute()
        setState(id: id, animated: false, playing: false, large: true)
    }

    private func recompute() {
        let w = AnimationArbiter.winner(current: largeWinner, candidates: Array(large.values))
        if w != largeWinner { largeWinner = w }
    }

    /// Every animated image reports whether it is animating or resting on its poster.
    func setState(id: String, animated: Bool, playing isPlaying: Bool, large isLarge: Bool) {
        if animated && isPlaying { playing.insert(id); resting.remove(id) }
        else if animated { playing.remove(id); resting.insert(id) }
        else { playing.remove(id); resting.remove(id) }
        if isLarge {
            if animated && isPlaying { playingLarge.insert(id) } else { playingLarge.remove(id) }
            maxPlayingLarge = max(maxPlayingLarge, playingLarge.count)
        }
    }

    var qaCounts: (playing: Int, resting: Int, maxPlayingLarge: Int) { (playing.count, resting.count, maxPlayingLarge) }
}

extension View {
    /// Report this view's own frame in the window's coordinate space, now and on every change.
    ///
    /// Not a preference: one whose `reduce` keeps the last value is overwritten with the default (`.zero`) by any
    /// sibling that sets none, so an image with an overlay or a branch inside it reported an empty frame, counted as
    /// off screen, and an animated emoji never moved.
    func onGlobalFrameChange(_ action: @escaping (CGRect) -> Void) -> some View {
        onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { action($0) }
    }
}
