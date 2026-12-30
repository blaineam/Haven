import XCTest
import CryptoKit
import MillerSuite
@testable import HavenLogicTests

/// Haven and the Miller Suite: people who paid keep Plus, and Suite / Ultimate / the Ultimate Lifetime open it too.
/// The signing below stands in for Apple's (chain validation itself needs real certificates and is MillerSuite's own test).
final class HavenEarlierBuyerTests: XCTestCase {
    private let day: TimeInterval = 86_400

    /// Everyone who bought Haven while it cost $9.99 keeps Plus for life, whether or not they own a Suite.
    func testEveryPaidBuyerKeepsPlusForLife() {
        for back in [1.0, 2, 30, 120, 365] {
            let bought = PlusTier.freeSwitchDate.addingTimeInterval(-back * day)
            XCTAssertTrue(PlusTier.grandfathered(originalPurchaseDate: bought), "\(back) days before the free switch")
            XCTAssertTrue(HavenSuiteRules.entitled(purchased: false, earlierBuyer: PlusTier.grandfathered(originalPurchaseDate: bought), suite: false))
        }
    }

    func testFreeDownloadsAreNotEarlierBuyers() {
        for after in [0.0, 1, 30, 200] {
            let installed = PlusTier.freeSwitchDate.addingTimeInterval(after * day)
            XCTAssertFalse(PlusTier.grandfathered(originalPurchaseDate: installed), "\(after) days after")
            XCTAssertFalse(HavenSuiteRules.entitled(purchased: false, earlierBuyer: false, suite: false))
        }
    }

    /// Any one source is enough, and none takes another away.
    func testTheThreeSourcesAreAnOr() {
        for p in [false, true] { for e in [false, true] { for s in [false, true] {
            XCTAssertEqual(HavenSuiteRules.entitled(purchased: p, earlierBuyer: e, suite: s), p || e || s, "\(p) \(e) \(s)")
        } } }
    }

    /// An unreadable record (locked keychain, store error) is never read as "no"; an expired or refunded one is.
    func testUnreadableIsNotANo() {
        XCTAssertFalse(HavenSuiteRules.unreadable([]))
        XCTAssertFalse(HavenSuiteRules.unreadable(["verify: expired", "verify: revoked"]))
        XCTAssertTrue(HavenSuiteRules.unreadable(["keychain: errSecInteractionNotAllowed"]))
        XCTAssertTrue(HavenSuiteRules.unreadable(["verify: expired", "keychain: unreadable"]))
        XCTAssertTrue(HavenSuiteRules.unreadable(["keychain-legacy: keychain read -25308"]))
    }

    /// Signed out of iCloud, or offline: the keychain still answers, so an ended Suite is not kept for good.
    func testAnICloudErrorAloneIsStillAnAnswer() {
        XCTAssertFalse(HavenSuiteRules.unreadable(["cloudkit: not authenticated", "cloudkit save: network unavailable", "verify: expired"]))
        XCTAssertTrue(HavenSuiteRules.unreadable(["cloudkit: not authenticated", "keychain: locked"]))
    }
}

final class HavenSuiteLifetimeTests: XCTestCase {
    private let day: TimeInterval = 86_400
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let luma = "com.blainemiller.Luma"
    private let key = P256.Signing.PrivateKey()

    private struct StubTrust: SuiteTrust {
        let key: P256.Signing.PublicKey
        func leafKey(chain: [Data], at date: Date) throws -> P256.Signing.PublicKey { key }
    }
    private struct StubOwn: SuiteOwnSource {
        var pairs: [SuiteJWSPair]
        func currentTransactions() async -> [SuiteJWSPair] { pairs }
    }

    private func b64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    private func jws(_ payload: [String: Any]) -> String {
        let header = try! JSONSerialization.data(withJSONObject: ["alg": "ES256", "x5c": ["AAAA", "BBBB"]])
        let body = try! JSONSerialization.data(withJSONObject: payload)
        let input = b64url(header) + "." + b64url(body)
        return input + "." + b64url(try! key.signature(for: Data(input.utf8)).rawRepresentation)
    }
    private func transaction(bundle: String = HavenSuiteConfig.bundleID, product: String? = nil, original: String = "7000",
                             expires: Date? = nil, revoked: Date? = nil, env: String = "Production") -> String {
        var p: [String: Any] = ["bundleId": bundle, "productId": product ?? HavenSuiteConfig.lifetimeProductID,
                                "originalTransactionId": original, "environment": env]
        if let expires { p["expiresDate"] = expires.timeIntervalSince1970 * 1000 }
        if let revoked { p["revocationDate"] = revoked.timeIntervalSince1970 * 1000 }
        return jws(p)
    }
    private let catalog = SuiteCatalog(families: ["com.blaineam.kith": .utility, "com.blainemiller.Luma": .utility, "com.blainemiller.zap": .game])

