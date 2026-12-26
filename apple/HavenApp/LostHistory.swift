import Foundation
import Security
#if canImport(UIKit)
import UIKit
#endif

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
    private static let lossKey = "haven.lostHistory.lossAt"
    private static let hellosKey = "haven.lostHistory.oldHellos"
    private static let launchesKey = "haven.lostHistory.launches"
    private static let mergedKey = "haven.lostHistory.mergedCopies"
    private static let cursorsKey = "haven.lostHistory.cursors"
    private static let triesKey = "haven.lostHistory.mergeTries"
    private static var driver: Task<Void, Never>?

    static var isPending: Bool { UserDefaults.standard.bool(forKey: pendingKey) }

    /// Once per loss, not per launch. A hold that a build without this reload already set counts as new.
    static func begin(forLossAt at: TimeInterval) {
        guard UserDefaults.standard.double(forKey: lossKey) != at else { return }
        UserDefaults.standard.set(at, forKey: lossKey)
        begin()
    }

    /// The boot found the history missing (or stepped back to the spare): reload it once the relays are up.
    static func begin() {
        let d = UserDefaults.standard
        d.set(true, forKey: pendingKey)
        d.removeObject(forKey: coveredKey)
        d.removeObject(forKey: askedKey)
        d.removeObject(forKey: launchesKey)
        d.removeObject(forKey: cursorsKey)
        oldHellos = nil
        // The journal says which relay entries this device has taken in. The posts it speaks of are gone, so
        // believing it would answer "everything was already on this device" over an empty feed.
        RelayHistoryResync.shared.resetJournal()
        let again = SharedStore.forgetHellosAfterLoss(from: Set(ContactsStore.shared.contacts.map { $0.idHex.lowercased() }))
        d.set(Array(Set(d.stringArray(forKey: hellosKey) ?? []).union(again.map(helloMark))), forKey: hellosKey)
        HavenLog.sync("lost history: reload is due")
    }

    /// A handshake from before the loss, read a second time: it says who is in a circle, and nothing else in it
    /// is news (the name and picture may be years old, and it needs no answer).
    static func isOldHello(_ key: String) -> Bool {
        guard isPending else { return false }
        if oldHellos == nil { oldHellos = Set(UserDefaults.standard.stringArray(forKey: hellosKey) ?? []) }
        return oldHellos?.contains(helloMark(key)) ?? false
    }
    private static var oldHellos: Set<String>?
    /// The end of the key is a digest of the handshake itself.
    private static func helloMark(_ key: String) -> String { String(key.suffix(24)) }

    /// After every boot: carry on where the last launch stopped.
    static func resume() {
        guard isPending, driver == nil, !DemoEnv.isDemo else { return }
        let launches = UserDefaults.standard.integer(forKey: launchesKey) + 1
        UserDefaults.standard.set(launches, forKey: launchesKey)
        guard launches <= LostHistoryPlan.maxLaunches else {
            UserDefaults.standard.set(false, forKey: pendingKey)
            HavenLog.sync("lost history: not finished after \(LostHistoryPlan.maxLaunches) launches, stopping")
            return
        }
        driver = Task { @MainActor in
            // Per account: a copy that is not this one's may be the next one's.
            let d = UserDefaults.standard, mine = String(FeedStore.shared.myNodeHex.prefix(16)) + "|"
            let tries = d.dictionary(forKey: triesKey) as? [String: Int] ?? [:]
            let over = Set(d.stringArray(forKey: mergedKey) ?? [])
                .union(tries.filter { $0.value >= LostHistoryPlan.maxMergeTries }.keys)
            await FeedStore.shared.mergeLeftoverHistory(
                skipping: Set(over.filter { $0.hasPrefix(mine) }.map { String($0.dropFirst(mine.count)) }),
                trying: { name in
                    var t = d.dictionary(forKey: triesKey) as? [String: Int] ?? [:]
                    t[mine + name, default: 0] += 1
                    d.set(t, forKey: triesKey)
                },
                done: { d.set((d.stringArray(forKey: mergedKey) ?? []) + [mine + $0], forKey: mergedKey) })
            await drive()
            driver = nil
        }
    }

    /// Circles arrive over self-sync, a few at a time, so one pass at launch is not enough. Looks for ten
    /// minutes of the app being open, within one launch's budget of relay entries; a later launch goes on.
    private static func drive() async {
        let d = UserDefaults.standard
        var quiet = 0
        var budget = onPower ? LostHistoryPlan.entriesPerLaunchOnPower : LostHistoryPlan.entriesPerLaunch
        for _ in 0..<60 {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard isPending, !Task.isCancelled else { return }
            let store = FeedStore.shared, resync = RelayHistoryResync.shared
            guard store.engineReady, store.appIsForeground else { continue }
            // Nobody asked for this: not on a hot phone, in Low Power Mode, on a mobile or limited connection, or
            // during a call. That goes for the other devices too: what they send brings its photos and videos.
            guard !ThermalPolicy.isSeriousOrWorse, !ProcessInfo.processInfo.isLowPowerModeEnabled,
                  linkConstraint() == .normal, !LowDataMonitor.shared.onCellular, !SettingsStore.shared.dataSaverActive,
                  !CallManager.shared.callInProgress else { continue }
            askOtherDevices()
            // Another device of mine sends a finished history, in pages: far less work than reading the
            // relays' whole backlog. What it did not have is read from the relays afterwards.
            guard !LostHistoryPlan.waitForDevices(askedAt: d.double(forKey: askedKey), now: Date().timeIntervalSince1970,
                                                  receiving: HistoryHandoff.shared.status.phase == .receiving) else { continue }
            guard !resync.progress.running, resync.unavailableReason == nil else { continue }
            let keys = Dictionary(store.circles.filter { !SharedStore.historyRelayNodes($0.id).isEmpty }
                .map { ($0.id, LostHistoryPlan.coverKey($0.id, members: Int($0.memberCount))) }, uniquingKeysWith: { a, _ in a })
            let circles = Set(keys.keys)
            let coveredKeys = Set(d.stringArray(forKey: coveredKey) ?? [])
            let covered = Set(keys.filter { coveredKeys.contains($0.value) }.keys)
            switch LostHistoryPlan.nextStep(circles: circles, covered: covered, quietTicks: quiet) {
            case .finish:
                d.set(false, forKey: pendingKey)
                HavenLog.sync("lost history: every circle's relays were read (\(covered.count))")
                return
            case .wait:
                quiet += 1
                continue
            case .load:
                break
            }
            quiet = 0
            resync.start(unaskedBudget: budget, cursors: d.dictionary(forKey: cursorsKey) as? [String: String] ?? [:])
            while resync.progress.running { try? await Task.sleep(nanoseconds: 2_000_000_000) }
            // Someone cancelled it, or the account changed under it: a later launch decides again.
            guard resync.progress.phase == .done else { return }
            budget -= resync.progress.entriesFound
            // Still due: a circle no relay answered for, and one with more entries than the budget had left.
            let done = covered.union(circles.subtracting(resync.leftOver))
            d.set(Array(coveredKeys.union(done.compactMap { keys[$0] })), forKey: coveredKey)
            if budget <= 0 || done == covered { return }
        }
    }

    /// Where the next unasked pass goes on in each circle it reads in parts.
    static func remember(cursors: [String: String]) {
        guard isPending else { return }
        UserDefaults.standard.set(cursors, forKey: cursorsKey)
    }

    private static var onPower: Bool {
        #if os(iOS)
        let device = UIDevice.current
        let was = device.isBatteryMonitoringEnabled
        device.isBatteryMonitoringEnabled = true
        defer { device.isBatteryMonitoringEnabled = was }
        return device.batteryState == .charging || device.batteryState == .full
        #else
        return true
        #endif
    }

    private static func askOtherDevices() {
        let d = UserDefaults.standard
        guard d.double(forKey: askedKey) == 0, !HistoryHandoff.shared.isWaiting,
              !FeedStore.shared.myOtherDeviceHexes().isEmpty else { return }
        d.set(Date().timeIntervalSince1970, forKey: askedKey)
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
        oldHellos = nil
        SecItemDelete(query() as CFDictionary)
        [pendingKey, coveredKey, askedKey, launchesKey, lossKey, hellosKey, mergedKey, cursorsKey, triesKey].forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }
}
