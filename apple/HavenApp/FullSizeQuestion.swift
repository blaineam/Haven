import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Whether Haven is on screen, for work that iOS ends when it is not.
@MainActor
final class AppPresence {
    static let shared = AppPresence()
    /// Times Haven has left the screen. Only grows.
    private(set) var timesLeft = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    private init() {
        #if !os(macOS)
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppPresence.shared.timesLeft += 1 }
        }
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppPresence.shared.opened() }
        }
        #endif
    }
    private func opened() {
        let all = waiting
        waiting = []
        all.forEach { $0.resume() }
    }
    func untilOpen() async {
        #if !os(macOS)
        guard UIApplication.shared.applicationState == .background else { return }
        await withCheckedContinuation { waiting.append($0) }
        #endif
    }
}

/// Asked when a video could not be made smaller. Shown over whatever is on top: videos are added from the feed,
/// from a conversation, an edit and a story alike.
@MainActor
enum FullSizeQuestion {
    static func ask(bytes: Int) async -> VideoShrink.Answer {
        await AppPresence.shared.untilOpen()
        let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        let title = String(localized: "This video couldn't be made smaller")
        let text = String(localized: "At full size it is \(size), and friends wait much longer for it to load.")
        let again = String(localized: "Try again"), full = String(localized: "Send full size"), out = String(localized: "Leave it out")
        #if os(macOS)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        for b in [again, full, out] { alert.addButton(withTitle: b) }
        let answer: NSApplication.ModalResponse
        if let window = NSApp.keyWindow ?? NSApp.mainWindow { answer = await alert.beginSheetModal(for: window) } else { answer = alert.runModal() }
        switch answer {
        case .alertFirstButtonReturn: return .tryAgain
        case .alertSecondButtonReturn: return .fullSize
        default: return .leaveOut
        }
        #else
        // Another sheet may be opening or closing right now: a few tries.
        for _ in 0..<10 {
            if let top = top() {
                let alert = Alert(title: title, message: text, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: again, style: .default) { [weak alert] _ in alert?.say(.tryAgain) })
                alert.addAction(UIAlertAction(title: full, style: .default) { [weak alert] _ in alert?.say(.fullSize) })
                alert.addAction(UIAlertAction(title: out, style: .cancel) { [weak alert] _ in alert?.say(.leaveOut) })
                top.present(alert, animated: true)
                if alert.presentingViewController != nil {
                    return await withCheckedContinuation { c in alert.answer = { c.resume(returning: $0) } }
                }
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return .fullSize   // nowhere to ask: better large than lost
        #endif
    }

    #if !os(macOS)
    /// Answers once, also when what it was shown over is closed from under it.
    private final class Alert: UIAlertController {
        var answer: ((VideoShrink.Answer) -> Void)?
        func say(_ a: VideoShrink.Answer) { answer?(a); answer = nil }
        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            // A button's own handler comes about now too, and goes first.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.say(.leaveOut) }
        }
    }
    private static func top() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first { $0.activationState == .foregroundInactive }
        var top = (scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first)?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
    #endif
}
