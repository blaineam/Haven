import Foundation
import Security

/// Where the suite keeps the shared entitlement, and the one way to build the stores for it. Apps do not pick keychain
/// groups, service names or containers themselves: two apps that pick differently never see each other's purchases.
/// Entitlements each app needs are listed in `ADOPTING-SHARING.md`.
public enum SuiteSharing {
    /// Keychain group, without the team prefix.
    public static let keychainGroup = "com.blainemiller.suite"
    public static let keychainService = "com.blainemiller.suite.entitlement"
    /// The group and service some apps shipped with first. Still read (earlier buyers) and still written
    /// (copies of those apps that have not updated yet only look here).
    public static let legacyKeychainGroup = "com.blainemiller.suite.entitlement"
    public static let legacyKeychainService = "suite"
    public static let cloudContainer = "iCloud.com.blainemiller.suite"
    /// Info.plist key, set to YES together with the iCloud entitlement. iOS, tvOS, watchOS and visionOS have no public way to
    /// read an entitlement, and `CKContainer` traps without it. Macs read the signed binary instead and ignore this.
    public static let cloudInfoKey = "MillerSuiteCloudKit"

    /// The standard set: the shared keychain item, the earlier one, and the iCloud copy. One this build cannot use
    /// (missing entitlement or Info.plist flag) is replaced by a stand-in that never traps and reports why in
    /// `SuiteAccess.lastErrors`. iCloud is simply left out on simulators.
    /// `cloud: false` is for a quick offline check, or for tests and capture runs that must not reach iCloud.
    public static func stores(cloud: Bool = true) -> [any SuiteEntitlementStore] { stores(for: currentPlan(cloud: cloud)) }

    static func stores(for plan: Plan) -> [any SuiteEntitlementStore] {
        var stores: [any SuiteEntitlementStore] = plan.keychains.map {
            KeychainEntitlementStore(accessGroup: $0.accessGroup, service: $0.service, dataProtection: true, name: $0.name)
        }
        #if canImport(CloudKit)
        if plan.cloud { stores.append(CloudKitEntitlementStore(containerID: cloudContainer)) }
        #endif
        stores += plan.missing.map { UnavailableEntitlementStore(name: $0.store, reason: $0.reason) }
        return stores
    }

