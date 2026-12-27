// Haven's side of the Miller Suite, as pure rules (no UI, no Keychain, no network), so the logic tests can run them.
// The model that wires them to the App Store is HavenSuite.swift; the plans are in PlusSheet.swift.

import Foundation
import MillerSuite

enum HavenSuiteConfig {
    /// Haven's real bundle id (matches the private registry entry; the registry itself is never committed).
    static let bundleID = "com.blaineam.kith"
    /// The one-time Ultimate Lifetime Haven sells (App Store Connect product, bundle id + ".suite.ultimate.lifetime").
    static let lifetimeProductID = SuiteProductID(bundleID: bundleID, tier: .ultimate, period: .lifetime).string
    /// Shared keychain group (without the team prefix, which is read at runtime). The same group every Suite app uses, so a
    /// Suite bought in one app is known to the others on this device. Nothing else of Haven's is ever stored in it.
    static let keychainGroup = "com.blainemiller.suite.entitlement"
    static let keychainService = "suite"
    static let manageSubscriptionsURL = URL(string: "https://apps.apple.com/account/subscriptions")!

    /// What Haven sells next to its own Plus: Suite and Ultimate (monthly, yearly) and the Ultimate Lifetime. Prices come from StoreKit only.
    static var suiteProductIDs: [String] { StoreKitSuiteSource.productIDs(bundleID: bundleID, family: .utility) }
}

enum HavenSuiteRules {
    /// Haven Plus features are open to anyone who bought Plus itself, who bought Haven while it cost money (docs/PAID-TIER-GRANDFATHER.md),
    /// or whose Miller Suite, Ultimate or Ultimate Lifetime covers Haven. Any one is enough; a purchase never takes another away.
    static func entitled(purchased: Bool, earlierBuyer: Bool, suite: Bool) -> Bool { purchased || earlierBuyer || suite }

    /// Whether a refresh failed to READ a record (a store error), as opposed to reading one that does not count (expired, refunded,
    /// wrong app: those are `verify:` errors). An unreadable record is never a no.
    static func unreadable(_ errors: [String]) -> Bool { errors.contains { !$0.hasPrefix("verify:") } }

    /// The one place Haven builds its Suite check. Only the keychain store is passed in by the app: Haven does not use iCloud for this,
    /// so the Apple-signed record stays on the device (see docs/PAID-TIER.md).
    static func makeAccess(trust: SuiteTrust, catalog: SuiteCatalog, environments: Set<SuiteEnvironment>,
                           stores: [SuiteEntitlementStore], own: SuiteOwnSource?,
                           clock: @escaping @Sendable () -> Date = { Date() }) -> SuiteAccess {
        let verifier = SuiteVerifier(trust: trust, allowedBundleIDs: catalog.sellingBundleIDs.union([HavenSuiteConfig.bundleID]),
                                     acceptedEnvironments: environments)
        return SuiteAccess(verifier: verifier, stores: stores, own: own, catalog: catalog, clock: clock)
    }
}
