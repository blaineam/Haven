import Foundation

/// A few `UserDefaults` keys that say who a person knows (contacts, own profile, block and removal lists,
/// private circle names, invite tickets, the relay's TURN password), kept in one sealed side file instead.
/// The preferences plist rides every device backup as it is; a sealed side file follows the same backup
/// rule and the same key as the engine state (`StateAtRest`, `BackupPolicy`). Property-list values only.
///
/// THE RULES (never lose a list):
///   * values still in `UserDefaults` move once: sealed file written, read back and compared, and only then
///     is the old value removed. If that can't be done now (key locked, none minted yet), `UserDefaults`
///     stays the store, for reads and writes, and the next chance tries again;
///   * no key is ever minted here: the engine's first save does that, by its own rules;
///   * a sealed file that can't be read now is never written over. `isReadable` is false until it can be;
///     nothing may be decided, or told to anyone, from what the stores hold meanwhile;
///   * a sealed file that no key can open any more is moved aside, never deleted;
///   * an older version of the app, opened after the move, keeps its own lists in `UserDefaults`. What it
///     wrote is folded in (`SealedPrefsMerge`) the next time this one runs.
final class SealedPrefs: PrefsStoring, @unchecked Sendable {
    /// One group of keys = one file, so a new contact photo doesn't rewrite the rest.
    struct Group {
        var fileName: String
        var owns: (_ key: String) -> Bool

        static let people = Group(fileName: "haven-private-people.bin") {
            ["haven.contacts", "haven.contacts.removedAt.v1", "haven.contacts.readdedAt.v1"].contains($0)
        }
        static let personal = Group(fileName: "haven-private-personal.bin") { key in
            exact.contains(key) || perIdentity.contains { key == $0 || isOneIdentitys(key, base: $0) }
        }
        private static let exact: Set<String> = [
            "haven.blocked", "haven.circleRemovedAt.v2", "haven.circleReaddedAt.v2",
            "haven.connectionRequests", "haven.connectionRequests.ignored",
            "haven.circleRemovals", "haven.circleRemovals.cleared", "haven.circle.nickname",
            "haven.friendInvites.issued", "haven.friendInvites.accepted", "haven.friendInvites.expirySecs",
            "haven.fabric.turnPass",
        ]
        /// Stored as `<base>` or `<base>.<node hex>` (see `ProfileStore`).
        private static let perIdentity = ["haven.displayName", "haven.emoji", "haven.bio", "haven.link", "haven.profileFieldTs.v1"]
        private static func isOneIdentitys(_ key: String, base: String) -> Bool {
            guard key.hasPrefix(base + ".") else { return false }   // not `haven.emoji.packs.trusted`
            let ns = key.dropFirst(base.count + 1)
            return ns.count == 64 && ns.allSatisfy(\.isHexDigit)
        }
    }

    private enum State {
        case unloaded
        /// The sealed file holds the values (`values` is what it holds, or is about to).
        case sealed
        /// Nothing could be sealed yet: `UserDefaults` holds them, as it always did.
        case unsealed
        /// There is a sealed file and it can't be read now.
        case blocked
    }

    private let url: URL
    private let group: Group
    private let legacy: UserDefaults
    private let vault: StateAtRest
    /// Asked before an old value is removed. False: keep it for now.
    private let mayMove: () -> Bool

    /// The fields below. Recursive: changing `UserDefaults` calls its observers on the same thread.
    private let lock = NSRecursiveLock()
    private let writing = NSLock()     // one writer at a time; taken before `lock`, never after it
    private var state = State.unloaded
    private var values: [String: Any] = [:]
    private var dirty = false
    private var scheduled = false
    private let queue = DispatchQueue(label: "haven.sealed-prefs", qos: .userInitiated)

    init(group: Group, directory: URL, legacy: UserDefaults, vault: StateAtRest, mayMove: @escaping () -> Bool = { true }) {
        self.group = group
        self.url = directory.appendingPathComponent(group.fileName)
        self.legacy = legacy
        self.vault = vault
        self.mayMove = mayMove
    }

    // MARK: Reads

    /// False: the lists exist and can't be read now, so what the stores hold is not what the person has.
    var isReadable: Bool {
        loadIfNeeded()
        lock.lock(); defer { lock.unlock() }
        return state != .blocked
    }

