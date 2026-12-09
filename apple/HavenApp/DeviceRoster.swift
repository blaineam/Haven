import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// This device's OWN keypair — distinct from the account master seed, never synced, never leaves the
/// device. Multi-device (D16): a linked device acts under this key plus an account-signed credential,
/// so the account can authorize it and revoke it individually.
///
/// **As of 1.0.7 (seed-drop) this key is the device's operative identity, not an additive extra.** A
/// device enrolled through the **seedless** flow gets a credential for THIS key and never receives the
/// master seed; the engine authors and signs under it, and peers verify the device→account credential
/// chain. Revoking such a device is a cryptographic cut — it is excluded from the circle's next epoch
/// *and* re-keyed out of the account-state self-sync stream, and it cannot forge a higher-version
/// roster to re-add itself, because roster authority is the account key it does not hold. See
/// `DeviceRosterManager.revoke`.
///
/// ⚠️ Two things to keep straight before relying on that. Activation is **per circle and gated in
/// core**, not decided here: until every member's devices affirmatively advertise capability, sealing
/// stays on the legacy dual-seal path and revocation is only as strong as it was before
/// (`docs/SWITCH-FLIP-1.0.7.md`; the switch itself is re-applied every launch in `FeedStore.postBootPass`,
/// primary devices only — a seedless device holds no bare account key to retire). And the
/// **primary** device still holds the master seed, so compromising *it* is a full account compromise
/// that revoking another device cannot undo — the remedy there is rolling a new identity.
enum DeviceKeyStore {
    private static let service = "com.blaineam.kith"
    private static let accountKey = "haven.device-key-seed"

    /// The identity handed out this process. Cached so repeated calls return the SAME device key
    /// (callers derive `deviceNodeHex()` from it and compare it against the signed roster).
    private static var cached: Account?
    /// True when the keychain was unreadable and we handed out a throwaway: the real seed was NOT
    /// touched. Retried on the next call, so it settles onto the real key once the device unlocks.
    private(set) static var usingTemporaryIdentity = false

    /// This device's stable device Account — created once (32-byte seed in the data-protection keychain,
    /// device-local, never iCloud-synced).
    static func deviceAccount() -> Account {
        if let acct = cached, !usingTemporaryIdentity { return acct }   // settled on the real key
        switch loadSeedStatus() {
        case .found(let seed):
            guard let acct = try? Account.fromSeed(seed: seed) else {
                // Seed present but un-deriveable — NEVER overwrite it (mirrors AccountStore:35-38).
                return temporaryIdentity()
            }
            cached = acct; usingTemporaryIdentity = false
            return acct
        case .notFound:
            // Genuinely no seed → first run on this device. The ONLY case allowed to write.
            // A backup restored onto a NEW phone carries the old phone's UserDefaults mirror below;
            // reusing it would put two phones on one device id. Drop it so this device mints its own.
            if RestoreDetector.wasRestoredToNewDevice {
                UserDefaults.standard.removeObject(forKey: udSeedKey)
                DeviceKeyMirror.delete()
            }
            // Prefer a stable UserDefaults seed when keychain cannot persist (unsigned sim / matrix QA)
            // so HTTP mailbox auth does not remint a new device id every launch.
            if let stable = loadOrMintUserDefaultsSeed(), let acct = try? Account.fromSeed(seed: stable) {
                // Best-effort: also write keychain so a later signed install upgrades. (The mirror
                // stays: a locked background launch dials under it with a stable device id.)
                saveSeed(stable)
                cached = acct; usingTemporaryIdentity = false
                return acct
            }
            let fresh = Account.generate()
            saveSeed(fresh.secretSeed())
            cached = fresh; usingTemporaryIdentity = false
            return fresh
        case .lockedOrError:
            return temporaryIdentity()
        }
    }

