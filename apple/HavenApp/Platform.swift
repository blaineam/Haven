// Platform.swift — cross-platform shims for the native macOS port.
//
// During the parallel-port phase the same `HavenApp` sources compile for BOTH the Catalyst
// `Haven` target (UIKit) and the native `HavenMac` target (AppKit). This file gives the AppKit
// build the small slice of UIKit-shaped API the app actually uses, so call sites can stay
// platform-agnostic instead of being littered with `#if`s.
//
// Keep `#if os(macOS)` (native) vs `#if targetEnvironment(macCatalyst)` (Catalyst, still UIKit)
// straight: Catalyst gets the UIKit branch here because `canImport(UIKit)` is true there.

import SwiftUI

#if canImport(UIKit)
import UIKit

/// `UIImage` on iOS / Catalyst, `NSImage` on native macOS.
typealias PlatformImage = UIImage
/// `UIColor` on iOS / Catalyst, `NSColor` on native macOS.
typealias PlatformColor = UIColor

#else
import AppKit
import UniformTypeIdentifiers
import IOKit.pwr_mgt

typealias PlatformImage = NSImage
typealias PlatformColor = NSColor

// MARK: - NSImage gains the UIImage-shaped API the app relies on.

extension NSImage {
    /// Mirror `UIImage(cgImage:)` (NSImage's own initializer requires an explicit size).
    convenience init(cgImage cg: CGImage) {
        self.init(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    /// The backing `CGImage`, matching `UIImage.cgImage`.
    var cgImage: CGImage? {
        var rect = CGRect(origin: .zero, size: size)
        return cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    private func bitmapRep() -> NSBitmapImageRep? {
        guard let cg = cgImage else { return nil }
        return NSBitmapImageRep(cgImage: cg)
    }

    /// Matches `UIImage.jpegData(compressionQuality:)`.
    func jpegData(compressionQuality quality: CGFloat) -> Data? {
        bitmapRep()?.representation(using: .jpeg, properties: [.compressionFactor: quality])
    }

    /// Matches `UIImage.pngData()`.
    func pngData() -> Data? {
        bitmapRep()?.representation(using: .png, properties: [:])
    }
}

// MARK: - iOS semantic UIColor names, mapped to NSColor equivalents.
//
// Lets call sites like `Color(.secondarySystemBackground)` compile unchanged on macOS
// (SwiftUI infers `Color(_ nsColor:)`, so these resolve as NSColor members).
extension NSColor {
    static var secondarySystemBackground: NSColor { .controlBackgroundColor }
    static var systemGroupedBackground: NSColor { .windowBackgroundColor }
    static var secondarySystemFill: NSColor { .quaternaryLabelColor }
    static var tertiarySystemFill: NSColor { .quaternaryLabelColor }
    static var tertiaryLabel: NSColor { .tertiaryLabelColor }
}
#endif

// MARK: - Image rendering / resizing (replaces UIGraphicsImageRenderer)

extension PlatformImage {
    /// Pixel size, normalized across platforms.
    var pixelSize: CGSize {
        #if canImport(UIKit)
        return size
        #else
        if let cg = cgImage { return CGSize(width: cg.width, height: cg.height) }
        return size
        #endif
    }

    /// Downscale so the longest edge is at most `maxDimension` (aspect preserved). Returns self
    /// when already small enough. Replaces the `UIGraphicsImageRenderer` downscale path.
    func downscaled(maxDimension: CGFloat) -> PlatformImage {
        let dim = max(pixelSize.width, pixelSize.height)
        guard dim > maxDimension, dim > 0 else { return self }
        let scale = maxDimension / dim
        let target = CGSize(width: pixelSize.width * scale, height: pixelSize.height * scale)
        return resized(to: target)
    }

    /// Redraw into a bitmap of `target` size (1x, opaque-agnostic).
    func resized(to target: CGSize) -> PlatformImage {
        #if canImport(UIKit)
        let fmt = UIGraphicsImageRendererFormat.default()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: target, format: fmt).image { _ in
            draw(in: CGRect(origin: .zero, size: target))
        }
        #else
        let out = NSImage(size: target)
        out.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        draw(in: CGRect(origin: .zero, size: target),
             from: CGRect(origin: .zero, size: pixelSize),
             operation: .copy, fraction: 1)
        out.unlockFocus()
        return out
        #endif
    }
}

// MARK: - SwiftUI representable typealiases

#if canImport(UIKit)
typealias PlatformViewRepresentable = UIViewRepresentable
typealias PlatformViewControllerRepresentable = UIViewControllerRepresentable
#else
typealias PlatformViewRepresentable = NSViewRepresentable
typealias PlatformViewControllerRepresentable = NSViewControllerRepresentable
#endif

// MARK: - Pasteboard

enum PlatformPasteboard {
    static var string: String? {
        get {
            #if canImport(UIKit)
            return UIPasteboard.general.string
            #else
            return NSPasteboard.general.string(forType: .string)
            #endif
        }
        set {
            #if canImport(UIKit)
            UIPasteboard.general.string = newValue ?? ""
            #else
            let pb = NSPasteboard.general
            pb.clearContents()
            if let v = newValue { pb.setString(v, forType: .string) }
            #endif
        }
    }

    /// Copy a SECRET (e.g. the identity transfer code, which IS the full identity). Local to THIS
    /// device only — never synced to other devices via Universal Clipboard — and auto-expiring so it
    /// doesn't linger on the pasteboard for other apps to read.
    static func setSecret(_ value: String) {
        #if canImport(UIKit)
        UIPasteboard.general.setItems(
            [["public.utf8-plain-text": value]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(60)])
        #else
        // macOS has no expiring pasteboard item. Mark it CONCEALED + TRANSIENT (the nspasteboard.org
        // convention clipboard managers and Universal Clipboard history honour: don't record, don't
        // show), then clear it after the same 60 s — but only if the pasteboard still holds exactly
        // what we put there (changeCount unchanged), never something the user copied since.
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.declareTypes([.string, secretConcealedType, secretTransientType], owner: nil)
        pb.setString(value, forType: .string)
        pb.setString("", forType: secretConcealedType)
        pb.setString("", forType: secretTransientType)
        let stamp = pb.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + secretLifetime) {
            if NSPasteboard.general.changeCount == stamp { NSPasteboard.general.clearContents() }
        }
        #endif
    }

    #if !canImport(UIKit)
    static let secretLifetime: TimeInterval = 60
    static let secretConcealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    static let secretTransientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    #endif
}

// MARK: - Idle timer (keep a Mac serving while the relay is hosted)

/// Prevent system sleep **on Mac only** while hosting a relay (`IOPMAssertion` —
/// system sleep, display may dim). On iPhone/iPad this is deliberately a **no-op**:
/// pinning `isIdleTimerDisabled` kept the screen awake for the whole hosting session
/// and was a major battery/heat source (field: multi-% drain in minutes with the app
/// merely open). Phone relay work already stops when the app backgrounds; calls still
/// set the idle timer directly in `CallManager`.
enum PlatformIdle {
    #if !canImport(UIKit)
    private static var assertion: IOPMAssertionID = 0
    private static var held = false
    #endif

