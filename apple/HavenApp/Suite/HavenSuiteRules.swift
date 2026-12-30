// Haven's side of the Miller Suite, as pure rules (no UI, no Keychain, no network), so the logic tests can run them.
// The model that wires them to the App Store is HavenSuite.swift; the plans are in PlusSheet.swift.

import Foundation
import MillerSuite

enum HavenSuiteConfig {
    /// Haven's real bundle id (matches the private registry entry; the registry itself is never committed).
    static let bundleID = "com.blaineam.kith"
    /// The one-time Ultimate Lifetime Haven sells (App Store Connect product, bundle id + ".suite.ultimate.lifetime").
    static let lifetimeProductID = SuiteProductID(bundleID: bundleID, tier: .ultimate, period: .lifetime).string
    static let manageSubscriptionsURL = URL(string: "https://apps.apple.com/account/subscriptions")!

    /// What Haven sells next to its own Plus: Suite and Ultimate (monthly, yearly) and the Ultimate Lifetime. Prices come from StoreKit only.
    static var suiteProductIDs: [String] { StoreKitSuiteSource.productIDs(bundleID: bundleID, family: .utility) }
}

enum HavenSuiteRules {
    /// Haven Plus features are open to anyone who bought Plus itself, who bought Haven while it cost money (docs/PAID-TIER-GRANDFATHER.md),
    /// or whose Miller Suite, Ultimate or Ultimate Lifetime covers Haven. Any one is enough; a purchase never takes another away.
    static func entitled(purchased: Bool, earlierBuyer: Bool, suite: Bool) -> Bool { purchased || earlierBuyer || suite }

    /// Whether a refresh failed to READ a record on this device (a keychain error), as opposed to reading one that does not count
    /// (expired, refunded, wrong app: those are `verify:` errors). An unreadable record is never a no. iCloud errors are left out:
    /// someone signed out of iCloud would otherwise keep an ended Suite for good, and what iCloud did return is copied to the keychain.
    static func unreadable(_ errors: [String]) -> Bool { errors.contains { !$0.hasPrefix("verify:") && !$0.hasPrefix("cloudkit") } }

    /// The one place Haven builds its Suite check. The app passes the package's standard stores; tests pass their own.
    /// `environments` is for tests only: left nil, the package decides from how this build was installed.
    static func makeAccess(trust: SuiteTrust, catalog: SuiteCatalog, stores: [any SuiteEntitlementStore], own: SuiteOwnSource?,
                           environments: Set<SuiteEnvironment>? = nil,
                           clock: @escaping @Sendable () -> Date = { Date() }) -> SuiteAccess {
        let sellers = catalog.sellingBundleIDs.union([HavenSuiteConfig.bundleID])
        let verifier = environments.map { SuiteVerifier(trust: trust, allowedBundleIDs: sellers, acceptedEnvironments: $0) }
            ?? SuiteVerifier.forThisBuild(trust: trust, allowedBundleIDs: sellers)
        return SuiteAccess(verifier: verifier, stores: stores, own: own, catalog: catalog, clock: clock)
    }
}