    /// Stable device seed when the data-protection keychain is unavailable (unsigned Simulator builds
    /// under matrix QA). Without this, every cold start mints a new device id → HTTP relay REFUSED
    /// until a (then-stale) roster lands, and reverse-path delivery dies.
    private static let udSeedKey = "haven.deviceKeySeed.v1"
    private static func loadOrMintUserDefaultsSeed() -> Data? {
        if let existing = DeviceKeyMirror.adopt(defaults: .standard, legacyKey: udSeedKey) { return existing }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &bytes) == errSecSuccess else { return nil }
        let seed = Data(bytes)
        // A file that cannot be written (read-only container) still leaves the process a stable key
        // for this launch; it never goes back into the backed-up plist.
        _ = DeviceKeyMirror.write(seed)
        return seed
    }

    /// A throwaway used only while the real seed is unreadable. Never saved, and cached so this
    /// process keeps one stable id instead of minting a fresh key on every call.
    /// Falls back to UserDefaults stable seed so locked-keychain + unsigned sim still dials with a
    /// stable device id (matrix QA / Simulator entitlement gaps).
    private static func temporaryIdentity() -> Account {
        if let acct = cached, usingTemporaryIdentity { return acct }
        if let stable = loadOrMintUserDefaultsSeed(), let acct = try? Account.fromSeed(seed: stable) {
            cached = acct; usingTemporaryIdentity = true
            return acct
        }
        let temp = Account.generate()
        cached = temp; usingTemporaryIdentity = true
        return temp
    }
    static func deviceNodeHex() -> String { deviceAccount().nodeIdHex() }
    static func deviceBundle() -> Data { deviceAccount().publicBundle() }

    /// A friendly label for this device (shown in "Authorized devices").
    static var deviceName: String {
        #if os(macOS)
        return Host.current().localizedName ?? "Mac"
        #else
        return UIDevice.current.name
        #endif
    }

    private static func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: accountKey, kSecUseDataProtectionKeychain as String: true]
    }
    /// The load result must distinguish three cases so we never wipe a live device key:
    ///   • `.found`         — seed is present and readable now.
    ///   • `.notFound`      — genuinely no seed (first run) → the only case allowed to generate.
    ///   • `.lockedOrError` — unreadable RIGHT NOW (locked / errSecInteractionNotAllowed). A real
    ///                        seed almost certainly exists; regenerating would destroy it.
    private enum SeedStatus { case found(Data), notFound, lockedOrError }

    /// A nil read is NOT absence. The item is `AfterFirstUnlockThisDeviceOnly` (`saveSeed`), so a
    /// read before first unlock returns `errSecInteractionNotAllowed` — indistinguishable from
    /// "new device" if the OSStatus is dropped. Only `errSecItemNotFound` means absent.
    private static func loadSeedStatus() -> SeedStatus {
        var q = query(); q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            // Success with no/again-unreadable data: present, not absent.
            guard let data = item as? Data, data.count == 32 else { return .lockedOrError }
            return .found(data)
        case errSecItemNotFound:
            return .notFound
        default:
            return .lockedOrError
        }
    }
    private static func saveSeed(_ seed: Data) {
        SecItemDelete(query() as CFDictionary)
        var add = query()
        add[kSecValueData as String] = seed
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}

/// This device's account-signed credential (proof it's authorized), stored once enrollment grants it.
/// Its presence means "this device has been authorized with its own key"; the seed-drop that finalizes
/// revocation is a separate, guarded transition.
enum DeviceCredentialStore {
    private static let key = "haven.device-credential.v1"
    static func save(_ cred: Data) { UserDefaults.standard.set(cred, forKey: key) }
    static func load() -> Data? { UserDefaults.standard.data(forKey: key) }
    static var isAuthorized: Bool { load() != nil }
    static func clear() { UserDefaults.standard.removeObject(forKey: key) }
}

/// One device in the account's roster (for the Authorized-Devices UI).
struct RosterDevice: Identifiable, Equatable {
    let nodeHex: String
    let name: String
    let isThisDevice: Bool
    let isPrimary: Bool          // the account key itself (the device that holds the master seed)
    var id: String { nodeHex }
}