    private func access(own: [String] = [], stores: [SuiteEntitlementStore] = [InMemoryEntitlementStore()],
                        envs: Set<SuiteEnvironment> = [.production], at: Date? = nil, catalog custom: SuiteCatalog? = nil) -> SuiteAccess {
        let when = at ?? now
        return HavenSuiteRules.makeAccess(trust: StubTrust(key: key.publicKey), catalog: custom ?? catalog, stores: stores,
                                          own: StubOwn(pairs: own.map { SuiteJWSPair(transaction: $0, renewal: nil) }), environments: envs, clock: { when })
    }

    // MARK: what Haven sells

    func testTheLifetimeProductIsTheOneInAppStoreConnect() {
        XCTAssertEqual(HavenSuiteConfig.lifetimeProductID, "com.blaineam.kith.suite.ultimate.lifetime")
        let id = SuiteProductID.parse(HavenSuiteConfig.lifetimeProductID)
        XCTAssertEqual(id?.tier, .ultimate)
        XCTAssertEqual(id?.isLifetime, true)
        XCTAssertTrue(id?.belongs(to: HavenSuiteConfig.bundleID) ?? false)
    }

    func testHavenSellsSuiteUltimateAndTheLifetimeNextToItsOwnPlus() {
        XCTAssertEqual(Set(HavenSuiteConfig.suiteProductIDs), [
            "com.blaineam.kith.suite.suite.monthly", "com.blaineam.kith.suite.suite.yearly",
            "com.blaineam.kith.suite.ultimate.monthly", "com.blaineam.kith.suite.ultimate.yearly",
            "com.blaineam.kith.suite.ultimate.lifetime"])
        // Haven's own Plus products are not Suite products and are untouched.
        for own in PlusProduct.allCases { XCTAssertFalse(HavenSuiteConfig.suiteProductIDs.contains(own.rawValue)) }
        XCTAssertEqual(PlusProduct.allCases.map(\.rawValue), ["haven.plus.yearly", "haven.plus.lifetime"])
    }

    func testTheRegistryFileShapeNamesHaven() throws {
        let json = #"{"games": ["com.blainemiller.zap"], "utilities": ["com.blaineam.kith", "com.blainemiller.Luma"]}"#
        let loaded = try SuiteCatalog(registryJSON: Data(json.utf8))
        XCTAssertEqual(loaded.family(of: HavenSuiteConfig.bundleID), .utility)
        XCTAssertTrue(loaded.sellingBundleIDs.contains(HavenSuiteConfig.bundleID))
    }

    // MARK: accepting the lifetime

    func testALifetimeBoughtInHavenCoversHavenForever() async throws {
        let a = access(own: [transaction()])
        let refreshed = await a.refresh()
        let e = try XCTUnwrap(refreshed)
        XCTAssertTrue(e.isLifetime)
        XCTAssertEqual(e.tier, .ultimate)
        XCTAssertEqual(e.expiresAt, SuiteEntitlement.neverExpires)
        let covers = await a.covers(bundleID: HavenSuiteConfig.bundleID)
        XCTAssertTrue(covers)
        XCTAssertTrue(e.isActive(at: now.addingTimeInterval(80 * 365 * day)))
    }

    func testALifetimeBoughtInAnotherAppOpensHavenThroughTheSharedRecord() async throws {
        let store = InMemoryEntitlementStore()
        _ = await access(own: [transaction(bundle: luma, product: "\(luma).suite.ultimate.lifetime")], stores: [store]).refresh()
        // Later, in Haven: nothing bought here, the verified record is read from the shared keychain.
        let a = access(stores: [store], at: now.addingTimeInterval(20 * 365 * day))
        let record = await a.refresh()
        XCTAssertNotNil(record)
        let covers = await a.covers(bundleID: HavenSuiteConfig.bundleID)
        XCTAssertTrue(covers)
    }

    func testTheLifetimeCoversGamesAndUtilitiesAlike() async {
        let a = access(own: [transaction()])
        _ = await a.refresh()
        let game = await a.covers(bundleID: "com.blainemiller.zap"), utility = await a.covers(bundleID: "com.blainemiller.Luma")
        XCTAssertTrue(game && utility)
    }

    func testASuiteSubscriptionCoversHavenButPlayerWonDoesNot() async {
        let suite = access(own: [transaction(product: "\(HavenSuiteConfig.bundleID).suite.suite.yearly", expires: now.addingTimeInterval(200 * day))])
        _ = await suite.refresh()
        let suiteCovers = await suite.covers(bundleID: HavenSuiteConfig.bundleID)
        XCTAssertTrue(suiteCovers)
        let games = access(own: [transaction(product: "\(HavenSuiteConfig.bundleID).suite.playerwon.yearly", expires: now.addingTimeInterval(200 * day))])
        _ = await games.refresh()
        let gamesCover = await games.covers(bundleID: HavenSuiteConfig.bundleID)
        XCTAssertFalse(gamesCover, "Player Won is the games tier")
    }

