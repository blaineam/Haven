import Foundation
import Security

// The engine state file (`haven-feed.json` and its per-identity shelves) holds every circle's epoch
// keys, key-tree secrets and the decrypted history, so it is SEALED at rest under a random 32-byte
// key kept in the Keychain (`StateKeyKeychain`). This file is the Foundation-only half: the load /
// migrate / write rules, driven through injected sealing and key-store seams so the host-less logic
// tests can exercise every state (legacy plaintext, sealed, locked key, missing key, damaged file)
// with fixtures. The app wires the core's `sealState` / `openState` / `stateIsSealed` in.
//
// THE RULES (never lose data):
//   * legacy plaintext still loads; the next write seals it (temp file → read back + open → replace);
//   * a sealed file whose key is LOCKED or erroring is never imported, never overwritten, and no new
//     key is minted over it — the caller does not boot and retries later;
//   * a sealed file that cannot be opened (its key is definitively gone, or it is damaged) is moved
//     aside under a new name, never deleted, before anything else is written;
//   * every write lands atomically (rename over the old file) and only after the sealed bytes have
//     been read back and opened at least once per destination per process.

/// What the Keychain said about the state key.
enum StateKeyRead: Equatable {
    case found(Data)
    /// errSecItemNotFound — the only answer that permits minting a key.
    case notFound
    /// Locked, erroring, or a malformed item: a key may well exist. Never mint, never overwrite.
    case unavailable
}

protocol StateKeyStoring {
    func read() -> StateKeyRead
    /// Store a NEW key (only ever called after `read()` said `.notFound`).
    func create(_ key: Data) -> Bool
}

/// What the Keychain said about the sealing record ({sealedOnce, generation}).
enum StateGenerationRead: Equatable {
    case found(sealedOnce: Bool, generation: UInt64)
    /// errSecItemNotFound: this device never recorded one (an install that predates generations).
    case notFound
    /// Locked / erroring: the answer is unknown, so the state is neither loaded nor written.
    case unavailable
}

protocol StateGenerationStoring {
    func read() -> StateGenerationRead
    func write(sealedOnce: Bool, generation: UInt64) -> Bool
}

/// The sealing primitives (production: the core's `sealState` / `openState` / `stateIsSealed`, plus
/// the generation-numbered `sealStateGen` / `openStateGen` / `stateLoadCheck`).
struct StateSealer {
    var seal: (_ key: Data, _ plaintext: Data) throws -> Data
    var open: (_ key: Data, _ sealed: Data) -> Data?
    var isSealed: (_ bytes: Data) -> Bool
    /// Anti-rollback form. All three present = the live state file uses it; absent = the original form only.
    var sealGen: ((_ key: Data, _ plaintext: Data, _ generation: UInt64) throws -> Data)? = nil
    var openGen: ((_ key: Data, _ sealed: Data) -> (generation: UInt64, plaintext: Data)?)? = nil
    /// 0 use, 1 migrate plaintext, 2 refuse (downgrade), 3 refuse (rollback).
    var check: ((_ fileIsSealed: Bool, _ openedGeneration: Int64, _ stored: UInt64, _ sealedOnce: Bool) -> UInt8)? = nil
}

enum StateLoad: Equatable {
    /// No state file: a fresh engine.
    case absent
    /// Bytes to import. `wasSealed` false = legacy plaintext (sealed by the next write).
    case plaintext(Data, wasSealed: Bool)
    /// Do NOT boot on this: the file exists but can't be read right now (key locked / file protected).
    case unavailable
    /// The sealed file could not be opened with any key we hold; it was moved to `movedTo` (kept).
    case setAside(movedTo: URL)
}

final class StateAtRest: @unchecked Sendable {
    let sealer: StateSealer
    let keys: StateKeyStoring
    /// The {sealedOnce, generation} record; nil = no anti-rollback (the original behaviour).
    var generations: StateGenerationStoring?
    var makeKey: () -> Data? = StateAtRest.randomKey
    /// Applied to every file written (backup exclusion etc.). Default: nothing.
    var afterWrite: (URL) -> Void = { _ in }