    /// What is missing from this build for sharing to work, in words. Empty when everything that can be checked is in place
    /// (on a simulator the iCloud setup is not checked). Log it, or assert on it in debug builds.
    public static func configurationProblems() -> [String] {
        let plan = currentPlan(cloud: true)
        // Where the entitlements cannot be read, the keychain itself says whether this build may use a group.
        let refused = plan.keychains.filter { keychain in
            let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychain.service,
                                        kSecAttrAccessGroup as String: keychain.accessGroup,
                                        kSecUseDataProtectionKeychain as String: true]
            return SecItemCopyMatching(query as CFDictionary, nil) == errSecMissingEntitlement
        }
        return plan.problems + refused.map { "keychain-access-groups does not allow \($0.accessGroup)" }
    }

    // MARK: - The decision, separate from the system so it can be tested

    struct Keychain: Equatable { var name: String; var accessGroup: String; var service: String }
    struct Missing: Equatable { var store: String; var reason: String }
    struct Plan: Equatable {
        var keychains: [Keychain] = []
        var cloud = false
        var missing: [Missing] = []
        var problems: [String] { missing.map(\.reason) }
    }

    /// `declaredCloud` is the Info.plist flag, or nil where the entitlements themselves are the answer (macOS).
    static func plan(entitlement: (String) -> EntitlementValue, teamPrefix: () -> String?, declaredCloud: Bool?,
                     cloudRequested: Bool, isSimulator: Bool) -> Plan {
        var plan = Plan()
        func read(_ key: String) -> EntitlementValue { isSimulator ? .unreadable : entitlement(key) }
        let groups = read("keychain-access-groups")
        var probed: String??
        func team() -> String? {
            if probed == nil { probed = .some(teamPrefix()) }
            return probed ?? nil
        }
        for (name, suffix, service) in [("keychain", keychainGroup, keychainService),
                                        ("keychain-legacy", legacyKeychainGroup, legacyKeychainService)] {
            // The signed group carries the team prefix, so the app never has to know its team id.
            if case .strings(let signed) = groups {
                if let group = signed.first(where: { $0.hasSuffix("." + suffix) }) {
                    plan.keychains.append(Keychain(name: name, accessGroup: group, service: service))
                } else {
                    plan.missing.append(Missing(store: name, reason: "keychain-access-groups is missing $(AppIdentifierPrefix)\(suffix)"))
                }
            } else if let team = team() {
                plan.keychains.append(Keychain(name: name, accessGroup: "\(team).\(suffix)", service: service))
            } else {
                plan.missing.append(Missing(store: name, reason: "no team prefix for the keychain group \(suffix) (unsigned build?)"))
            }
        }
        guard cloudRequested, !isSimulator else { return plan }
        // Fails closed: CKContainer traps in a build that lacks the entitlement.
        if let declaredCloud {
            plan.cloud = declaredCloud
            if !declaredCloud {
                plan.missing.append(Missing(store: "cloudkit", reason: "Info.plist \(cloudInfoKey) is not YES, so iCloud is off"))
            }
        } else {
            let containers = read("com.apple.developer.icloud-container-identifiers")
            let services = read("com.apple.developer.icloud-services")
            plan.cloud = containers.contains { $0 == cloudContainer } && services.contains { $0 == "*" || $0.hasPrefix("CloudKit") }
            if !plan.cloud {
                plan.missing.append(Missing(store: "cloudkit",
                                            reason: "iCloud (CloudKit) entitlement for \(cloudContainer) is missing or unreadable"))
            }
        }
        return plan
    }

    static func flag(_ value: Any?) -> Bool {
        if let bool = value as? Bool { return bool }
        return ["yes", "true", "1"].contains((value as? String)?.lowercased() ?? "")
    }

    private static func currentPlan(cloud: Bool) -> Plan {
        #if os(macOS)
        let declared: Bool? = nil
        #else
        let declared: Bool? = flag(Bundle.main.object(forInfoDictionaryKey: cloudInfoKey))
        #endif
        return plan(entitlement: EntitlementValue.ofThisProcess, teamPrefix: probeTeamPrefix, declaredCloud: declared,
                    cloudRequested: cloud, isSimulator: EntitlementValue.isSimulator)
    }

    /// The team prefix, read off a throwaway item of the app's own. Only used where the entitlements cannot be read.
    private static func probeTeamPrefix() -> String? {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: "MillerSuitePrefixProbe", kSecAttrAccount as String: "probe",
                                   kSecUseDataProtectionKeychain as String: true]
        var query = base; query[kSecReturnAttributes as String] = true
        var out: CFTypeRef?
        var status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound {
            var add = base
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            add[kSecReturnAttributes as String] = true
            status = SecItemAdd(add as CFDictionary, &out)
        }
        guard status == errSecSuccess, let attributes = out as? [String: Any],
              let group = attributes[kSecAttrAccessGroup as String] as? String,
              let team = group.split(separator: ".").first, team.count == 10 else { return nil }
        return String(team)
    }
}

/// One entitlement of the running binary.
enum EntitlementValue: Equatable {
    /// The system would not say (simulator, or the lookup is not available).
    case unreadable
    case absent
    case strings([String])

    func contains(where match: (String) -> Bool) -> Bool {
        if case .strings(let values) = self { return values.contains(where: match) }
        return false
    }

    static var isSimulator: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }

    /// Only macOS has a public API for this.
    static func ofThisProcess(_ key: String) -> EntitlementValue {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return .unreadable }
        guard let value = SecTaskCopyValueForEntitlement(task, key as CFString, nil) else { return .absent }
        if let list = value as? [String] { return .strings(list) }
        if let one = value as? String { return .strings([one]) }
        return .absent
        #else
        return .unreadable
        #endif
    }
}

/// Stands in for a store this build cannot use, so that a refresh says why instead of quietly finding no plan.
struct UnavailableEntitlementStore: SuiteEntitlementStore {
    let name: String
    let reason: String
    func load() async throws -> SuiteEntitlement? { throw SuiteError.store(reason) }
    func save(_ entitlement: SuiteEntitlement) async throws {}
    func clear() async throws {}
}

#if canImport(StoreKit)
extension SuiteAccess {
    /// What every app should use: the standard stores, this app's own suite subscriptions, and the environments this
    /// install really is (a TestFlight or App Review install counts sandbox purchases, on a Mac too).
    /// `bundleID` is this app's; it is accepted as a seller even if the bundled registry has not caught up.
    public static func standard(bundleID: String, catalog: SuiteCatalog, trust: SuiteTrust, cloud: Bool = true) -> SuiteAccess {
        SuiteAccess(verifier: .forThisBuild(trust: trust, allowedBundleIDs: catalog.sellingBundleIDs.union([bundleID])),
                    stores: SuiteSharing.stores(cloud: cloud), own: StoreKitSuiteSource(bundleID: bundleID), catalog: catalog)
    }
}
#endif
