import SwiftUI

// Terms of use (App Review 1.2): every user must agree — with zero tolerance for objectionable
// content or abusive behavior spelled out — before they can use Haven. New users agree as the
// final onboarding step; existing users (upgraders, restored identities, linked devices) hit the
// standalone gate in HavenApp until they agree. Acceptance is versioned so revised terms can
// re-prompt. The full text lives on the website (linked below); docs/TERMS.md points to it.

/// Persisted, versioned terms acceptance.
@MainActor
final class TermsStore: ObservableObject {
    static let shared = TermsStore()
    /// Bump when the terms change materially — everyone re-agrees on next launch.
    static let currentVersion = TermsPolicy.currentVersion
    static let fullTermsURL = TermsPolicy.fullTermsURL
    static let privacyPolicyURL = TermsPolicy.privacyPolicyURL

    private let d = UserDefaults.standard
    private let key = "haven.terms.acceptedVersion"

    @Published private(set) var accepted: Bool

    private init() {
        #if DEBUG
        // The screenshot/demo launch marks the profile onboarded (Profile.swift:46) but never
        // agreed, which is EXACTLY the state TermsGateView exists to catch (onboarded, not
        // agreed) — so it swallowed the app and every captured "scene" came out as the
        // ground-rules wall: 7 byte-identical App Store screenshots that the capture script
        // happily reported as a success. Honour the same DEBUG-only flag Profile does.
        // Release builds can't reach this — real users always see the gate.
        if ProcessInfo.processInfo.environment["HAVEN_SKIP_ONBOARDING"] == "1" || UITestMode.skipsOnboarding {
            accepted = true
            return
        }
        #endif
        accepted = TermsPolicy.isAccepted(storedVersion: d.integer(forKey: key))
    }

    func accept() {
        d.set(Self.currentVersion, forKey: key)
        withAnimation(HavenTheme.smooth) { accepted = true }
    }
}

/// The terms themselves — shared by the onboarding step and the standalone gate.
struct TermsContent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("The ground rules")
                .font(.title.bold())
                .frame(maxWidth: .infinity, alignment: .center)
            Text("Haven is yours and your people's — nobody else can see inside, so keeping it good is on all of us. **There is zero tolerance for objectionable content or abusive behavior.**")
                .font(.subheadline).foregroundStyle(.secondary)

            rule("🚫", "Never allowed", "Harassment or bullying, hate, threats or violence, sexual content involving minors, non-consensual intimate content, scams, impersonation, or anything illegal.")
            rule("🛡️", "Your circle enforces it", "Anyone can report a post — the whole circle sees the report and can hide it, remove the person, or block them instantly.")
            rule("📒", "Reports are anonymous", "Blocking stays on your device. A report adds a note to a developer-run log with only the reported identity, the category and the date — never the content, and never who reported. Notes are kept for up to 90 days.")
            rule("💜", "You own what you share", "Everything is end-to-end encrypted, so only your circle sees it. You're responsible for what you share and who you add — Haven can't read or moderate it.")
            rule("🎂", "Who can use Haven", "You must be 13 or older (16 where your local law requires it). Parents and guardians are responsible for children in family circles.")
            rule("📞", "Calls and emergencies", "Other people in a call can record it, so share only what you're comfortable with. Haven doesn't record calls and can't make emergency calls.")
            rule("📄", "Provided as is", "Haven is provided as is, with no promise it will always be available or deliver every message. To the extent the law allows, the developer's liability is limited. Disputes are settled by individual arbitration under California law, and you can opt out within 30 days — see the full terms.")

            Text("By agreeing, you accept these rules and the full terms of use.")
                .font(.footnote).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .multilineTextAlignment(.center)

            VStack(spacing: 6) {
                Link(destination: TermsStore.fullTermsURL) {
                    Text("Read the full terms of use")
                        .font(.footnote.weight(.medium)).underline()
                }
                Link(destination: TermsStore.privacyPolicyURL) {
                    Text("Privacy policy")
                        .font(.footnote.weight(.medium)).underline()
                }
            }
            .tint(HavenTheme.pink)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private func rule(_ icon: String, _ title: LocalizedStringKey, _ body: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Text(icon).font(.system(size: 30))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(body).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}

/// Standalone agreement gate for users who are already past onboarding (upgraders, restored
/// identities, linked devices). Shown full-screen until they agree; there is no other way in.
struct TermsGateView: View {
    @ObservedObject private var terms = TermsStore.shared

    var body: some View {
        ZStack {
            HavenBackground()
            VStack(spacing: 24) {
                Spacer()
                ScrollView { TermsContent() }
                Spacer(minLength: 0)
                Button { terms.accept() } label: { Text("I agree") }
                    .buttonStyle(BrandButtonStyle())
            }
            .padding(24)
            // One readable column on any window size (macOS windows are arbitrarily wide).
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