/// Maintains the account's signed device roster on the **primary** (the device holding the master seed).
/// The roster = the account key as "device #0" (so the seed-holding device keeps receiving) plus each
/// linked device's own key. Issuing/revoking re-signs a versioned DeviceList + per-device credentials
/// and pushes them to the engine (`setMyDeviceRoster`); the engine + contacts pick it up via sync.
@MainActor
final class DeviceRosterManager: ObservableObject {
    static let shared = DeviceRosterManager()

    @Published private(set) var devices: [RosterDevice] = []

    private struct Entry { var bundle: Data; var name: String; var isPrimary: Bool }
    private var entries: [String: Entry] = [:]   // nodeHex → entry (active devices)
    private var revoked: Set<String> = []
    private var version: UInt64 = 0
    private var primaryHex = ""

    private let store = UserDefaults.standard
    private let key = "haven.deviceRoster.v2"

    private init() { load(); rebuild() }

    var isEnabled: Bool { version > 0 }

    /// Turn multi-device on: register the account key as the primary "device #0". Idempotent.
    @discardableResult
    func enable(engine: Engine?, accountSeed: Data, accountBundle: Data, accountHex: String) async -> Bool {
        primaryHex = accountHex
        if entries[accountHex] == nil {
            entries[accountHex] = Entry(bundle: accountBundle, name: "Primary (this account's master key)", isPrimary: true)
        }
        return await resign(engine: engine, accountSeed: accountSeed)
    }

    /// Authorize a newly-linked device. Returns that device's credential (to hand back via QR-C), or nil.
    func addLinkedDevice(bundle: Data, nodeHex: String, name: String,
                         engine: Engine?, accountSeed: Data) async -> Data? {
        revoked.remove(nodeHex)
        entries[nodeHex] = Entry(bundle: bundle, name: name, isPrimary: false)
        guard await resign(engine: engine, accountSeed: accountSeed) else { return nil }
        let now = UInt64(Date().timeIntervalSince1970)
        return try? issueDeviceCredential(accountSeed: accountSeed, deviceBundle: bundle, name: name, createdAt: now)
    }

    /// Revoke a device: drop it from the active set, bump the version, re-sign. It stops being a
    /// recipient of any circle's future key commits under its DEVICE key.
    ///
    /// ⚠️ This is **not** cryptographic revocation against an attacker, and must not be described as
    /// such. Linking copies the master seed, so every linked device also holds the account key — and
    /// circle key commits always seal to the account key as well (`recipients_with_devices`). Someone
    /// who extracted the seed therefore keeps decrypting after this call, and can re-sign a
    /// higher-version roster that re-adds them (the roster's authority IS the account key, so no rule
    /// here can bind them). What this DOES defeat: a device you no longer control whose keychain is
    /// intact — a lost or stolen phone, the ordinary case. For a device you believe was compromised,
    /// the only real remedy today is a new identity. See [`revocationCaveat`].
    /// The name this account signed for one of its active devices (nil when it is not one).
    func name(of nodeHex: String) -> String? { entries[nodeHex]?.name }

    @discardableResult
    func revoke(_ nodeHex: String, engine: Engine?, accountSeed: Data) async -> Bool {
        guard nodeHex != primaryHex else { return false }   // never revoke the master key
        entries[nodeHex] = nil
        revoked.insert(nodeHex)
        return await resign(engine: engine, accountSeed: accountSeed)
    }

    /// Step DOWN as primary: forget this device's roster entirely so it stops asserting the master key.
    /// Needed because both devices share the seed, so the WRONG one (e.g. the Mac) can claim primary and
    /// get stuck. After this the device shows the link button again and can be linked to the real primary
    /// (whose higher-version roster then supersedes anything this device published). Reversible.
    func stepDown() {
        version = 0; primaryHex = ""; entries = [:]; revoked = []
        DeviceCredentialStore.clear()   // also drop any stale linked-device credential → clean re-link
        rebuild(); save()
    }

