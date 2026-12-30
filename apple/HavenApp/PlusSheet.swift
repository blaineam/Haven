import SwiftUI
import StoreKit
import MillerSuite

/// The one place Haven asks for money. Hero that shows what Plus adds (live), benefit previews, two plan cards
/// (prices only from the App Store), one call to action, then restore and the optional-support note.
@MainActor
struct PlusSheet: View {
    let reason: PlusReason
    @ObservedObject private var store = PlusStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var selected = PlusProduct.yearly.rawValue
    /// Miller Suite plans sold next to Plus. Prices come from the App Store only.
    @State private var suiteModel = SuitePaywallModel(bundleID: HavenSuiteConfig.bundleID, family: .utility)
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View { sheet.onAppear { PlansOffer.center.plansOpened() } }

    @ViewBuilder private var sheet: some View {
        #if os(macOS)
        HavenMacSheet("Haven Plus") { content }
        #else
        NavigationStack {
            ScrollView { content.padding(.horizontal).padding(.bottom, 24) }
                .background(HavenBackground())
                .navigationTitle("Haven Plus")
                .havenInlineNavTitle()
                .toolbar { ToolbarItem(placement: .havenConfirmTrailing) { Button("Done") { dismiss() }.havenToolbarPill() } }
        }
        .presentationDetents([.large])
        #endif
    }

