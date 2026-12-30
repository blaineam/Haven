import Foundation
import StoreKit
import Security
import MillerSuite

/// Haven Plus entitlement, decided ON THIS DEVICE from the App Store only (StoreKit 2). There is no Haven
/// account, server or relay involvement: the answer is cached in a this-device-only Keychain item
/// (never synced, never in a backup) and is never put in any frame, request, profile or push call.
@MainActor
final class PlusStore: ObservableObject {
    static let shared = PlusStore()

    @Published private(set) var isPlus = false
    /// Why (for the settings row): purchased vs. an install that predates Plus.
    @Published private(set) var legacy = false
    /// Miller Suite, Ultimate or the Ultimate Lifetime covers Haven (bought here or in another app of the Suite). Decided by `HavenSuite`.
    @Published private(set) var suite = false
    @Published private(set) var products: [Product] = []
    @Published var paywall: PlusReason?
    @Published private(set) var busy = false
    @Published private(set) var message: String?

    /// Thread-safe copy of `entitled` for media code that runs off the main actor (picker decode queue, export).
    /// Set only by this store; read only by composer-side gates, never by receive/decode/wire code.
    nonisolated(unsafe) private static var snapshot = false
    nonisolated static var entitledSnapshot: Bool { snapshot }

    /// Local "this install had already used it when the rule shipped" flags (this-device Keychain, never synced).
    @Published private(set) var usedCustomEmoji = false
    @Published private(set) var usedGif = false

    private var updates: Task<Void, Never>?

    #if DEBUG
    /// UI-test pin (compiled out of Release). Under `-UITestMode` StoreKit has no sandbox account, so the tier is
    /// set by `HAVEN_PLUS=free|plus|legacy|suite`; unset means `plus`, because the older screen tests assume every
    /// emoji group and palette is open. The Plus UI suite (`PlusUITests`) launches with `HAVEN_PLUS=free`.
    private static let pinned: String? = UITestMode.isOn
        ? (ProcessInfo.processInfo.environment["HAVEN_PLUS"] ?? "plus") : nil
    #endif

    private init() {
        // Local data only (never server data): did this install already author custom emoji, keep GIFs, or accept Klipy?
        usedBeforeProbe = {
            let me = FeedStore.shared.myAccountHex
            let own = CustomEmojiStore.shared.circleSets.values.contains { $0.contains { $0.author == me } }
            return (own, !MyGifsStore.shared.items.isEmpty, KlipyStore.shared.accepted)
        }
        #if DEBUG
        if let tier = Self.pinned {
            isPlus = tier == "plus"; legacy = tier == "legacy"; suite = tier == "suite"
            Self.snapshot = entitled
            return
        }
        #endif
        updates = Task { [weak self] in
            for await update in Transaction.updates {
                // A Miller Suite purchase (or renewal) made here: finish it, then re-read everything.
                if case .verified(let t) = update, SuiteProductID.parse(t.productID) != nil { await t.finish() }
                await self?.refresh()
            }
        }
        // Keychain I/O stays off the main thread (see AccountStore's watchdog notes): seed from the cache, then ask StoreKit.
        Task {
            let cached = await Task.detached { Self.readCache() }.value
            if !self.isPlus { self.isPlus = cached }
            // Same for the Suite answer: keep what was known until the App Store has been asked, so a cold start never locks out a Suite holder.
            let suiteCached = await Task.detached { Self.readFlag("haven.plus.suite") }.value
            if !self.suite { self.suite = suiteCached }
            self.usedCustomEmoji = await Task.detached { Self.readFlag("haven.plus.usedEmoji") }.value
            self.usedGif = await Task.detached { Self.readFlag("haven.plus.usedGif") }.value
            self.usedDecided = await Task.detached { Self.readFlag("haven.plus.usedDecided") }.value
            self.syncSnapshot()
            await self.refresh(); await self.loadProducts()
        }
    }

    /// The composer-side gate. Everything that asks "may I send / pick this" goes through here.
    var entitled: Bool { HavenSuiteRules.entitled(purchased: isPlus, earlierBuyer: legacy, suite: suite) }

    private func syncSnapshot() { Self.snapshot = entitled }

    /// Gates (composer side only). Each returns true when the action may go ahead; otherwise it opens the paywall.
    func allowCustomEmoji() -> Bool {
        ensureUsedDecided()
        if PlusTier.customEmojiSendAllowed(entitled: entitled, usedBefore: usedCustomEmoji) { return true }
        present(.customEmoji); return false
    }
    func allowGif() -> Bool {
        ensureUsedDecided()
        if PlusTier.gifSendAllowed(entitled: entitled, usedBefore: usedGif) { return true }
        present(.gif); return false
    }
    func allowHighQuality() -> Bool {
        if PlusTier.highQualityAllowed(entitled: entitled) { return true }
        present(.quality); return false
    }
    /// Slots left for ADDING media to a post; 0 opens the paywall (only when the person tried to add).
    func mediaSlots(current: Int, pending: Int) -> Int {
        PlusTier.mediaSlotsLeft(current: current, pending: pending, entitled: entitled)
    }

    /// Reads the local stores (custom emoji authored by this install, the GIF library, Klipy consent). Set once at launch.
    var usedBeforeProbe: (() -> (hasOwnCustomEmoji: Bool, hasGifLibrary: Bool, klipyAccepted: Bool))?
    private var usedDecided = false