    /// Re-issue every active device's credential + a fresh signed DeviceList and push to the engine
    /// (on its actor — the roster install re-verifies every credential).
    @discardableResult
    private func resign(engine: Engine?, accountSeed: Data) async -> Bool {
        version &+= 1
        let now = UInt64(Date().timeIntervalSince1970)
        var creds: [Data] = []
        var activeIds: [Data] = []
        for (hex, e) in entries where !revoked.contains(hex) {
            guard let id = Self.hexToData(hex) else { continue }
            activeIds.append(id)
            if let c = try? issueDeviceCredential(accountSeed: accountSeed, deviceBundle: e.bundle, name: e.name, createdAt: now) {
                creds.append(c)
            }
        }
        let revokedIds = revoked.compactMap { Self.hexToData($0) }
        guard let list = try? signDeviceList(accountSeed: accountSeed, version: version, updatedAt: now,
                                             devices: activeIds, revoked: revokedIds) else { return false }
        let ok = await engine?.run { $0.setMyDeviceRoster(list: list, credentials: creds) } ?? false
        rebuild(); save()
        return ok
    }

    /// Public bundles of every still-authorized DEVICE (never the primary/account leaf — Switch-Flip §6
    /// grants target device keys), optionally excluding one node hex. Used to re-grant a rotated
    /// self-sync key to survivors after a revocation.
    func authorizedDeviceBundles(excluding excludeHex: String? = nil) -> [Data] {
        entries.compactMap { (hex, e) in
            if e.isPrimary || revoked.contains(hex) || hex == excludeHex { return nil }
            return e.bundle
        }
    }

    private func rebuild() {
        let me = DeviceKeyStore.deviceNodeHex()
        devices = entries.map { (hex, e) in
            RosterDevice(nodeHex: hex, name: e.name,
                         isThisDevice: hex == me || (e.isPrimary && AccountStore.currentNodeHex() == hex),
                         isPrimary: e.isPrimary)
        }.sorted { ($0.isPrimary ? 0 : 1, $0.name) < ($1.isPrimary ? 0 : 1, $1.name) }
    }

    static func hexToData(_ hex: String) -> Data? {
        var d = Data(); var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
            d.append(b); i = j
        }
        return d.count == 32 ? d : nil
    }

    // MARK: persistence
    private struct Saved: Codable {
        var version: UInt64; var primaryHex: String
        var entries: [String: EntryCodable]; var revoked: [String]
        struct EntryCodable: Codable { var bundle: Data; var name: String; var isPrimary: Bool }
    }
    private func save() {
        let s = Saved(version: version, primaryHex: primaryHex,
                      entries: entries.mapValues { .init(bundle: $0.bundle, name: $0.name, isPrimary: $0.isPrimary) },
                      revoked: Array(revoked))
        if let d = try? JSONEncoder().encode(s) { store.set(d, forKey: key) }
    }
    private func load() {
        guard let d = store.data(forKey: key), let s = try? JSONDecoder().decode(Saved.self, from: d) else { return }
        version = s.version; primaryHex = s.primaryHex; revoked = Set(s.revoked)
        entries = s.entries.mapValues { Entry(bundle: $0.bundle, name: $0.name, isPrimary: $0.isPrimary) }
    }
}

/// Manage which devices can act for this account, and revoke any of them. The primary (master-key)
/// device turns on management; another device asks (over the local mesh) to be authorized with its own
/// key. Revoke cuts a device off from everything posted afterward.
struct AuthorizedDevicesView: View {
    /// Passed in so this screen can show a link code for a NEW device to scan/paste. Optional only so
    /// older call sites still compile; always pass it where you can.
    var accountStore: AccountStore? = nil
    @ObservedObject private var roster = DeviceRosterManager.shared
    @ObservedObject private var store = FeedStore.shared
    @State private var revokeTarget: RosterDevice?
    @State private var confirmStepDown = false