    func object(forKey key: String) -> Any? {
        loadIfNeeded()
        lock.lock(); defer { lock.unlock() }
        return state == .unsealed ? legacy.object(forKey: key) : values[key]
    }
    func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    func string(forKey key: String) -> String? { object(forKey: key) as? String }
    func array(forKey key: String) -> [Any]? { object(forKey: key) as? [Any] }
    func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }

    // MARK: Writes

    func set(_ value: Any?, forKey key: String) {
        assert(group.owns(key), "\(key) belongs to no list of \(group.fileName)")
        loadIfNeeded()
        lock.lock()
        switch state {
        case .unloaded, .blocked:
            lock.unlock()   // it would replace a list nobody has read
            return
        case .unsealed:
            if let value { legacy.set(value, forKey: key) } else { legacy.removeObject(forKey: key) }
            lock.unlock()
            queue.async { [weak self] in self?.moveIfPossible() }
            return
        case .sealed:
            if let value { values[key] = value } else { values.removeValue(forKey: key) }
            dirty = true
            let schedule = !scheduled
            scheduled = true
            lock.unlock()
            // At once, off the caller's thread. A burst that arrives during one write goes out with the next.
            if schedule { queue.async { [weak self] in self?.flush() } }
        }
    }
    func removeObject(forKey key: String) { set(nil, forKey: key) }

    /// Write what changed now (going to the background; tests). Safe from any thread.
    func flush() {
        writing.lock(); defer { writing.unlock() }
        lock.lock()
        scheduled = false
        guard state == .sealed, dirty else { lock.unlock(); return }
        dirty = false
        let now = values
        lock.unlock()
        if !Self.write(now, to: url, vault: vault) {   // the file still holds what it did; the next change or flush retries
            lock.lock(); if state == .sealed { dirty = true }; lock.unlock()
        }
    }

    /// Factory reset: the lists go, in memory, on disk and wherever an older version left them.
    func removeAll() {
        writing.lock(); defer { writing.unlock() }
        lock.lock(); defer { lock.unlock() }
        values = [:]; dirty = false; state = .unloaded
        let dir = url.deletingLastPathComponent()
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        where name == group.fileName || (name.hasPrefix(StateAtRest.privateSetAsidePrefix) && name.hasSuffix(group.fileName)) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
        for key in legacyKeys() { legacy.removeObject(forKey: key) }
    }

    // MARK: Loading and moving

    private func loadIfNeeded() {
        lock.lock(); let needed = state == .unloaded; lock.unlock()
        if needed { retry() }
    }

    /// Load, or try again what couldn't be done before. True: the values are not the ones read earlier, so
    /// the stores built on them must read again.
    @discardableResult
    func retry() -> Bool {
        writing.lock(); defer { writing.unlock() }
        lock.lock(); let before = state; lock.unlock()
        switch before {
        case .sealed: return false
        case .unsealed: return moveLocked()
        case .unloaded, .blocked: break
        }
        switch SealedSidecar.read(url, vault: vault) {
        case .data(let bytes):
            if let held = Self.decode(bytes) { adopt(held); return true }
            guard moveAside() else { setState(.blocked); return false }
        case .blocked:
            guard vault.canNeverOpen(url), moveAside() else { setState(.blocked); return false }
        case .absent: break
        }
        setState(.unsealed)
        _ = moveLocked()
        return true
    }

    private func moveIfPossible() {
        writing.lock(); defer { writing.unlock() }
        lock.lock(); let isUnsealed = state == .unsealed; lock.unlock()
        if isUnsealed { _ = moveLocked() }
    }

    /// Caller holds `writing`; there is no sealed file. Move everything over, or change nothing. True: the
    /// old values were unreadable before (a phone not unlocked since it started) and are readable now.
    private func moveLocked() -> Bool {
        guard vault.hasKey, mayMove() else { return false }
        // Held throughout, so that no value set meanwhile stays behind.
        lock.lock(); defer { lock.unlock() }
        let old = legacySnapshot()
        guard Self.write(old, to: url, vault: vault), readsBack(old) else {
            try? FileManager.default.removeItem(at: url)   // `UserDefaults` still holds all of it
            return false
        }
        values = old
        state = .sealed
        old.keys.forEach { legacy.removeObject(forKey: $0) }
        return !old.isEmpty
    }

    /// Caller holds `writing`. The sealed file is the store; fold in what an older version left behind.
    private func adopt(_ held: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        values = held
        state = .sealed
        let left = legacySnapshot()
        guard !left.isEmpty else { return }
        values = SealedPrefsMerge.merged(sealed: held, left: left)
        guard mayMove(), Self.write(values, to: url, vault: vault), readsBack(values) else {
            dirty = true   // still in `UserDefaults` too: the next launch folds it in again
            return
        }
        left.keys.forEach { legacy.removeObject(forKey: $0) }
    }

    private func setState(_ s: State) { lock.lock(); state = s; lock.unlock() }

    private func moveAside() -> Bool {
        let name = "\(StateAtRest.privateSetAsidePrefix)\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))-\(group.fileName)"
        return (try? FileManager.default.moveItem(at: url, to: url.deletingLastPathComponent().appendingPathComponent(name))) != nil
    }

    // MARK: Bytes

    private func legacyKeys() -> [String] { legacy.dictionaryRepresentation().keys.filter(group.owns) }
    private func legacySnapshot() -> [String: Any] {
        var out: [String: Any] = [:]
        for key in legacyKeys() { out[key] = legacy.object(forKey: key) }
        return out
    }

    private static func encode(_ v: [String: Any]) -> Data? {
        try? PropertyListSerialization.data(fromPropertyList: v, format: .binary, options: 0)
    }
    private static func decode(_ bytes: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: bytes, format: nil)) as? [String: Any]
    }
    private static func write(_ v: [String: Any], to url: URL, vault: StateAtRest) -> Bool {
        guard vault.hasKey, let bytes = encode(v) else { return false }
        return SealedSidecar.write(bytes, to: url, vault: vault)
    }
    private func readsBack(_ v: [String: Any]) -> Bool {
        guard case .data(let bytes) = SealedSidecar.read(url, vault: vault), let back = Self.decode(bytes) else { return false }
        return NSDictionary(dictionary: back).isEqual(to: v)
    }
}

