// Haven's Miller Suite check. Decided on this device from Apple-signed purchase records (StoreKit 2, verified again by MillerSuite
// against the bundled Apple root). No Haven account, server or relay is involved, nothing here is sent anywhere, and the Suite result
// is never put in a frame, request, profile or push call. It only adds a way to be entitled: Haven's own Plus is untouched.

import Foundation
import CryptoKit
import MillerSuite

/// Refuses every chain. Used when the bundled Apple root is missing, so nothing is ever trusted by accident.
private struct HavenDenyAllTrust: SuiteTrust {
    func leafKey(chain: [Data], at date: Date) throws -> P256.Signing.PublicKey { throw SuiteError.untrustedChain }
}

@MainActor
final class HavenSuite {
    static let shared = HavenSuite()

    private let access: SuiteAccess
    private var running: Task<Bool?, Never>?

    private init() {
        let trust: SuiteTrust
        if let url = Bundle.main.url(forResource: "AppleRootCA-G3", withExtension: "cer"), let der = try? Data(contentsOf: url) {
            trust = AppleChainTrust(rootCertificateDER: der)
        } else {
            trust = HavenDenyAllTrust()
        }
        let catalog: SuiteCatalog
        if let url = Bundle.main.url(forResource: "MillerSuiteRegistry", withExtension: "json"),
           let data = try? Data(contentsOf: url), let loaded = try? SuiteCatalog(registryJSON: data) {
            catalog = loaded
        } else {
            catalog = SuiteCatalog()   // private registry absent: the Suite covers nothing, Haven's own Plus still works
        }
        // The package picks the places (both shared keychain groups and iCloud), so every Suite app looks in the same ones,
        // and the environments (sandbox purchases count only in TestFlight and App Review installs, on a Mac too).
        access = HavenSuiteRules.makeAccess(trust: trust, catalog: catalog, stores: SuiteSharing.stores(),
                                            own: StoreKitSuiteSource(bundleID: HavenSuiteConfig.bundleID))
        #if DEBUG
        let problems = SuiteSharing.configurationProblems()
        if !problems.isEmpty { print("MillerSuite sharing: \(problems.joined(separator: "; "))") }
        #endif
    }

    /// Re-reads the Suite purchases and answers whether Suite, Ultimate or the Ultimate Lifetime covers Haven right now.
    /// `nil` means the answer could not be read (the keychain is locked or unreadable): keep what was known, never take Plus away.
    /// iCloud alone being out of reach is not that: the keychain keeps a copy of whatever was found there.
    /// Concurrent callers share one pass.
    func covers() async -> Bool? {
        if let running { return await running.value }
        let task = Task { [access] () -> Bool? in
            await access.refresh()
            if await access.covers(bundleID: HavenSuiteConfig.bundleID) { return true }
            let errors = await access.lastErrors
            return HavenSuiteRules.unreadable(errors) ? nil : false
        }
        running = task
        let answer = await task.value
        running = nil
        return answer
    }
}