    private var thisDeviceAuthorized: Bool { DeviceCredentialStore.isAuthorized }
    private var hasSeed: Bool { AccountStore.storedSeed() != nil }

    /// The truth about what revoking buys you, stated where the user decides. Seed-drop enrollment
    /// means a linked device never receives the master key, so revoking really does cut it off — the
    /// honest remainder is that it keeps whatever it already downloaded. Kept in one place so the
    /// dialog and the footer can't drift.
    static let revocationCaveat =
        "Revoking cuts a device off from everything shared afterward — it never received your master "
        + "key, so it can’t let itself back in. It keeps only what it already downloaded."

    /// This device's role, shown at the top so a linked Mac clearly reads as "linked", not "primary".
    private var role: (icon: String, title: String, subtitle: String) {
        if roster.isEnabled {
            return ("key.fill", "This is your primary device",
                    "It holds your master key and authorizes or revokes your other devices.")
        } else if thisDeviceAuthorized {
            return ("checkmark.seal.fill", "This is a linked device",
                    "It acts under its own key — never your master key — and your primary device can revoke it.")
        } else {
            return ("laptopcomputer", "This device isn’t linked yet",
                    "Make it your primary, or link it to the device that already is.")
        }
    }

    @ObservedObject private var handoff = HistoryHandoff.shared