    func testRefundedTamperedAndWrongEnvironmentLifetimesAreRefused() async {
        let refunded = access(own: [transaction(revoked: now)])
        let r = await refunded.refresh(); let rc = await refunded.covers(bundleID: HavenSuiteConfig.bundleID)
        XCTAssertNil(r); XCTAssertFalse(rc)
        let sandbox = access(own: [transaction(env: "Sandbox")])
        let s = await sandbox.refresh()
        XCTAssertNil(s, "a customer's App Store build accepts production purchases only")
        let accepted = access(own: [transaction(env: "Sandbox")], envs: [.production, .sandbox])
        let a = await accepted.refresh()
        XCTAssertNotNil(a, "a TestFlight or App Review build accepts sandbox purchases")
        let tampered = String(transaction().dropLast(3)) + "AAA"
        let t = await access(own: [tampered]).refresh()
        XCTAssertNil(t)
    }

    func testAPurchaseFromAnAppOutsideTheRegistryIsRefused() async {
        let other = "com.example.NotInTheSuite"
        let a = access(own: [transaction(bundle: other, product: "\(other).suite.ultimate.lifetime")])
        let e = await a.refresh()
        XCTAssertNil(e)
    }

    func testWithoutTheRegistryTheSuiteCoversNothingButTheLifetimeStillVerifies() async {
        let a = access(own: [transaction()], catalog: SuiteCatalog())
        _ = await a.refresh()
        let covers = await a.covers(bundleID: HavenSuiteConfig.bundleID)
        XCTAssertFalse(covers, "an empty registry must be visible as a miss, never as a grant")
    }

    func testScriptureAloneIsNeverCovered() async {
        let a = access(own: [transaction()])
        _ = await a.refresh()
        let covers = await a.covers(bundleID: "com.blaineam.ScriptureAlone")
        XCTAssertFalse(covers)
    }
}

/// What the signed app has to carry for purchases to reach the other Suite apps, and what must never move.
final class HavenSuiteSharingSetupTests: XCTestCase {
    private let apple = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    private func plist(_ path: String) throws -> [String: Any] {
        let data = try Data(contentsOf: apple.appendingPathComponent(path))
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any], path)
    }

    /// The names the app will derive, from the identifier its own Info.plist carries (this test bundle has none).
    private func suite() throws -> SuiteSharing.Identifiers {
        let ios = try XCTUnwrap(SuiteSharing.Identifiers(base: try plist("HavenApp/Info.plist")[SuiteSharing.identifierInfoKey]))
        XCTAssertEqual(ios.base, "com.blainemiller.suite")
        XCTAssertEqual(SuiteSharing.Identifiers(base: try plist("HavenApp/Info.macOS.plist")[SuiteSharing.identifierInfoKey]), ios,
                       "the Mac app needs it too")
        return ios
    }

    /// Haven saves its keys without naming a group, so they live in the FIRST one. Moving it locks people out of their accounts.
    func testHavensOwnKeychainGroupStaysFirstAndTheSuiteGroupsFollow() throws {
        let suite = try suite()
        for file in ["Haven.entitlements", "Haven.Debug.entitlements", "Haven.macOS.entitlements", "Haven.macOS.Debug.entitlements"] {
            let e = try plist("HavenApp/\(file)")
            XCTAssertEqual(e["keychain-access-groups"] as? [String], [
                "$(AppIdentifierPrefix)com.blaineam.kith", "$(AppIdentifierPrefix)com.blaineam.kith.shared",
                "$(AppIdentifierPrefix)\(suite.keychainGroup)", "$(AppIdentifierPrefix)\(suite.legacyKeychainGroup)"], file)
            XCTAssertEqual(e["com.apple.developer.icloud-container-identifiers"] as? [String], [suite.cloudContainer], file)
            XCTAssertEqual(e["com.apple.developer.icloud-services"] as? [String], ["CloudKit"], file)
        }
    }

    /// The iOS app may only touch iCloud when the flag says the entitlement is there (CKContainer traps without it).
    func testTheIOSAppSaysItHasICloud() throws {
        XCTAssertEqual(try plist("HavenApp/Info.plist")[SuiteSharing.cloudInfoKey] as? Bool, true)
        let project = try String(contentsOf: apple.appendingPathComponent("project.yml"), encoding: .utf8)
        let identifier = "\(SuiteSharing.identifierInfoKey): \(try suite().base)"
        XCTAssertEqual(project.components(separatedBy: identifier).count, 3, "both app targets")
        XCTAssertTrue(project.contains("\(SuiteSharing.cloudInfoKey): true"), "xcodegen rewrites Info.plist from project.yml")
    }
}
