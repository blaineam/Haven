import Foundation

/// The pure rules of the terms gate, apart from UserDefaults and SwiftUI so a logic test can pin them.
/// Mirrors desktop `Terms` (desktop/ui/app.js) and Android `TermsPolicy` (core/TermsPolicy.kt):
/// the same version number on every platform, the same "agreed to this version or newer" test.
enum TermsPolicy {
    /// Bump when the terms change materially — everyone re-agrees on next launch. Keep equal to
    /// TERMS_VERSION (desktop/ui/app.js) and TermsPolicy.CURRENT_VERSION (Android), and to the
    /// "Version N" line of docs/TERMS.md.
    static let currentVersion = 2

    static let fullTermsURL = URL(string: "https://github.com/blaineam/haven/blob/main/docs/TERMS.md")!
    static let privacyPolicyURL = URL(string: "https://wemiller.com/privacy/")!

    /// True when a stored acceptance covers the current terms. Missing or older versions do not.
    static func isAccepted(storedVersion: Int, current: Int = currentVersion) -> Bool {
        storedVersion >= current
    }
}