/// What `UserDefaults` and `SealedPrefs` have in common, for code that is handed one or the other.
protocol PrefsStoring {
    func data(forKey key: String) -> Data?
    func string(forKey key: String) -> String?
    func set(_ value: Any?, forKey key: String)
}
extension UserDefaults: PrefsStoring {}

/// An older version of the app was opened after the move: it found no lists, kept its own in
/// `UserDefaults`, and now both exist. Nobody is dropped, and where the two differ the later choice counts.
enum SealedPrefsMerge {
    static func merged(sealed: [String: Any], left: [String: Any]) -> [String: Any] {
        var out = sealed
        for (key, new) in left {
            guard let held = sealed[key] else { out[key] = new; continue }
            switch key {
            case "haven.blocked":
                out[key] = Array(Set(held as? [String] ?? []).union(new as? [String] ?? [])).sorted()
            case "haven.circle.nickname":
                out[key] = (held as? [String: String] ?? [:]).merging(new as? [String: String] ?? [:]) { $1 }
            case "haven.contacts.removedAt.v1", "haven.contacts.readdedAt.v1", "haven.circleRemovedAt.v2", "haven.circleReaddedAt.v2":
                out[key] = newest(held, new)
            case "haven.friendInvites.issued", "haven.friendInvites.accepted":
                out[key] = union(held, new, by: "ticket")
            case "haven.contacts":
                out[key] = union(held, new, by: "idHex")
            case let k where k.hasPrefix("haven.profileFieldTs.v1"):
                out[key] = newest(held, new)
            case let k where profileField(k) != nil:
                let (field, stamps) = profileField(k)!
                func at(_ side: [String: Any]) -> UInt64 { ((side[stamps] as? [String: Any])?[field] as? NSNumber)?.uint64Value ?? 0 }
                if at(left) > at(sealed) { out[key] = new }
            default:
                out[key] = new
            }
        }
        // A contact deleted later than the other side last had them stays deleted.
        if left["haven.contacts"] != nil || left["haven.contacts.removedAt.v1"] != nil,
           let data = out["haven.contacts"] as? Data, let all = records(data) {
            let removed = out["haven.contacts.removedAt.v1"] as? [String: NSNumber] ?? [:]
            let readded = out["haven.contacts.readdedAt.v1"] as? [String: NSNumber] ?? [:]
            let kept = all.filter { c in
                guard let hex = c["idHex"] as? String else { return true }
                return (removed[hex]?.uint64Value ?? 0) <= (readded[hex]?.uint64Value ?? 0)
            }
            if kept.count != all.count, let d = try? JSONSerialization.data(withJSONObject: kept) { out["haven.contacts"] = d }
        }
        return out
    }

    /// `haven.bio.<ns>` → its field name and the key of the times that identity's fields were edited.
    private static func profileField(_ key: String) -> (field: String, stamps: String)? {
        for (base, field) in [("haven.displayName", "name"), ("haven.emoji", "emoji"), ("haven.bio", "bio"), ("haven.link", "link")]
        where key == base || key.hasPrefix(base + ".") {
            return (field, "haven.profileFieldTs.v1" + key.dropFirst(base.count))
        }
        return nil
    }

    private static func newest(_ a: Any, _ b: Any) -> Any {
        (a as? [String: NSNumber] ?? [:]).merging(b as? [String: NSNumber] ?? [:]) { $0.uint64Value >= $1.uint64Value ? $0 : $1 }
    }

    private static func records(_ data: Data) -> [[String: Any]]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
    }
    /// The sealed records, then those only the other side has.
    private static func union(_ held: Any, _ new: Any, by id: String) -> Any {
        guard let a = (held as? Data).flatMap(records) else { return new }
        guard let b = (new as? Data).flatMap(records) else { return held }
        let known = Set(a.compactMap { $0[id] as? String })
        let added = b.filter { !known.contains($0[id] as? String ?? "") }
        return added.isEmpty ? held : ((try? JSONSerialization.data(withJSONObject: a + added)) ?? held)
    }
}