    /// Pull the whole backlog from my other devices through the relay (HistoryHandoff), with its progress.
    @ViewBuilder private var historySection: some View {
        Section {
            if handoff.status.phase != .idle {
                HistoryHandoffProgress(status: handoff.status, onDismiss: { handoff.dismissReceived() },
                                       onRetry: { handoff.retryRequest() },
                                       onCancel: { handoff.cancelTransfer() })
                    .padding(.vertical, 4)
            }
            if handoff.status.phase != .waitingForSource && handoff.status.phase != .receiving {
                Button {
                    HistoryHandoff.shared.requestHistory(reason: "asked from Settings")
                } label: {
                    Label("Get full history from my other devices", systemImage: "clock.arrow.2.circlepath")
                }
            }
        } header: { Text("History") }
        footer: {
            Text("Your other devices upload your posts, messages and circles to your relay the next time they wake — they don't need to stay open — and this device downloads them in the background.")
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    var body: some View {
        ZStack {
            HavenBackground()
            Form {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: role.icon).font(.title3).foregroundStyle(HavenTheme.pink)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(role.title).font(.subheadline.weight(.semibold))
                            Text(role.subtitle).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                // Show a link code for a NEW device to scan/paste — this was missing, so there was no way
                // to actually link from here. Any device holding the account can present it.
                if hasSeed {
                    Section {
                        // Seed-drop S4: the seedless credential-grant link (the new device never gets the
                        // master seed — cryptographically revocable).
                        NavigationLink { EnrollDeviceView() } label: {
                            Label("Link a device…", systemImage: "qrcode")
                        }
                    } footer: { Text("Your new device scans this and gets its own revocable key — never your master key.")
                        .fixedSize(horizontal: false, vertical: true) }

                    // Setting up Haven somewhere else is two different jobs and people pick the wrong
                    // one: ADDING a device keeps both, MOVING an account retires this one. Say which is
                    // which here, in the same words the new device's welcome screen uses, so the two
                    // screens can be followed together.
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Keeping this device too?").font(.subheadline.weight(.semibold))
                                    Text("Use “Link a device…” above, then “Add this as another of my devices” there — both stay in sync.")
                                        .font(.caption).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            } icon: { Image(systemName: "laptopcomputer.and.iphone").foregroundStyle(HavenTheme.pink) }
                            Divider()
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Replacing this device?").font(.subheadline.weight(.semibold))
                                    Text("Use Advanced ▸ Transfer my identity — your identity moves instead of being copied.")
                                        .font(.caption).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            } icon: { Image(systemName: "arrow.right.circle").foregroundStyle(HavenTheme.pink) }
                        }
                    } header: {
                        Text("Setting up Haven on another device")
                    }
                }
                Section {
                    if roster.devices.isEmpty {
                        Text("No devices linked yet.").foregroundStyle(.secondary)
                    }
                    ForEach(roster.devices) { d in
                        HStack(spacing: 12) {
                            Image(systemName: d.isPrimary ? "key.fill" : (d.isThisDevice ? "checkmark.seal.fill" : "laptopcomputer"))
                                .foregroundStyle(d.isPrimary ? HavenTheme.pink : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(d.name).font(.subheadline.weight(.medium))
                                Text(d.isPrimary ? "Master key" : (d.isThisDevice ? "This device" : "Linked device"))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if !d.isPrimary {
                                Button(role: .destructive) { revokeTarget = d } label: { Text("Revoke") }
                                    .buttonStyle(.borderless).tint(.red)
                            }
                        }
                    }
                } header: { Text("Authorized devices") }
                footer: { Text(Self.revocationCaveat)
                    .fixedSize(horizontal: false, vertical: true) }

                historySection

                RelayHistorySection()

                // Only a device that ISN'T already the primary offers these. The primary (roster on) shows
                // just the roster + revoke above.
                if hasSeed && !roster.isEnabled {
                    Section {
                        // Glass pill on macOS (a bare Form Button bezels there); iOS row unchanged.
                        Button { store.enableDeviceRoster() } label: { Label("Make this my primary device", systemImage: "checkmark.shield") }
                            .havenToolbarPill()
                    } footer: { Text("The primary holds your master key and authorizes your other devices — pick ONE (e.g. your iPhone).")
                        .fixedSize(horizontal: false, vertical: true) }
                }
                // This device IS the primary — let it step down if the wrong device claimed the role.
                if roster.isEnabled {
                    Section {
                        Button(role: .destructive) { confirmStepDown = true } label: {
                            Label("This isn’t my primary device", systemImage: "arrow.uturn.backward")
                        }
                        .havenToolbarPill(tint: .red)   // keep the destructive red the mac pill would drop
                    } footer: { Text("Hand the primary role back to your iPhone, then link this device to it.")
                        .fixedSize(horizontal: false, vertical: true) }
                }
                if !roster.isEnabled {
                    Section {
                        Button { store.requestDeviceEnrollment() } label: {
                            Label(thisDeviceAuthorized ? "Re-sync from my primary device" : "Make this a secure linked device",
                                  systemImage: thisDeviceAuthorized ? "arrow.triangle.2.circlepath" : "link.badge.plus")
                        }
                        .havenToolbarPill()
                    } footer: { Text(thisDeviceAuthorized
                        ? "Pull your profile + posts from your primary again — keep it nearby or online."
                        : "Asks your primary device to authorize this one and send your profile + posts.")
                        .fixedSize(horizontal: false, vertical: true) }
                }
            }
            .havenSettingsForm()
        }
        .navigationTitle("Devices")
        .havenInlineNavTitle()
        .confirmationDialog(revokeTarget.map { "Revoke “\($0.name)”?" } ?? "",
                            isPresented: Binding(get: { revokeTarget != nil }, set: { if !$0 { revokeTarget = nil } }),
                            titleVisibility: .visible) {
            if let t = revokeTarget {
                Button("Revoke device", role: .destructive) { store.revokeDevice(t.nodeHex); revokeTarget = nil }
            }
            Button("Cancel", role: .cancel) { revokeTarget = nil }
        } message: {
            Text("This device will no longer receive anything posted to your circles afterward. To use it again you'd re-link it.\n\n"
                 + Self.revocationCaveat)
        }
        .confirmationDialog("Stop being the primary device?", isPresented: $confirmStepDown, titleVisibility: .visible) {
            Button("Step down", role: .destructive) { store.stepDownAsPrimary() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This device will no longer hold the master-key role. Make your iPhone the primary, then link this device to it.")
        }
    }
}