    private var headline: LocalizedStringKey {
        switch reason {
        case .general: return "Make every message yours"
        case .emoji: return "Every emoji group is part of Haven Plus"
        case .mediaLength: return "Videos and voice notes over 3 minutes are part of Haven Plus"
        case .theme: return "More colors are part of Haven Plus"
        case .customEmoji: return "Sending custom emoji is part of Haven Plus"
        case .gif: return "Sending GIFs is part of Haven Plus"
        case .mediaCount: return "Posts with more than 10 photos and videos are part of Haven Plus"
        case .quality: return "Higher quality photos and videos are part of Haven Plus"
        case .callSize: return "Calls with more than 3 people are part of Haven Plus"
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            PlusHero(reason: reason)
            Text(headline).font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader).accessibilityIdentifier("PlusTitle")
            PlusBenefits(focus: reason)
            if store.isPlus {
                unlocked("Haven Plus is unlocked", id: "PlusUnlocked")
            } else if store.legacy {
                unlocked("You bought Haven while it was paid, so Plus is yours for life", id: "PlusLegacy")
            } else if store.suite {
                unlocked("Haven Plus is included with your Miller Suite", id: "PlusSuite")
            } else {
                plans
                suitePlans
            }
            Text("Receiving is always free. You will see every emoji, long video and color your friends send.")
                .font(.footnote).foregroundStyle(.secondary)
            Text("Haven Plus is completely optional. Haven is one of more than 24 apps that one person makes as a hobby project, not as a full-time job. Your support funds new features and the fixes each new device and software update requires. If you find Haven useful, it is appreciated, and the free app stays free either way.")
                .font(.footnote).foregroundStyle(.secondary)
                .accessibilityIdentifier("PlusSupportNote")
            Button("Restore Purchases") { Task { await store.restore() } }
                .disabled(store.busy).accessibilityIdentifier("PlusRestore")
            // Guideline 3.1.2: a subscription paywall links the Terms of Use (Apple's standard EULA) and the Privacy Policy.
            HStack(spacing: 16) {
                Link("Terms of Use", destination: TermsPolicy.eulaURL).accessibilityIdentifier("PlusTerms")
                Link("Privacy Policy", destination: TermsPolicy.privacyPolicyURL).accessibilityIdentifier("PlusPrivacy")
            }
            .font(.footnote)
            if let m = store.message { Text(LocalizedStringKey(m)).font(.footnote).foregroundStyle(.secondary) }
        }
        .task {
            suiteModel.onPurchased = { await store.refresh() }
            await store.loadProducts()
            await suiteModel.load()
        }
        .onChange(of: store.entitled) { _, now in if now { dismiss() } }
    }

    private func unlocked(_ text: LocalizedStringKey, id: String) -> some View {
        Label(text, systemImage: "checkmark.seal.fill")
            .font(.headline).foregroundStyle(PlusStyle.gradient)
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(.background, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .accessibilityIdentifier(id)
    }

    // MARK: plans

    private var options: [PlusPlan] {
        var list: [PlusPlan] = store.products.compactMap { p in
            guard let kind = PlusProduct(rawValue: p.id) else { return nil }
            return PlusPlan(kind: kind, price: p.displayPrice, amount: NSDecimalNumber(decimal: p.price).doubleValue, product: p)
        }
        #if DEBUG
        // App Review screenshots only: the simulator has no StoreKit products, so a UI test pins the two real price
        // points ($5.99/yr, $14.99 once). DEBUG builds only; never compiled into a release.
        if list.isEmpty, Self.shotPrices {
            list = [PlusPlan(kind: .yearly, price: "$5.99", amount: 5.99, product: nil),
                    PlusPlan(kind: .lifetime, price: "$14.99", amount: 14.99, product: nil)]
        }
        #endif
        return list.sorted { $0.kind.order < $1.kind.order }
    }

    /// Years of Yearly that one Lifetime costs, from the real prices. Nil unless both are present.
    private func breakEvenYears(_ plans: [PlusPlan]) -> String? {
        guard let y = plans.first(where: { $0.kind == .yearly })?.amount, y > 0,
              let l = plans.first(where: { $0.kind == .lifetime })?.amount, l > 0 else { return nil }
        let f = NumberFormatter(); f.maximumFractionDigits = 1; f.minimumFractionDigits = 0
        return f.string(from: NSNumber(value: l / y))
    }

    @ViewBuilder private var plans: some View {
        let list = options
        if list.isEmpty {
            Text("Prices are not available right now. Check your connection and try again.")
                .font(.footnote).foregroundStyle(.secondary)
        } else {
            let years = breakEvenYears(list)
            VStack(spacing: 10) { ForEach(list) { planCard($0, years: years) } }
            Button { buySelected(list) } label: {
                Text("Unlock Haven Plus").frame(maxWidth: .infinity)
            }
            .buttonStyle(PlusCTAStyle())
            .disabled(store.busy || list.first(where: { $0.kind.rawValue == selected })?.product == nil)
            .accessibilityIdentifier("PlusCTA")
            Text("Yearly renews until you cancel in your Apple Account settings. Lifetime is one purchase.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    // MARK: Miller Suite

    private var suiteSubscriptions: [SuitePaywallModel.Plan] { suiteModel.plans.filter { $0.kind != .lifetime } }
    private var suiteLifetime: SuitePaywallModel.Plan? { suiteModel.plans.first { $0.kind == .lifetime } }
    /// The subscription picked in the list (the yearly one until the person chooses); never the lifetime, which has its own button.
    private var suiteChoice: SuitePaywallModel.Plan? {
        let subs = suiteSubscriptions
        return subs.first { $0.id == suiteModel.selected } ?? subs.first { $0.kind == .yearly } ?? subs.first
    }

    private func suiteTitle(_ plan: SuitePaywallModel.Plan) -> String {
        switch (plan.tier, plan.kind) {
        case (.ultimate?, .lifetime): return String(localized: "Ultimate Lifetime")
        case (.ultimate?, .yearly): return String(localized: "Ultimate Yearly")
        case (.ultimate?, _): return String(localized: "Ultimate Monthly")
        case (_, .yearly): return String(localized: "Suite Yearly")
        default: return String(localized: "Suite Monthly")
        }
    }

    @ViewBuilder private var suitePlans: some View {
        if !suiteSubscriptions.isEmpty || suiteLifetime != nil {
            VStack(alignment: .leading, spacing: 10) {
                Text("Or get Haven Plus with the Miller Suite").font(.title3.bold())
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                Text("Haven Plus is included in Suite and Ultimate, which also unlock the paid features of the other apps by the same developer.")
                    .font(.footnote).foregroundStyle(.secondary)
                ForEach(suiteSubscriptions) { suiteCard($0) }
                if let choice = suiteChoice {
                    Button {
                        suiteModel.selected = choice.id
                        Task { await suiteModel.buySelected() }
                    } label: { Text("Subscribe to Miller Suite").frame(maxWidth: .infinity) }
                    .buttonStyle(PlusCTAStyle())
                    .disabled(suiteModel.busy || store.busy)
                    .accessibilityIdentifier("SuiteSubscribe")
                    Text(SuiteCopy.renewalLine(period: choice.kind == .yearly ? .year : .month, trialDays: choice.trialDays, price: choice.displayPrice))
                        .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("SuiteRenewalLine")
                }
                if let life = suiteLifetime { lifetimeCard(life) }
                if let m = suiteModel.message, !suiteModel.busy, suiteModel.plans.isEmpty {
                    Text(LocalizedStringKey(m)).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 8)
        }
    }

    private func suiteCard(_ plan: SuitePaywallModel.Plan) -> some View {
        let on = plan.id == suiteChoice?.id
        return Button { withAnimation(HavenTheme.snappy) { suiteModel.selected = plan.id } } label: {
            (typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(alignment: .center, spacing: 12))) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(on ? AnyShapeStyle(PlusStyle.gradient) : AnyShapeStyle(.secondary))
                VStack(alignment: .leading, spacing: 2) {
                    Text(suiteTitle(plan)).font(.headline)
                    Text(plan.kind == .yearly ? String(localized: "Billed every year") : String(localized: "Billed every month"))
                        .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let save = suiteModel.savings(for: plan) {
                        Text(String(format: String(localized: "Save %lld%%"), save)).font(.caption.weight(.semibold)).foregroundStyle(HavenTheme.violet)
                    }
                }
                if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
                Text(plan.displayPrice).font(.title2.bold().monospacedDigit())
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(.background, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(on ? AnyShapeStyle(PlusStyle.gradient) : AnyShapeStyle(Color.primary.opacity(0.12)), lineWidth: on ? 2.5 : 1))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("SuiteBuy.\(plan.id)")
    }

    /// The one-time purchase: its own card with its own button, apart from the subscriptions.
    private func lifetimeCard(_ plan: SuitePaywallModel.Plan) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(suiteTitle(plan)).font(.headline)
                    Text("One payment. Every app and game, for good.").font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Text(plan.displayPrice).font(.title2.bold().monospacedDigit())
            }
            Text("One payment, no subscription and nothing to cancel. It unlocks every app and game in the Miller Suite, including ones added later.")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button {
                suiteModel.selected = plan.id
                Task { await suiteModel.buySelected() }
            } label: { Text("Unlock for good").frame(maxWidth: .infinity) }
            .buttonStyle(PlusCTAStyle())
            .disabled(suiteModel.busy || store.busy)
            .accessibilityIdentifier("SuiteLifetimeBuy")
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("SuiteLifetimeCard")
    }

    private func planCard(_ plan: PlusPlan, years: String?) -> some View {
        let on = plan.kind.rawValue == selected
        let sub: String = plan.kind == .yearly
            ? String(localized: "Billed every year")
            : (years.map { String(format: String(localized: "Pays for itself after %@ years of Yearly"), $0) } ?? String(localized: "Pay once, keep it"))
        return Button { withAnimation(HavenTheme.snappy) { selected = plan.kind.rawValue } } label: {
            (typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(alignment: .center, spacing: 12))) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(on ? AnyShapeStyle(PlusStyle.gradient) : AnyShapeStyle(.secondary))
                VStack(alignment: .leading, spacing: 2) {
                    Text(plan.kind == .yearly ? "Yearly" : "Lifetime").font(.headline)
                    Text(sub).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
                Text(plan.price).font(.title2.bold().monospacedDigit())
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(.background, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(on ? AnyShapeStyle(PlusStyle.gradient) : AnyShapeStyle(Color.primary.opacity(0.12)), lineWidth: on ? 2.5 : 1))
            .shadow(color: on ? HavenTheme.pink.opacity(0.25) : .clear, radius: 12, y: 6)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("PlusBuy.\(plan.kind.rawValue)")
    }

    private func buySelected(_ list: [PlusPlan]) {
        guard let p = list.first(where: { $0.kind.rawValue == selected })?.product else { return }
        Task { await store.buy(p) }
    }

    /// DEBUG-only App Review screenshot mode (see `options`); always false in release.
    private static var shotPrices: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["HAVEN_PLUS_SHOT_PRICES"] == "1"
        #else
        return false
        #endif
    }
}

private struct PlusPlan: Identifiable {
    let kind: PlusProduct
    let price: String
    let amount: Double
    let product: Product?
    var id: String { kind.rawValue }
}

private extension PlusProduct {
    var order: Int { self == .yearly ? 0 : 1 }
}

/// Plus's own accent: Haven violet into pink only (never the palette's last stop, which can be amber).
enum PlusStyle {
    static var gradient: LinearGradient {
        LinearGradient(colors: [HavenTheme.violet, HavenTheme.pink], startPoint: .leading, endPoint: .trailing)
    }
}

private struct PlusCTAStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline).foregroundStyle(.white)
            .padding(.vertical, 16).frame(maxWidth: .infinity)
            .background(PlusStyle.gradient, in: Capsule())
            .opacity(enabled ? (configuration.isPressed ? 0.9 : 1) : 0.45)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .shadow(color: HavenTheme.pink.opacity(enabled ? 0.35 : 0), radius: 12, y: 6)
            .animation(HavenTheme.snappy, value: configuration.isPressed)
    }
}