    /// The first time a gate is asked (stores are loaded by then), decide from local data only whether this install had
    /// already used custom-emoji or GIF sending, and remember it. Never re-decided, so a later purchase or removal cannot change it.
    private func ensureUsedDecided() {
        guard !usedDecided, let probe = usedBeforeProbe else { return }
        usedDecided = true
        let p = probe()
        let d = PlusTier.usedBeforeDecision(hasOwnCustomEmoji: p.hasOwnCustomEmoji, hasGifLibrary: p.hasGifLibrary, klipyAccepted: p.klipyAccepted)
        usedCustomEmoji = d.customEmoji; usedGif = d.gif
        Task.detached {
            Self.writeFlag("haven.plus.usedEmoji", d.customEmoji)
            Self.writeFlag("haven.plus.usedGif", d.gif)
            Self.writeFlag("haven.plus.usedDecided", true)
        }
    }

    func present(_ reason: PlusReason) { paywall = reason }

    // Which on-screen view presents the paywall (most recently appeared wins).
    private var hosts: [UUID] = []
    var topHost: UUID? { hosts.last }
    func registerHost(_ id: UUID) { hosts.removeAll { $0 == id }; hosts.append(id); objectWillChange.send() }
    func unregisterHost(_ id: UUID) { hosts.removeAll { $0 == id }; objectWillChange.send() }

    // MARK: entitlement

    func refresh() async {
        #if DEBUG
        if Self.pinned != nil { return }
        #endif
        var found = false
        var failed = false
        for await result in Transaction.currentEntitlements {
            switch result {
            case .verified(let t):
                guard PlusProduct(rawValue: t.productID) != nil, t.revocationDate == nil else { continue }
                if let exp = t.expirationDate, exp < Date() { continue }
                found = true
            case .unverified: failed = true
            }
        }
        var grand = false
        do {
            let tx = try await AppTransaction.shared
            if case .verified(let app) = tx {
                grand = PlusTier.grandfathered(originalPurchaseDate: app.originalPurchaseDate)
            }
        } catch { failed = true }
        // A transient StoreKit failure must not take Plus away from someone who has it: keep the cache.
        if failed && !found { await refreshSuite(); return }
        isPlus = found
        legacy = grand
        syncSnapshot()
        Task.detached { Self.writeCache(found) }
        await refreshSuite()
    }

    /// Miller Suite, Ultimate and Ultimate Lifetime. On its own, since it does not depend on Haven's own Plus record, and after
    /// it, since asking iCloud can take a while. The answer survives an unreadable App Store (the verified record is kept in the
    /// shared keychain).
    private func refreshSuite() async {
        if DemoEnv.isDemo { return }
        guard let covered = await HavenSuite.shared.covers() else { return }
        if covered != suite { suite = covered }
        syncSnapshot()
        Task.detached { Self.writeFlag("haven.plus.suite", covered) }
    }

    func loadProducts() async {
        #if DEBUG
        if Self.pinned != nil { return }
        #endif
        guard let list = try? await Product.products(for: PlusProduct.allCases.map(\.rawValue)) else { return }
        let order = PlusProduct.allCases.map(\.rawValue)
        products = list.sorted { (order.firstIndex(of: $0.id) ?? 9) < (order.firstIndex(of: $1.id) ?? 9) }
    }

    @discardableResult
    func buy(_ p: Product) async -> SuiteShowcaseOutcome {
        busy = true; message = nil
        defer { busy = false }
        do {
            switch try await p.purchase() {
            case .success(let v):
                if case .verified(let t) = v { await t.finish(); await refresh(); return .bought }
                message = "The App Store could not verify that purchase."
                return .failed
            case .pending: return .pending
            case .userCancelled: return .cancelled
            @unknown default: return .cancelled
            }
        } catch {
            message = error.localizedDescription
            return .failed
        }
    }

    func restore() async {
        busy = true; message = nil
        defer { busy = false }
        #if DEBUG
        if Self.pinned != nil { if !entitled { message = "Nothing to restore on this Apple Account." }; return }
        #endif
        do { try await AppStore.sync() } catch { message = error.localizedDescription }
        await refresh()
        if !entitled { message = "Nothing to restore on this Apple Account." }
    }

    // MARK: cache (this-device-only Keychain; not synced, not migrated by a backup restore)

    nonisolated private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.blaineam.kith.plus", kSecAttrAccount as String: account]
    }
    nonisolated private static func readCache() -> Bool {
        var q = query("haven.plus.entitled"); q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return false }
        return d == Data("1".utf8)
    }
    nonisolated private static func readFlag(_ account: String) -> Bool {
        var q = query(account); q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return false }
        return d == Data("1".utf8)
    }
    nonisolated private static func writeFlag(_ account: String, _ on: Bool) {
        SecItemDelete(query(account) as CFDictionary)
        guard on || account == "haven.plus.usedDecided" else { return }
        var q = query(account)
        q[kSecValueData as String] = Data("1".utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        q[kSecAttrSynchronizable as String] = false
        SecItemAdd(q as CFDictionary, nil)
    }
    nonisolated private static func writeCache(_ on: Bool) {
        SecItemDelete(query("haven.plus.entitled") as CFDictionary)
        guard on else { return }
        var q = query("haven.plus.entitled")
        q[kSecValueData as String] = Data("1".utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        q[kSecAttrSynchronizable as String] = false
        SecItemAdd(q as CFDictionary, nil)
    }
}