    static var disabled: Bool = false {
        didSet {
            #if canImport(UIKit)
            // iOS/iPadOS: never pin the screen for relay hosting.
            _ = disabled
            #else
            setMacAssertion(disabled)
            #endif
        }
    }

    #if !canImport(UIKit)
    private static func setMacAssertion(_ on: Bool) {
        if on, !held {
            var id: IOPMAssertionID = 0
            let ok = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Haven relay hosting" as CFString,
                &id)
            if ok == kIOReturnSuccess { assertion = id; held = true }
        } else if !on, held {
            IOPMAssertionRelease(assertion); held = false
        }
    }
    #endif
}

// MARK: - Application-level helpers

enum PlatformApp {
    /// Is the app currently foreground/active?
    static var isActive: Bool {
        #if canImport(UIKit)
        return UIApplication.shared.applicationState == .active
        #else
        return NSApplication.shared.isActive
        #endif
    }

    /// Register for APNs (both `UIApplication` and `NSApplication` expose this).
    static func registerForRemoteNotifications() {
        #if canImport(UIKit)
        UIApplication.shared.registerForRemoteNotifications()
        #else
        NSApplication.shared.registerForRemoteNotifications()
        #endif
    }
}

// MARK: - SwiftUI cross-platform shims (iOS nav/toolbar/text modifiers that don't exist on macOS)

extension Image {
    /// `Image(uiImage:)` on iOS / `Image(nsImage:)` on macOS.
    init(platformImage: PlatformImage) {
        #if canImport(UIKit)
        self.init(uiImage: platformImage)
        #else
        self.init(nsImage: platformImage)
        #endif
    }
}

extension View {
    /// `.navigationBarTitleDisplayMode(.inline)` on iOS; no-op on macOS (no title-bar mode there).
    @ViewBuilder func havenInlineNavTitle() -> some View {
        #if os(iOS)
        self.navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }
}

/// Cross-platform text auto-capitalization (`TextInputAutocapitalization` is iOS-only).
enum HavenAutocap { case never, sentences, words, characters }

