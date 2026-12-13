import SwiftUI
import StoreKit

/// The one place Haven asks for money: what Plus adds, three prices, restore, and the optional note.
struct PlusSheet: View {
    let reason: PlusReason
    @ObservedObject private var store = PlusStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        #if os(macOS)
        HavenMacSheet("Haven Plus") { content }
        #else
        NavigationStack {
            ScrollView { content.padding() }
                .navigationTitle("Haven Plus")
                .havenInlineNavTitle()
                .toolbar { ToolbarItem(placement: .havenConfirmTrailing) { Button("Done") { dismiss() }.havenToolbarPill() } }
        }
        .presentationDetents([.large])
        #endif
    }

    private var headline: LocalizedStringKey {
        switch reason {
        case .general: return "Haven Plus"
        case .emoji: return "Every emoji group is part of Haven Plus"
        case .mediaLength: return "Videos and voice notes over 3 minutes are part of Haven Plus"
        case .theme: return "More colors are part of Haven Plus"
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(headline).font(.title2.bold()).accessibilityIdentifier("PlusTitle")
            VStack(alignment: .leading, spacing: 12) {
                row("face.smiling", "Every emoji", "All emoji groups, not just Smileys and People. Custom emoji stay free.")
                row("video", "Longer videos and voice notes", "Up to 15 minutes. Free is up to 3 minutes.")
                row("paintpalette", "All color palettes", "Six more colors with matching app icons. Sunset and Neutral stay free.")
            }
            Text("Receiving is always free. You will see every emoji, long video and color your friends send.")
                .font(.footnote).foregroundStyle(.secondary)
            Text("Haven Plus is completely optional. Haven is one of more than 24 apps maintained by one person in his spare time, and they don't earn enough to live on. Your support funds new features and the fixes each new device and software update requires. If you find Haven useful, it is appreciated, and the free app stays free either way.")
                .font(.footnote).foregroundStyle(.secondary)
                .accessibilityIdentifier("PlusSupportNote")
            if store.isPlus {
                Label("Haven Plus is unlocked", systemImage: "checkmark.circle.fill")
                    .font(.headline).foregroundStyle(.green).accessibilityIdentifier("PlusUnlocked")
            } else if store.legacy {
                Label("Everything is unlocked because you installed Haven before Plus existed", systemImage: "checkmark.circle.fill")
                    .font(.headline).foregroundStyle(.green).accessibilityIdentifier("PlusLegacy")
            } else {
                ForEach(store.products, id: \.id) { p in
                    Button { Task { await store.buy(p) } } label: {
                        HStack {
                            Text(title(p)).font(.headline)
                            Spacer()
                            Text(p.displayPrice).font(.headline.monospacedDigit())
                        }
                        .padding(.vertical, 8).padding(.horizontal, 4).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.busy)
                    .accessibilityIdentifier("PlusBuy.\(p.id)")
                }
                #if DEBUG
                // App Review screenshots only: the simulator has no StoreKit products, so a UI test pins the two
                // real price points ($5.99/yr, $14.99 once). DEBUG builds only; never compiled into a release.
                if store.products.isEmpty, ProcessInfo.processInfo.environment["HAVEN_PLUS_SHOT_PRICES"] == "1" {
                    ForEach([("haven.plus.yearly", "Yearly", "$5.99"), ("haven.plus.lifetime", "Lifetime", "$14.99")], id: \.0) { row in
                        HStack { Text(row.1).font(.headline); Spacer(); Text(row.2).font(.headline.monospacedDigit()) }
                            .padding(.vertical, 8).padding(.horizontal, 4).frame(maxWidth: .infinity)
                            .foregroundStyle(.white).background(HavenTheme.pink, in: RoundedRectangle(cornerRadius: 10))
                            .accessibilityIdentifier("PlusBuy.\(row.0)")
                    }
                }
                #endif
                if store.products.isEmpty && !Self.shotPrices {
                    Text("Prices are not available right now. Check your connection and try again.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Text("Yearly renews until you cancel in your Apple Account settings. Lifetime is one purchase.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button("Restore Purchases") { Task { await store.restore() } }
                .disabled(store.busy).accessibilityIdentifier("PlusRestore")
            if let m = store.message { Text(LocalizedStringKey(m)).font(.footnote).foregroundStyle(.secondary) }
        }
        .task { await store.loadProducts() }
        .onChange(of: store.entitled) { _, now in if now { dismiss() } }
    }

    /// DEBUG-only App Review screenshot mode (see the price rows above); always false in release.
    private static var shotPrices: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["HAVEN_PLUS_SHOT_PRICES"] == "1"
        #else
        return false
        #endif
    }

    private func title(_ p: Product) -> LocalizedStringKey {
        switch PlusProduct(rawValue: p.id) {
        case .yearly: return "Yearly"
        case .lifetime: return "Lifetime"
        case nil: return LocalizedStringKey(p.displayName)
        }
    }

    private func row(_ icon: String, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).font(.title3).frame(width: 28).foregroundStyle(HavenTheme.pink)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
        }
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
                Text(store.isPlus ? "On" : (store.legacy ? "Included" : "Optional")).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("settings.plus")
        .plusPaywall()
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
                PlusSheet(reason: reason).macSheetFrame()
            }
    }
}

extension View {
    func plusPaywall() -> some View { modifier(PlusPaywallHost()) }
}