    private let lock = NSLock()
    private var verified: Set<String> = []   // destinations whose sealed write was read back this process

    init(sealer: StateSealer, keys: StateKeyStoring) {
        self.sealer = sealer
        self.keys = keys
    }

    static func randomKey() -> Data? {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &bytes) == errSecSuccess else { return nil }
        return Data(bytes)
    }

    /// The state file's names in `dir`: the live file, per-identity shelves and the legacy single slot.
    static func isStateFileName(_ name: String) -> Bool {
        name == "haven-feed.json" || name == "haven-feed.prev.json"
            || (name.hasPrefix("haven-feed.id-") && name.hasSuffix(".json"))
    }

    /// Side files holding message text, sealed with the same key and excluded from backup by the same rule.
    static func isSidecarFileName(_ name: String) -> Bool {
        name == "haven-scheduled.json" || name == "haven-held-posts.json" || name == "haven-activity.json"
    }

    /// Files moved aside because they could not be opened (kept for recovery; a factory reset removes them).
    static func isSetAsideFileName(_ name: String) -> Bool { name.hasPrefix("haven-feed.unreadable-") }

    /// Only the live engine state carries a generation (the shelves and side files are written in
    /// other orders, so a single counter would call their older copies "rolled back").
    private func usesGenerations(_ url: URL) -> Bool {
        generations != nil && sealer.sealGen != nil && sealer.openGen != nil && sealer.check != nil
            && url.lastPathComponent == "haven-feed.json"
    }

    // MARK: Load

    func load(_ url: URL) -> StateLoad {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return .absent }
        // A file that exists but won't read is protected data on a locked device (or an I/O error):
        // booting on "no state" would let the next export overwrite it.
        guard let raw = try? Data(contentsOf: url) else { return .unavailable }
        let gen = usesGenerations(url)
        var record: (once: Bool, generation: UInt64) = (false, 0)
        if gen, let g = generations {
            switch g.read() {
            case .found(let once, let n): record = (once, n)
            case .notFound: record = (false, 0)
            case .unavailable: return .unavailable
            }
        }
        guard sealer.isSealed(raw) else {
            if gen, let check = sealer.check, check(false, -1, record.generation, record.once) != 1 {
                // Plaintext where this device sealed before: a downgrade, never imported. Kept aside (never
                // deleted) so the app starts fresh from the account seed and relays instead of not booting.
                return setAside(url).map { .setAside(movedTo: $0) } ?? .unavailable
            }
            return .plaintext(raw, wasSealed: false)
        }
        switch keys.read() {
        case .found(let key):
            if gen, let openGen = sealer.openGen, let check = sealer.check {
                guard let opened = openGen(key, raw) else {
                    return setAside(url).map { .setAside(movedTo: $0) } ?? .unavailable
                }
                if check(true, Int64(clamping: opened.generation), record.generation, record.once) != 0 {
                    // Older than what this device last wrote (a restore brought an old file next to a newer
                    // record): never imported. Kept aside, and the app re-syncs instead of being stuck.
                    return setAside(url).map { .setAside(movedTo: $0) } ?? .unavailable
                }
                return .plaintext(opened.plaintext, wasSealed: true)
            }
            if let plain = sealer.open(key, raw) { return .plaintext(plain, wasSealed: true) }
            return setAside(url).map { .setAside(movedTo: $0) } ?? .unavailable
        case .notFound:
            return setAside(url).map { .setAside(movedTo: $0) } ?? .unavailable
        case .unavailable:
            return .unavailable
        }
    }

    /// Plaintext of any state file (shelf / legacy slot), opening it if sealed. Nil when absent or
    /// unopenable — never moves anything.
    func readPlaintext(_ url: URL) -> Data? {
        guard let raw = try? Data(contentsOf: url) else { return nil }
        guard sealer.isSealed(raw) else { return raw }
        guard case .found(let key) = keys.read() else { return nil }
        if let openGen = sealer.openGen, let o = openGen(key, raw) { return o.plaintext }
        return sealer.open(key, raw)
    }

    // MARK: Write

    /// Seal `plaintext` and atomically replace `url` with it. False = nothing written (the old file,
    /// if any, is untouched): the key is unavailable, sealing failed, or the read-back didn't match.
    @discardableResult
    func write(_ plaintext: Data, to url: URL) -> Bool {
        guard let key = currentOrNewKey(in: url.deletingLastPathComponent()) else { return false }
        let gen = usesGenerations(url)
        var nextGeneration: UInt64 = 0
        if gen, let g = generations {
            switch g.read() {
            case .found(_, let n): nextGeneration = n &+ 1
            case .notFound: nextGeneration = 1
            case .unavailable: return false
            }
        }
        let sealedOrNil: Data?
        if gen, let sealGen = sealer.sealGen { sealedOrNil = try? sealGen(key, plaintext, nextGeneration) }
        else { sealedOrNil = try? sealer.seal(key, plaintext) }
        guard let sealed = sealedOrNil else { return false }
        let fm = FileManager.default
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).sealing-\(UUID().uuidString)")
        do {
            try sealed.write(to: tmp, options: [.completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            try? fm.removeItem(at: tmp)
            return false
        }
        let destKey = url.standardizedFileURL.path
        lock.lock(); let needsCheck = !verified.contains(destKey); lock.unlock()
        if needsCheck {
            guard let back = try? Data(contentsOf: tmp), sealer.isSealed(back),
                  let opened = (gen ? sealer.openGen?(key, back)?.plaintext : nil) ?? sealer.open(key, back),
                  opened == plaintext else {
                try? fm.removeItem(at: tmp)
                return false
            }
        }
        guard rename(tmp.path, url.path) == 0 else {
            try? fm.removeItem(at: tmp)
            return false
        }
        if needsCheck { lock.lock(); verified.insert(destKey); lock.unlock() }
        // Record what landed. If this fails the file is one generation ahead of the record, which the
        // load rule accepts; the next save reuses that number.
        if gen { _ = generations?.write(sealedOnce: true, generation: nextGeneration) }
        afterWrite(url)
        return true
    }

    /// The key to seal with. Mints one ONLY on a definite "not found" — and then first moves aside
    /// any sealed state file in `dir` (sealed under a key that no longer exists, so unopenable),
    /// keeping it rather than leaving it to be overwritten.
    private func currentOrNewKey(in dir: URL) -> Data? {
        switch keys.read() {
        case .found(let key): return key
        case .unavailable: return nil
        case .notFound:
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            for name in names where Self.isStateFileName(name) {
                let u = dir.appendingPathComponent(name)
                // Can't tell whether it is sealed (protected / I/O error)? Then don't mint either.
                guard let bytes = try? Data(contentsOf: u) else { return nil }
                if sealer.isSealed(bytes) { guard setAside(u) != nil else { return nil } }
            }
            guard let key = makeKey(), key.count == 32, keys.create(key), keys.read() == .found(key) else { return nil }
            return key
        }
    }

    /// Rename `url` to `haven-feed.unreadable-<stamp>-<name>` beside it. Nil if the move failed.
    private func setAside(_ url: URL) -> URL? {
        let stamp = Int(Date().timeIntervalSince1970)
        let dest = url.deletingLastPathComponent()
            .appendingPathComponent("haven-feed.unreadable-\(stamp)-\(UUID().uuidString.prefix(8))-\(url.lastPathComponent)")
        do { try FileManager.default.moveItem(at: url, to: dest) } catch { return nil }
        return dest
    }
}
