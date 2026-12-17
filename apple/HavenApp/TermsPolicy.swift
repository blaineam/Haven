import Foundation

/// The pure rules of the terms gate, apart from UserDefaults and SwiftUI so a logic test can pin them.
/// Mirrors desktop `Terms` (desktop/ui/app.js) and Android `TermsPolicy` (core/TermsPolicy.kt):
/// the same version number on every platform, the same "agreed to this version or newer" test.
enum TermsPolicy {
    /// Bump when the terms change materially — everyone re-agrees on next launch. Keep equal to
    /// TERMS_VERSION (desktop/ui/app.js) and TermsPolicy.CURRENT_VERSION (Android), and to the
    /// "Version N" shown on the terms page.
    static let currentVersion = 2

    static let fullTermsURL = URL(string: "https://wemiller.com/terms/#haven")!
    static let privacyPolicyURL = URL(string: "https://wemiller.com/privacy/#haven")!
    /// Apple's standard Licensed Application EULA: the Terms of Use for the auto-renewing Plus subscription.
    static let eulaURL = URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!

    /// True when a stored acceptance covers the current terms. Missing or older versions do not.
    static func isAccepted(storedVersion: Int, current: Int = currentVersion) -> Bool {
        storedVersion >= current
    }
}