extension View {
    @ViewBuilder func havenAutocap(_ mode: HavenAutocap) -> some View {
        #if os(iOS)
        switch mode {
        case .never: self.textInputAutocapitalization(.never)
        case .sentences: self.textInputAutocapitalization(.sentences)
        case .words: self.textInputAutocapitalization(.words)
        case .characters: self.textInputAutocapitalization(.characters)
        }
        #else
        self
        #endif
    }
}

extension View {
    /// macOS sheets paint a flat gray window background above and below the content, so a view
    /// whose gradient lives INSIDE its own ZStack shows dull bands at the sheet's top/bottom.
    /// This extends the brand gradient across the WHOLE sheet (and hides Form/List's default
    /// scroll background, the other gray-band source). No-op on iOS — full-screen covers are
    /// already immersive and the shipped look must not shift.
    @ViewBuilder
    func havenSheetBackground() -> some View {
        #if os(macOS)
        self
            .scrollContentBackground(.hidden)
            .background(HavenBackground().ignoresSafeArea())
        #else
        self
        #endif
    }

    /// Stop the feed's post song for as long as this view is presented. Anything that covers the feed —
    /// a picker, a viewer, a composer, a viewfinder — should silence the music playing behind it; hearing
    /// a post's soundtrack under a sheet is never wanted. Applied centrally by `havenFullScreenCover`.
    /// Deliberately does not gate future playback, so a surface with its OWN audio still works.
    func havenPausesPostAudio() -> some View {
        self.onAppear { AudioCoordinator.shared.stopPostAudioForOverlay() }
    }

    /// `.fullScreenCover` on iOS; falls back to `.sheet` on macOS (no full-screen cover there).
    @ViewBuilder
    func havenFullScreenCover<Content: View>(isPresented: Binding<Bool>,
                                             onDismiss: (() -> Void)? = nil,
                                             @ViewBuilder content: @escaping () -> Content) -> some View {
        #if os(iOS)
        self.fullScreenCover(isPresented: isPresented, onDismiss: onDismiss) {
            content().havenPausesPostAudio()
        }
        #else
        // A macOS sheet sizes to its content; iOS full-screen content carries no size, so it would
        // collapse to a useless sliver. Give it a roomy default frame so every sheet is usable.
        self.sheet(isPresented: isPresented, onDismiss: onDismiss) {
            content().frame(minWidth: 460, idealWidth: 540, minHeight: 560, idealHeight: 680)
                .havenSheetBackground()
        }
        #endif
    }

    /// `pausesPostAudio: false` for a surface that OWNS the post's audio rather than covering it —
    /// the full-screen media viewer, which keeps the song paired with the photos you're paging
    /// through. Everything else leaves it on and goes quiet.
    @ViewBuilder
    func havenFullScreenCover<Item: Identifiable, Content: View>(item: Binding<Item?>,
                                                                 wide: Bool = false,
                                                                 pausesPostAudio: Bool = true,
                                                                 onDismiss: (() -> Void)? = nil,
                                                                 @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        #if os(iOS)
        self.fullScreenCover(item: item, onDismiss: onDismiss) { it in
            if pausesPostAudio { content(it).havenPausesPostAudio() } else { content(it) }
        }
        #else
        // Pickers/forms get a phone-ish frame; the MEDIA VIEWER (wide:true) gets a roomy landscape frame so
        // wide photos/videos aren't crammed into a narrow portrait sliver on macOS.
        self.sheet(item: item, onDismiss: onDismiss) { it in
            if wide {
                content(it).frame(minWidth: 720, idealWidth: 1040, maxWidth: .infinity,
                                  minHeight: 520, idealHeight: 760, maxHeight: .infinity)
                    .havenSheetBackground()
            } else {
                content(it).frame(minWidth: 460, idealWidth: 540, minHeight: 560, idealHeight: 680)
                    .havenSheetBackground()
            }
        }
        #endif
    }
}

extension View {
    /// Consistent settings-form look on every platform. macOS's default `Form` style is `.columns`
    /// (right-aligned labels in a cramped column) — `.grouped` gives the iOS-like grouped sections
    /// with proper padding. `.scrollContentBackground(.hidden)` makes the form transparent so the
    /// brand gradient behind it shows through cleanly instead of stacking a second background.
    @ViewBuilder func havenSettingsForm() -> some View {
        self.formStyle(.grouped).scrollContentBackground(.hidden)
    }

    /// `.statusBarHidden()` on iOS; no-op on macOS (no status bar).
    @ViewBuilder func havenStatusBarHidden(_ hidden: Bool = true) -> some View {
        #if os(iOS)
        self.statusBarHidden(hidden)
        #else
        self
        #endif
    }

