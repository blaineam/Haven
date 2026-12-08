import Foundation
import LocalAuthentication
import SwiftUI

/// Asks the device owner (Face ID / Touch ID / device passcode) before something that hands out the
/// identity is shown. Fails closed: only a device with no passcode at all (nothing to ask) passes
/// without a prompt, every other failure keeps the secret hidden.
enum OwnerAuth {
    /// How long a revealed secret stays on screen before it is hidden again.
    static let revealLifetime: TimeInterval = 60

    @MainActor
    static func authenticate(reason: String, _ done: @escaping @MainActor (Bool) -> Void) {
        let ctx = LAContext()
        ctx.localizedFallbackTitle = "Use Passcode"
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            done(CircleLockPolicy.opensWithoutAuthentication(canEvaluateErrorCode: err?.code))
            return
        }
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, _ in
            Task { @MainActor in done(ok) }
        }
    }
}

/// Drives a "reveal secret" screen: hidden until the owner authenticates, hidden again after
/// `OwnerAuth.revealLifetime` or as soon as the app leaves the foreground.
@MainActor
final class SecretReveal: ObservableObject {
    @Published private(set) var revealed = false
    @Published private(set) var asking = false
    private var hideTask: Task<Void, Never>?

    func request(reason: String, onRevealed: (@MainActor () -> Void)? = nil) {
        guard !revealed, !asking else { return }
        asking = true
        OwnerAuth.authenticate(reason: reason) { [weak self] ok in
            guard let self else { return }
            self.asking = false
            guard ok else { return }
            self.revealed = true
            onRevealed?()
            self.hideTask?.cancel()
            self.hideTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(OwnerAuth.revealLifetime * 1_000_000_000))
                if !Task.isCancelled { self?.hide() }
            }
        }
    }

    func hide() {
        hideTask?.cancel()
        hideTask = nil
        revealed = false
    }
}