/// Settings ▸ Devices ▸ "Load history from your relays" (RelayHistoryResync): pull everything this
/// account's relays still hold — including posts made on other devices — with honest progress, a
/// Cancel, and a closing summary.
struct RelayHistorySection: View {
    @ObservedObject private var resync = RelayHistoryResync.shared
    @State private var confirmingCancel = false

    private var p: RelayHistoryProgress { resync.progress }

    var body: some View {
        Section {
            if p.phase != .idle {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        Image(systemName: icon).font(.title2).foregroundStyle(HavenTheme.pink)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title).font(.subheadline.weight(.semibold))
                            ForEach(Array(details.enumerated()), id: \.offset) { _, line in
                                Text(line).font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 0)
                        if !p.running {
                            Button { resync.dismiss() } label: { Image(systemName: "xmark").font(.caption.weight(.bold)) }
                                .buttonStyle(.plain)
                                .accessibilityLabel(Text("Dismiss"))
                        }
                    }
                    if p.running {
                        ProgressView(value: p.fraction).tint(HavenTheme.pink)
                        Button { confirmingCancel = true } label: {
                            Text("Cancel").font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("relayHistoryCancel")
                    }
                }
                .padding(.vertical, 4)
            }
            if !p.running {
                Button { resync.start() } label: {
                    Label("Load history from your relays", systemImage: "arrow.down.circle")
                }
                .disabled(resync.unavailableReason != nil)
                .accessibilityIdentifier("relayHistoryStart")
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Pulls posts and media your relays still hold — including ones you posted from other devices.")
                if resync.unavailableReason == "satellite" {
                    Text("Not available on a satellite connection.")
                } else if resync.unavailableReason == "norelay" {
                    Text("None of your circles use a relay yet.")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .alert("Stop loading history?", isPresented: $confirmingCancel) {
            Button("Stop loading", role: .destructive) { resync.cancel() }
            Button("Keep going", role: .cancel) {}
        } message: {
            Text("Anything already loaded stays; running it again picks up where it left off.")
        }
    }

    private var icon: String {
        switch p.phase {
        case .done: return "checkmark.circle.fill"
        case .cancelled: return "xmark.circle"
        default: return "arrow.down.circle"
        }
    }

    private var title: LocalizedStringKey {
        switch p.phase {
        case .scanning, .retrying: return "Checking your relays…"
        case .media: return "Downloading photos and videos…"
        case .done: return "History loaded"
        case .cancelled: return "Stopped"
        case .idle: return ""
        }
    }

    private var details: [LocalizedStringKey] {
        var out: [LocalizedStringKey] = []
        switch p.phase {
        case .scanning, .retrying:
            out.append("Circles checked: \(min(p.circlesDone, p.circlesTotal)) of \(p.circlesTotal)")
            out.append("Posts checked: \(min(p.entriesChecked, p.entriesFound)) of \(p.entriesFound)")
        case .media:
            out.append("Added \(p.postsAdded) posts")
            out.append("Photos and videos: \(min(p.mediaDone, p.mediaTotal)) of \(p.mediaTotal)")
        case .done, .cancelled:
            switch p.outcome {
            case .added(let posts, let media):
                out.append("Added \(posts) posts and \(media) photos and videos.")
            case .upToDate:
                out.append("Everything your relays hold was already on this device.")
            case .unreachable:
                out.append("Couldn’t reach your relays. Check your connection and try again.")
            }
            if p.phase == .cancelled {
                out.append("Anything already loaded stays; running it again picks up where it left off.")
            }
            if p.mediaMissing > 0 {
                out.append("\(p.mediaMissing) photos and videos weren’t on your relays.")
            }
            if p.mediaDeferred {
                out.append("Paused photo downloads because this device is hot. They load when you open them.")
            }
            if p.relayErrors > 0, p.outcome != .unreachable {
                out.append("\(p.relayErrors) circles couldn’t be checked — a relay didn’t answer.")
            }
            if p.showsRetentionCaveat {
                out.append("Some older posts may no longer be on your relays.")
            }
        case .idle:
            break
        }
        return out
    }
}
