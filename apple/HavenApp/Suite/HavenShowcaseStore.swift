// Haven's two stores behind the shared graphic paywall: its own Plus (`PlusStore`) and the Miller Suite plans
// (`SuitePaywallModel`). Nothing is bought or unlocked here.

import Combine
import Foundation
import Observation
import StoreKit
import MillerSuite

@MainActor @Observable
final class HavenShowcaseStore: SuiteShowcaseStore {
    @ObservationIgnored private let bundles: SuiteModelShowcaseStore
    @ObservationIgnored private var changes: AnyCancellable?
    /// `PlusStore` is an `ObservableObject`, which the screen does not watch: each change there bumps this.
    private var revision = 0
    private var loaded = false
    private var bundleMessage: String?

    init() {
        let model = SuitePaywallModel(bundleID: HavenSuiteConfig.bundleID, family: .utility)
        model.onPurchased = { await PlusStore.shared.refresh() }
        // A Suite that covers Haven is already theirs: none of its plans is offered again.
        bundles = SuiteModelShowcaseStore(model: model) { _, _ in PlusStore.shared.suite }
        changes = PlusStore.shared.objectWillChange.receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.revision += 1 } }
    }

    var offers: [SuiteShowcaseOffer] {
        _ = revision
        var all = plusOffers + bundles.offers
        #if DEBUG
        if bundles.offers.isEmpty { all += Self.shotSuiteOffers }
        #endif
        let lifetime = String(localized: "One payment, no subscription and nothing to cancel. It unlocks every app and game in the Miller Suite, including ones added later.")
        for i in all.indices where all[i].bundle == .ultimate && all[i].term == .once { all[i].terms = lifetime }
        return all
    }

    /// Plus itself. Someone who has it (bought, an earlier buyer of the paid app, or through the Suite) is offered neither plan.
    private var plusOffers: [SuiteShowcaseOffer] {
        let plus = PlusStore.shared
        return PlusProduct.allCases.compactMap { kind in
            let product = plus.products.first { $0.id == kind.rawValue }
            var shown = product?.displayPrice
            var amount = product?.price ?? 0
            #if DEBUG
            // App Review screenshots only: the simulator has no StoreKit products, so a UI test pins the two real price points.
            if shown == nil, Self.environment["HAVEN_PLUS_SHOT_PRICES"] == "1" {
                (shown, amount) = kind == .yearly ? ("$5.99", 5.99) : ("$14.99", 14.99)
            }
            #endif
            guard let price = shown ?? (plus.entitled ? "" : nil) else { return nil }
            return SuiteShowcaseOffer(id: kind.rawValue,
                                      name: kind == .yearly ? String(localized: "Yearly") : String(localized: "Lifetime"),
                                      detail: kind == .yearly ? nil : String(localized: "Pay once, keep it"),
                                      displayPrice: price, price: amount,
                                      term: kind == .yearly ? .yearly(trialDays: nil) : .once, owned: plus.entitled)
        }
    }

    var busy: Bool { _ = revision; return PlusStore.shared.busy || bundles.busy }

    var message: String? {
        _ = revision
        if let m = PlusStore.shared.message { return NSLocalizedString(m, comment: "") }
        if let bundleMessage { return bundleMessage }
        // Said whenever Plus itself has no price, even while the Suite's plans show: Plus must not just be missing.
        guard loaded, plusOffers.isEmpty else { return nil }
        return String(localized: "Prices are not available right now. Check your connection and try again.")
    }

    func load() async {
        await PlusStore.shared.loadProducts()
        await bundles.load()
        loaded = true
    }

    func buy(_ id: String) async -> SuiteShowcaseOutcome {
        bundleMessage = nil
        if PlusProduct(rawValue: id) != nil {
            guard let product = PlusStore.shared.products.first(where: { $0.id == id }) else { return .failed }
            return await PlusStore.shared.buy(product)
        }
        let outcome = await bundles.buy(id)
        if outcome == .failed { bundleMessage = bundles.message }
        return outcome
    }

    /// One App Store sync; `PlusStore` then re-reads Plus, the earlier purchase of the app and the Suite.
    func restore() async {
        bundleMessage = nil
        await PlusStore.shared.restore()
    }

    #if DEBUG
    private static var environment: [String: String] { ProcessInfo.processInfo.environment }

    /// App Review screenshots only. The prices come from the test run's environment, so none is written down here:
    /// `HAVEN_SUITE_SHOT_PRICES="suite.monthly=$0.00;ultimate.lifetime=$0.00"`.
    private static var shotSuiteOffers: [SuiteShowcaseOffer] {
        let pinned = Dictionary((environment["HAVEN_SUITE_SHOT_PRICES"] ?? "").split(separator: ";").compactMap { pair -> (String, String)? in
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            return parts.count == 2 ? (parts[0], parts[1]) : nil
        }, uniquingKeysWith: { a, _ in a })
        guard !pinned.isEmpty else { return [] }
        return HavenSuiteConfig.suiteProductIDs.compactMap { id in
            guard let product = SuiteProductID.parse(id),
                  let price = pinned["\(product.tier.rawValue).\(product.period.rawValue)"] else { return nil }
            let amount = Decimal(string: price.filter { $0.isNumber || $0 == "." }) ?? 0
            let name: String
            let term: SuiteShowcaseOffer.Term
            switch product.period {
            case .monthly: (name, term) = ("Monthly", .monthly(trialDays: nil))
            case .yearly: (name, term) = ("Yearly", .yearly(trialDays: nil))
            case .lifetime: (name, term) = ("Lifetime", .once)
            }
            return SuiteShowcaseOffer(id: id, name: name, displayPrice: price, price: amount, term: term,
                                      owned: PlusStore.shared.suite, bundle: product.tier)
        }
    }
    #endif
}
