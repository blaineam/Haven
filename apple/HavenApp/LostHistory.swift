import Foundation
import Security

/// Bringing back a history this device lost, without being asked.
///
/// Two ways to lose it, both seen on 2026-12-25:
///   * an older version installed over a newer one starts empty and saves over the sealed state file;
///   * the app deleted and installed again keeps the Keychain (the account and this device's key) but not one
///     relay address, so the account's posts sat on its own relay and the app had nowhere to ask.
/// In both the ordinary poll could not help: it skips what it once fetched, or has no relay to poll.
///
/// So a launch that finds the history missing (1) merges the newest sealed copy an interrupted save left on
/// this device, (2) remembers which relays the account used, and (3) runs the pass behind "Load history from
/// your relays" over every circle as it turns up, plus an ask to the account's other devices. It only ever
/// downloads and merges.
@MainActor
enum LostHistory {
    private static let pendingKey = "haven.lostHistory.pending"
    private static let coveredKey = "haven.lostHistory.coveredCircles"
    private static let askedKey = "haven.lostHistory.askedDevices"
    private static let mergedKey = "haven.lostHistory.mergedCopies"
    private static var driver: Task<Void, Never>?

    static var isPending: Bool { UserDefaults.standard.bool(forKey: pendingKey) }

    /// The boot found the history missing (or stepped back to the spare): reload it once the relays are up.
    static func begin() {
        let d = UserDefaults.standard
        d.set(true, forKey: pendingKey)
        d.removeObject(forKey: coveredKey)
        d.removeObject(forKey: askedKey)
        // The journal says which relay entries this device has taken in. The posts it speaks of are gone, so
        // believing it would answer "everything was already on this device" over an empty feed.
        RelayHistoryResync.shared.resetJournal()
        HavenLog.sync("lost history: reload is due")
    }

    /// After every boot: carry on where the last launch stopped.
    static func resume() {
        guard isPending, driver == nil, !DemoEnv.isDemo else { return }
        driver = Task { @MainActor in
            await FeedStore.shared.mergeLeftoverHistory(alreadyMerged: UserDefaults.standard.stringArray(forKey: mergedKey) ?? []) { name in
                let d = UserDefaults.standard
                d.set((d.stringArray(forKey: mergedKey) ?? []) + [name], forKey: mergedKey)
            }
            await drive()
            driver = nil
        }
    }

    /// Circles arrive over self-sync, a few at a time, so one pass at launch is not enough. Looks for ten
    /// minutes of the app being open; a later launch goes on.
    private static func drive() async {
        var quiet = 0
        for _ in 0..<60 {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard isPending else { return }
            let store = FeedStore.shared, resync = RelayHistoryResync.shared
            guard store.engineReady, store.appIsForeground else { continue }
            askOtherDevices()
            guard !resync.progress.running, resync.unavailableReason == nil else { continue }
            let circles = Set(store.circles.map(\.id).filter { !SharedStore.historyRelayNodes($0).isEmpty })
            let covered = Set(UserDefaults.standard.stringArray(forKey: coveredKey) ?? [])
            if LostHistoryPlan.nextStep(circles: circles, covered: covered, quietTicks: quiet) == .finish {
                UserDefaults.standard.set(false, forKey: pendingKey)
                HavenLog.sync("lost history: every circle's relays were read (\(covered.count))")
                return
            }
            guard !circles.subtracting(covered).isEmpty else { quiet += 1; continue }
            quiet = 0
            resync.start()
            while resync.progress.running { try? await Task.sleep(nanoseconds: 2_000_000_000) }
            // A relay that did not answer proves nothing: those circles stay due.
            if resync.progress.phase == .done, resync.progress.relayErrors == 0 {
                UserDefaults.standard.set(Array(covered.union(circles)), forKey: coveredKey)
            }
        }
    }

    private static func askOtherDevices() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: askedKey), !HistoryHandoff.shared.isWaiting,
              !FeedStore.shared.myOtherDeviceHexes().isEmpty else { return }
        d.set(true, forKey: askedKey)
        HistoryHandoff.shared.requestHistory(reason: "this device lost its history")
    }

    // MARK: The account's relays, where a reinstall can find them

    private static let service = "com.blaineam.kith"
    private static let relaysAccount = "haven.account-relays.v1"
    private static var lastRemembered: LostHistoryPlan.Relays?

    private static func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: relaysAccount, kSecUseDataProtectionKeychain as String: true,
         kSecAttrSynchronizable as String: kCFBooleanFalse!]
    }

    private static func readRelays() -> LostHistoryPlan.Relays? {
        var q = query()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(LostHistoryPlan.Relays.self, from: data)
    }

    /// Keep the relay ids (public node ids, no token, no address) beside the account's own key, which also
    /// survives the app being deleted. Written only when the list changed, and never emptied by a launch that
    /// has none yet.
    static func rememberRelays() {
        guard !DemoEnv.isDemo else { return }
        let account = AccountStore.currentNodeHex()
        let ids = RelayMailboxStore.shared.allRelays().filter { $0.count == 64 }.sorted()
        guard !account.isEmpty, !ids.isEmpty else { return }
        let now = LostHistoryPlan.Relays(account: account, relays: ids)
        guard now != lastRemembered, let data = try? JSONEncoder().encode(now) else { return }
        let attrs = [kSecValueData as String: data,
                     kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as [String: Any]
        if SecItemUpdate(query() as CFDictionary, attrs as CFDictionary) != errSecSuccess {
            guard SecItemAdd(query().merging(attrs) { $1 } as CFDictionary, nil) == errSecSuccess else { return }
        }
        lastRemembered = now
    }

    /// First launch after a reinstall: the same account, no relay. True when there was one to go back to.
    static func restoreRelays() -> Bool {
        guard let kept = readRelays(),
              let ids = LostHistoryPlan.relaysToRestore(kept, account: AccountStore.currentNodeHex(),
                                                        known: RelayMailboxStore.shared.allRelays()) else { return false }
        RelayMailboxStore.shared.adoptBootstrapRelays(ids)
        HavenLog.relay("lost history: back on \(ids.count) relay(s) this account used before")
        return true
    }

    /// Factory reset: nothing about the account may stay behind.
    static func forget() {
        driver?.cancel(); driver = nil
        lastRemembered = nil
        SecItemDelete(query() as CFDictionary)
        [pendingKey, coveredKey, askedKey, mergedKey].forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }
}
