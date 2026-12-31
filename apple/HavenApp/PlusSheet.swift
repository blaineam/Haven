import SwiftUI
import MillerSuite

/// The one place Haven asks for money: the shared graphic paywall (`SuiteShowcaseView`) with Haven's scene, pictures and words
/// (`Suite/PaywallContent.swift`). Buying stays in `PlusStore` and `SuitePaywallModel`; `HavenShowcaseStore` hands them over.
@MainActor
struct PlusSheet: View {
    let reason: PlusReason
    @ObservedObject private var store = PlusStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var showcase = HavenShowcaseStore()

    var body: some View {
        SuiteShowcaseView(store: showcase, content: .haven(reason: reason, thanks: thanks), style: .haven)
            .onAppear { PlansOffer.center.plansOpened() }
            .onChange(of: store.entitled) { _, now in if now { dismiss() } }
    }

    /// Takes the place of the "receiving is free" line for someone who already has Plus, and says how they have it.
    private var thanks: String? {
        if store.isPlus { return String(localized: "Haven Plus is unlocked") }
        if store.legacy { return String(localized: "You bought Haven while it was paid, so Plus is yours for life") }
        if store.suite { return String(localized: "Haven Plus is included with your Miller Suite") }
        return nil
    }
}

/// Settings ▸ Haven Plus row (inside Appearance so Settings.swift stays untouched): status + opens the sheet.
struct PlusRow: View {
    @ObservedObject private var store = PlusStore.shared
    var body: some View {
        Button { store.present(.general) } label: {
            HStack {
                Label("Haven Plus", systemImage: "sparkles")
                Spacer()
                Text(store.isPlus ? "On" : (store.legacy || store.suite ? "Included" : "Optional")).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("settings.plus")
        .plusPaywall()
    }
}

/// The way to the plans on the main screen: a gem in the screen's own colors until something is paid for, then a quiet outline.
struct PlansToolbarItem: ToolbarContent {
    @ToolbarContentBuilder var body: some ToolbarContent {
        // The bright button brings its own shape: no toolbar glass around it.
        if #available(iOS 26.0, macOS 26.0, *) {
            item.sharedBackgroundVisibility(.hidden)
        } else {
            item
        }
    }

    private var item: some ToolbarContent {
        #if os(macOS)
        // Leading holds the circle switcher there.
        ToolbarItem(placement: .havenTrailing) { PlansButton() }
        #else
        ToolbarItem(placement: .havenLeading) { PlansButton() }
        #endif
    }

    private struct PlansButton: View {
        @ObservedObject private var store = PlusStore.shared
        @ObservedObject private var calls = CallManager.shared
        var body: some View {
            SuitePlansButton(owned: store.entitled, colors: [HavenTheme.violet, HavenTheme.pink], still: calls.inCall) {
                store.present(.general)
            }
        }
    }
}

/// Presents the paywall from whichever host view is TOPMOST (a sheet cannot present over a sheet that is
/// already up, so the root, the emoji picker, the voice recorder and Settings each register as hosts and
/// only the most recently appeared one presents).
private struct PlusPaywallHost: ViewModifier {
    @ObservedObject private var store = PlusStore.shared
    @State private var id = UUID()
    func body(content: Content) -> some View {
        content
            .onAppear { store.registerHost(id) }
            .onDisappear { store.unregisterHost(id) }
            .sheet(item: Binding(
                get: { store.topHost == id ? store.paywall : nil },
                set: { if $0 == nil { store.paywall = nil } })) { reason in
                PlusSheet(reason: reason)
            }
    }
}

extension View {
    func plusPaywall() -> some View { modifier(PlusPaywallHost()) }
}
