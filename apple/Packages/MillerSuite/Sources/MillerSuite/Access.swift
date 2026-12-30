import Foundation

/// What each app implements so the Suite can plug into its own unlock. Apps keep their existing stores.
public protocol SuiteAppEntitlement: Sendable {
    var appID: String { get }
    /// The app's own one-time unlock(s); informational, for paywall copy.
    var ownProductIDs: [String] { get }
    func hasOwnEntitlement() async -> Bool
}

/// The app's own StoreKit purchases of suite products, as raw JWS.
public protocol SuiteOwnSource: Sendable {
    func currentTransactions() async -> [SuiteJWSPair]
    /// Signed transactions of this app's one-time suite purchases that Apple has since refunded or revoked.
    func revokedTransactions() async -> [String]
}

extension SuiteOwnSource {
    public func revokedTransactions() async -> [String] { [] }
}

public struct SuiteJWSPair: Equatable, Sendable {
    public var transaction: String, renewal: String?
    public init(transaction: String, renewal: String?) { self.transaction = transaction; self.renewal = renewal }
}

/// Collects, verifies, merges and shares the entitlement.
public actor SuiteAccess {
    private var verifier: SuiteVerifier
    /// Asks Apple what kind of install this is; replaced in tests.
    private var install: @Sendable () async -> SuiteEnvironment? = { await SuiteEnvironment.ofThisInstall() }
    private let stores: [SuiteEntitlementStore]
    private let own: SuiteOwnSource?
    private let catalog: SuiteCatalog
    private let clock: @Sendable () -> Date
    public private(set) var current: SuiteEntitlement?
    /// The best real purchase, when `current` is a test one (TestFlight and debug builds accept both).
    private var production: SuiteEntitlement?
    public private(set) var lastErrors: [String] = []

    public init(verifier: SuiteVerifier, stores: [SuiteEntitlementStore], own: SuiteOwnSource? = nil,
                catalog: SuiteCatalog, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.verifier = verifier; self.stores = stores; self.own = own; self.catalog = catalog; self.clock = clock
    }

    func setInstallLookup(_ lookup: @escaping @Sendable () async -> SuiteEnvironment?) { install = lookup }

    /// Re-reads every source, drops what fails verification, keeps the best, and writes it back to stores that are behind.
    @discardableResult
    public func refresh() async -> SuiteEntitlement? {
        // An unreadable answer is asked again next time; a sandbox install stays one.
        if verifier.followsInstall, !verifier.acceptedEnvironments.contains(.sandbox), await install() == .sandbox {
            verifier.acceptedEnvironments.insert(.sandbox)
        }
        let verifier = self.verifier
        let now = clock()
        var errors: [String] = []
        var best: SuiteEntitlement?
        var real: SuiteEntitlement?

        // Refunds first: they decide which copies still count.
        var revoked: [String: Date] = [:]
        var proofs: [String] = []
        var known: [[String]?] = []
        func learn(_ transaction: String) {
            guard !proofs.contains(transaction), let r = verifier.revocation(transaction, at: now) else { return }
            proofs.append(transaction)
            revoked[r.original] = max(r.date, revoked[r.original] ?? r.date)
        }
        for transaction in await own?.revokedTransactions() ?? [] { learn(transaction) }
        for store in stores {
            do {
                let kept = try await store.loadRevocations()
                kept.forEach(learn)
                known.append(kept)
            } catch { errors.append("\(store.name): \(error)"); known.append(nil) }
        }

        /// `loaded` false means the store could not be read. `held` verified here; `stored` is whatever it holds, and
        /// `unknownSeller` marks an Apple-signed one this app's registry cannot accept.
        struct Read {
            var store: SuiteEntitlementStore
            var loaded = false
            var held: SuiteEntitlement?
            var stored: SuiteEntitlement?
            var unknownSeller = false
        }
        var reads: [Read] = []

        func consider(_ tx: String, _ renewal: String?) throws -> SuiteEntitlement {
            let e = try verifier.verify(transactionJWS: tx, renewalJWS: renewal, at: now)
            if verifier.isStale(e, revoked: revoked) { throw SuiteError.revoked }
            if best == nil || e.isBetter(than: best!) { best = e }
            if e.environment == .production, real == nil || e.isBetter(than: real!) { real = e }
            return e
        }

        for pair in await own?.currentTransactions() ?? [] {
            do { _ = try consider(pair.transaction, pair.renewal) } catch { errors.append("verify: \(error)") }
        }
        for (index, store) in stores.enumerated() {
            if let kept = known[index], !proofs.allSatisfy(kept.contains) {
                do { try await store.saveRevocations(proofs) } catch { errors.append("\(store.name) save: \(error)") }
            }
            var read = Read(store: store)
            do {
                let stored = try await store.load()
                read.loaded = true
                if let stored, verifier.isStale(stored, revoked: revoked) {
                    errors.append("verify: \(SuiteError.revoked)")
                    do { try await store.clear() } catch { errors.append("\(store.name) save: \(error)") }
                } else if let stored {
                    read.stored = stored
                    do { read.held = try consider(stored.transactionJWS, stored.renewalJWS) }
                    catch {
                        errors.append("verify: \(error)")
                        if case SuiteError.wrongBundle = error { read.unknownSeller = true }
                    }
                }
            } catch { errors.append("\(store.name): \(error)") }
            reads.append(read)
        }
        // A real purchase is what gets passed on, even beside a longer test one.
        if let share = real ?? best {
            for read in reads {
                if share.environment != .production {
                    // A test purchase never replaces a real record, nor one that could not be read.
                    guard read.loaded, read.stored?.environment != .production else { continue }
                }
                if let held = read.held, !share.isBetter(than: held),
                   !(share.environment == .production && held.environment != .production) { continue }
                // An app with an older registry must not replace a better purchase with a lesser one.
                if read.unknownSeller, let other = read.stored, other.isActive(at: now), other.isBetter(than: share),
                   other.environment == share.environment { continue }
                do { try await read.store.save(share) } catch { errors.append("\(read.store.name) save: \(error)") }
            }
        }
        production = real
        current = best
        lastErrors = errors
        return best
    }

    /// Whether the suite entitlement covers the app with this bundle id right now.
    public func covers(bundleID: String) -> Bool {
        guard let family = catalog.family(of: bundleID) else { return false }
        return [current, production].contains { $0?.covers(family: family, at: clock()) == true }
    }

    /// Whether the current entitlement carries a benefit (e.g. Neon Club in Parlor).
    public func grants(_ benefit: SuiteBenefit) -> Bool {
        [current, production].contains {
            guard let entitlement = $0, entitlement.isActive(at: clock()) else { return false }
            return benefit.isGranted(by: entitlement.tier)
        }
    }

    // Deliberately no join/guest API: multiplayer checks happen only when the STARTER creates a game
    // (`isUnlocked`/`grants`); invited players always join free and never call into the suite.

    /// The one call apps make: their own unlock OR the suite.
    public func isUnlocked(for app: SuiteAppEntitlement) async -> Bool {
        if SuiteCatalog.isForeverFree(app.appID) { return true } // never gated at all
        if covers(bundleID: app.appID) { return true }
        return await app.hasOwnEntitlement()
    }

    /// Paywall hint: the stored entitlement is near its end and not renewed in this app.
    public func shouldSuggestRefresh() -> Bool { current?.needsRefreshHint(at: clock()) ?? false }
}