    /// `.keyboardType(.URL)` on iOS; no-op on macOS (hardware keyboard, no soft-keyboard type).
    @ViewBuilder func havenURLKeyboard() -> some View {
        #if os(iOS)
        self.keyboardType(.URL)
        #else
        self
        #endif
    }

    /// Paged `TabView` style on iOS; plain `TabView` on macOS (no `.page` style there).
    @ViewBuilder func havenPagedTabViewStyle(showsIndex: Bool) -> some View {
        #if os(iOS)
        self.tabViewStyle(.page(indexDisplayMode: showsIndex ? .automatic : .never))
        #else
        self
        #endif
    }
}

extension ToolbarItemPlacement {
    // Persistent nav actions (call / add / gear / etc.).
    /// iOS `.topBarTrailing` → macOS `.primaryAction`.
    static var havenTrailing: ToolbarItemPlacement {
        #if os(iOS)
        return .topBarTrailing
        #else
        return .automatic
        #endif
    }
    /// iOS `.topBarLeading` → macOS `.automatic`.
    static var havenLeading: ToolbarItemPlacement {
        #if os(iOS)
        return .topBarLeading
        #else
        return .automatic
        #endif
    }

    // Sheet / dialog DISMISS buttons. On macOS these route to the confirmation/cancellation
    // slots so they render as proper sheet buttons (Return/Esc) instead of floating in the
    // title-bar toolbar OVER the content (which collided with the gear and doubled "Done").
    // The iOS side keeps the button's original edge so iOS layout is unchanged.
    static var havenConfirmTrailing: ToolbarItemPlacement {
        #if os(iOS)
        return .topBarTrailing
        #else
        return .confirmationAction
        #endif
    }
    static var havenConfirmLeading: ToolbarItemPlacement {
        #if os(iOS)
        return .topBarLeading
        #else
        return .confirmationAction
        #endif
    }
    static var havenCancelTrailing: ToolbarItemPlacement {
        #if os(iOS)
        return .topBarTrailing
        #else
        return .cancellationAction
        #endif
    }
    static var havenCancelLeading: ToolbarItemPlacement {
        #if os(iOS)
        return .topBarLeading
        #else
        return .cancellationAction
        #endif
    }
}

// MARK: - Screen

enum PlatformScreen {
    /// Main screen bounds. `UIScreen.main.bounds` on iOS; the main `NSScreen`'s frame on macOS.
    static var bounds: CGRect {
        #if canImport(UIKit)
        return UIScreen.main.bounds
        #else
        return NSScreen.main?.frame ?? .zero
        #endif
    }

    /// The vertical middle of what the user is actually LOOKING at, in the same coordinate space
    /// SwiftUI reports `frame(in: .global).midY` in.
    ///
    /// The feed decides which post is "centered" (and therefore which video plays) by comparing each
    /// post's global midY against this. Using `bounds.midY` worked on iOS, where the app fills the
    /// screen so global coordinates and screen coordinates coincide — and was wrong on macOS, where
    /// `bounds` is the whole DISPLAY while SwiftUI's global frames are relative to the WINDOW. On a
    /// large monitor the target sat below every post, so "nearest to centre" always resolved to the
    /// same wrong post and the first video never became active: it never auto-played, and because the
    /// duration was only learned from a playback observer, it could not be scrubbed either.
    #if !canImport(UIKit)
    /// Last known window content height. Sticky ON PURPOSE — see `contentCenterY`.
    nonisolated(unsafe) private static var lastContentHeight: CGFloat = 0
    #endif

    static var contentCenterY: CGFloat {
        #if canImport(UIKit)
        return bounds.midY
        #else
        // The key window's CONTENT height (not the display, not the window frame — SwiftUI's global
        // space starts below the title bar).
        //
        // This is read from `onPreferenceChange` during a SwiftUI update, and it MUST return the same
        // answer every time for a given window size. An earlier version fell back to the screen's
        // midY whenever `keyWindow` was momentarily nil, which is a much larger number — so the
        // target oscillated between window-centre and screen-centre, selecting a different post each
        // time, re-rendering, firing the preference again, and spinning at 100% CPU. A value used to
        // decide layout must never flicker between two answers.
        if let h = NSApp.keyWindow?.contentView?.bounds.height, h > 0 {
            lastContentHeight = h
            return h / 2
        }
        // No key window right now (app not frontmost, or mid-launch): reuse the last real height
        // rather than substituting a different one.
        return lastContentHeight > 0 ? lastContentHeight / 2 : bounds.midY
        #endif
    }
}

// MARK: - Haptics (no-op on macOS — there's no Taptic Engine)

enum PlatformHaptics {
    static func success() {
        #if canImport(UIKit) && !targetEnvironment(macCatalyst)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
    }
}