// MARK: hero

/// A live demonstration of the three things Plus adds: emoji spring in, a recording bar grows from 3 to 15 minutes,
/// and the whole card re-tints through the paid palettes. Still (first frame of the focused scene) under Reduce Motion;
/// a specific reason (locked emoji, long video, colors) pins its own scene instead of cycling.
private struct PlusHero: View {
    let reason: PlusReason
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var scene = 0
    @State private var beat = 0
    private static let palettes = ["ocean", "grape", "rose", "forest", "sky", "ember"].map { HavenPalette.resolve($0) }
    private static let emoji = ["🦊", "🌮", "🚀", "🎸", "🪐", "🏔️"]

    private var pinned: Int? {
        switch reason {
        case .general: return nil
        case .emoji, .customEmoji, .gif: return 0
        case .mediaLength, .mediaCount, .quality, .callSize: return 1
        case .theme: return 2
        }
    }
    private var tint: Color { HavenPalette.color(Self.palettes[beat % Self.palettes.count].stops[1]) }
    private var tint2: Color { HavenPalette.color(Self.palettes[beat % Self.palettes.count].stops[0]) }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(LinearGradient(colors: [tint2.opacity(0.5), tint.opacity(0.32)], startPoint: .topLeading, endPoint: .bottomTrailing))
            RoundedRectangle(cornerRadius: 28, style: .continuous).strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
            ZStack {
                emojiScene.opacity((pinned ?? scene) == 0 ? 1 : 0)
                mediaScene.opacity((pinned ?? scene) == 1 ? 1 : 0)
                themeScene.opacity((pinned ?? scene) == 2 ? 1 : 0)
            }
            .padding(18)
        }
        .frame(minHeight: 150)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: scene)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.5), value: beat)
        .accessibilityHidden(true)
        .task(id: reduceMotion) {
            guard !reduceMotion else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_400_000_000)
                if Task.isCancelled { break }
                beat += 1
                if pinned == nil, beat % 3 == 0 { scene = (scene + 1) % 3 }
            }
        }
    }

    private var emojiScene: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                ForEach(Array(Self.emoji.enumerated()), id: \.offset) { i, e in
                    let lit = reduceMotion || (beat % 3 >= 0 && i <= (beat % 6))
                    Text(e).font(.system(size: 30))
                        .frame(width: 46, height: 46)
                        .background(.background.opacity(0.7), in: Circle())
                        .scaleEffect(lit ? 1 : 0.6).opacity(lit ? 1 : 0.35)
                }
            }
            Text("Every emoji").font(.subheadline.weight(.semibold))
                .opacity(typeSize.isAccessibilitySize ? 0 : 1).frame(height: typeSize.isAccessibilitySize ? 0 : nil)
        }
    }

    private var mediaScene: some View {
        let long = reduceMotion || beat % 2 == 1
        return VStack(spacing: 12) {
            Text(long ? "15:00" : "3:00").font(.system(size: 40, weight: .bold, design: .rounded).monospacedDigit())
                .contentTransition(.numericText())
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.12))
                    Capsule().fill(PlusStyle.gradient).frame(width: g.size.width * (long ? 1 : 0.2))
                    Rectangle().fill(Color.primary.opacity(0.5)).frame(width: 2, height: 16).offset(x: g.size.width * 0.2)
                }
            }
            .frame(height: 10)
            Text("Longer videos and voice notes").font(.subheadline.weight(.semibold))
                .opacity(typeSize.isAccessibilitySize ? 0 : 1).frame(height: typeSize.isAccessibilitySize ? 0 : nil)
        }
    }

    private var themeScene: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                ForEach(Array(Self.palettes.enumerated()), id: \.offset) { i, p in
                    let on = i == beat % Self.palettes.count
                    Circle()
                        .fill(LinearGradient(colors: [HavenPalette.color(p.stops[0]), HavenPalette.color(p.stops[1])], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 38, height: 38)
                        .overlay(Circle().strokeBorder(.white.opacity(on ? 0.9 : 0), lineWidth: 3))
                        .scaleEffect(on ? 1.18 : 1)
                }
            }
            Text("All color palettes").font(.subheadline.weight(.semibold))
                .opacity(typeSize.isAccessibilitySize ? 0 : 1).frame(height: typeSize.isAccessibilitySize ? 0 : nil)
        }
    }
}

// MARK: benefits

/// Three previews, not bullets. The card for what the person just tried to use carries a ring so the paywall leads in.
private struct PlusBenefits: View {
    let focus: PlusReason
    @Environment(\.dynamicTypeSize) private var typeSize
    private let columns = [GridItem(.adaptive(minimum: 300), spacing: 10, alignment: .top)]

    var body: some View {
        LazyVGrid(columns: columns, spacing: 10) {
            card(.emoji, "Every emoji, custom emoji and GIFs", "All emoji groups, and sending custom emoji and GIFs. If you already used them, they stay free for you.") {
                HStack(spacing: 2) { ForEach(["🦊", "🌮", "🚀", "🎸"], id: \.self) { Text($0).font(.body) } }
            }
            card(.mediaCount, "More in every post", "Up to 30 photos and videos per post. Free is up to 10.") {
                HStack(spacing: 3) { ForEach(0..<4, id: \.self) { _ in RoundedRectangle(cornerRadius: 3).fill(PlusStyle.gradient).frame(width: 14, height: 14) } }
            }
            card(.quality, "Higher quality photos and videos", "Sharper photos, and smoother videos at 60 frames a second, for any post. Send the original too.") {
                Image(systemName: "sparkles").font(.title3).foregroundStyle(PlusStyle.gradient)
            }
            card(.callSize, "Bigger group calls", "Calls with more than 3 people. Free calls are up to 3.") {
                Image(systemName: "person.3.fill").font(.title3).foregroundStyle(PlusStyle.gradient)
            }
            card(.mediaLength, "Longer videos and voice notes", "Up to 15 minutes. Free is up to 3 minutes.") {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.12))
                        Capsule().fill(PlusStyle.gradient)
                        Capsule().fill(.white.opacity(0.85)).frame(width: 2).offset(x: g.size.width * 0.2)
                    }
                }.frame(height: 8)
            }
            card(.theme, "All color palettes", "Six more colors with matching app icons. Sunset and Neutral stay free.") {
                HStack(spacing: 4) {
                    ForEach(["ocean", "grape", "rose", "forest", "sky", "ember"], id: \.self) { id in
                        let p = HavenPalette.resolve(id)
                        Circle().fill(LinearGradient(colors: [HavenPalette.color(p.stops[0]), HavenPalette.color(p.stops[1])], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 13, height: 13)
                    }
                }
            }
        }
    }

    private func card<P: View>(_ r: PlusReason, _ title: LocalizedStringKey, _ detail: LocalizedStringKey,
                               @ViewBuilder preview: () -> P) -> some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout(alignment: .center, spacing: 14))
        return layout {
            preview().dynamicTypeSize(...DynamicTypeSize.xxxLarge).frame(width: 96, alignment: .leading).clipped().accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(focus == r ? AnyShapeStyle(PlusStyle.gradient) : AnyShapeStyle(Color.primary.opacity(0.08)), lineWidth: focus == r ? 2 : 1))
        .accessibilityElement(children: .combine)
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
