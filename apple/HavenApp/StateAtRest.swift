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

/// The 7-day copy. When a save is about to make the history suddenly much smaller, the file it replaces is
/// kept for a week. Every loss so far had a cause of its own, and each looked like this on the way out. The
/// copy is not merged by itself: a person who left a large circle would get it back. Settings offers it, and a
/// device whose history is missing takes it (`newestLeftover`).
///
/// The numbers and rules are the same on every platform: `week_copy` in the core's `store.rs`, Android's
/// `HistoryCopies.kt`.
enum HistoryCopy {
    static let keepSeconds: UInt64 = 7 * 24 * 3600
    /// More than one, so that a second shrink doesn't cost what the first one saved.
    static let maxCopies = 3
    static let prefix = "haven-state.week-"

    struct File: Equatable {
        let url: URL
        /// The account it belongs to: one device can hold several in turn, all in this folder.
        let owner: String
        /// When the history got smaller (unix seconds).
        let keptAt: UInt64
        let bytes: UInt64
    }

    /// Over a quarter gone at once, and more than a few posts' worth.
    static func isSuddenShrink(old: UInt64, new: UInt64) -> Bool {
        old >= new && old - new >= 4096 && new * 4 < old * 3
    }

    /// Which of `copies` have had their week, or are the smallest beyond `maxCopies`.
    static func toDrop(_ copies: [(keptAt: UInt64, bytes: UInt64)], now: UInt64) -> [Int] {
        let over = copies.indices.filter { now >= copies[$0].keptAt && now - copies[$0].keptAt >= keepSeconds }
        let left = copies.indices.filter { !over.contains($0) }.sorted { copies[$0].bytes < copies[$1].bytes }
        return over + left.prefix(max(0, left.count - maxCopies))
    }

    static func tag(_ accountHex: String) -> String {
        let t = accountHex.lowercased().filter(\.isHexDigit).prefix(16)
        return t.isEmpty ? "x" : String(t)
    }
    static func isCopyName(_ name: String) -> Bool { name.hasPrefix(prefix) }
    static func name(owner: String, at: UInt64) -> String { "\(prefix)\(owner)-\(at)-\(UUID().uuidString.prefix(8))" }

    /// The copies in `dir`, the largest first.
    static func list(in dir: URL) -> [File] {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).compactMap { name -> File? in
            guard isCopyName(name) else { return nil }
            let part = name.dropFirst(prefix.count).split(separator: "-")
            guard part.count >= 2, let at = UInt64(part[1]) else { return nil }
            let u = dir.appendingPathComponent(name)
            let size = ((try? fm.attributesOfItem(atPath: u.path)[.size]) as? NSNumber)?.uint64Value ?? 0
            return File(url: u, owner: String(part[0]), keptAt: at, bytes: size)
        }.sorted { ($0.bytes, $0.keptAt) > ($1.bytes, $1.keptAt) }
    }

    /// Erase what has had its week, whoever's it is.
    static func expire(in dir: URL, now: Date = Date()) {
        for (_, mine) in Dictionary(grouping: list(in: dir), by: \.owner) {
            for i in toDrop(mine.map { ($0.keptAt, $0.bytes) }, now: UInt64(max(0, now.timeIntervalSince1970))) {
                try? FileManager.default.removeItem(at: mine[i].url)
            }
        }
    }

    static func erase(in dir: URL, owner: String) {
        for f in list(in: dir) where f.owner == owner { try? FileManager.default.removeItem(at: f.url) }
    }
}

final class StateAtRest: @unchecked Sendable {
    let sealer: StateSealer
    let keys: StateKeyStoring
    /// The {sealedOnce, generation} record; nil = no anti-rollback (the original behaviour).
    var generations: StateGenerationStoring?
    var makeKey: () -> Data? = StateAtRest.randomKey
    /// Applied to every file written (backup exclusion etc.). Default: nothing.
    var afterWrite: (URL) -> Void = { _ in }

    /// Applied to the spare after every save (it never rides a backup beside the live file). Default: nothing.
    var afterSpare: (URL) -> Void = { _ in }
    /// The last `load` was answered by the spare: what happened after that save is not in it.
    private(set) var lastLoadUsedSpare = false

    /// `HistoryCopy.tag` of the account whose state the live file holds.
    var historyOwner: String {
        get { lock.lock(); defer { lock.unlock() }; return owner }
        set { lock.lock(); owner = newValue; lock.unlock() }
    }
    private var owner = HistoryCopy.tag("")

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
            || name == selfSyncBaseName || name == SealedPrefs.Group.people.fileName || name == SealedPrefs.Group.personal.fileName
    }

    /// What this account's devices last agreed on: contacts, profile, circles (`SelfSyncCoordinator`).
    static let selfSyncBaseName = "haven-selfsync.bin"
    /// `SealedPrefs` files no key opens any more. Not a `haven-feed.` name: those say that history is missing.
    static let privateSetAsidePrefix = "haven-private.unreadable-"

    /// Files moved aside because they could not be used (kept for recovery; a factory reset removes them).
    /// `unreadable-`: the history they held is missing from this device. `superseded-`: the spare copy took
    /// their place, so nothing is.
    static func isSetAsideFileName(_ name: String) -> Bool {
        name.hasPrefix("haven-feed.unreadable-") || name.hasPrefix("haven-feed.superseded-")
    }

    /// The spare: a second directory entry for the sealed bytes last saved to the live file, under a name no
    /// older version knows. 2.3.0 and earlier can't read a sealed `haven-feed.json`: installed over a newer
    /// version they start empty and save their empty state over it. The spare is what survives that.
    /// It is a clone, so it costs no second write and (while it matches the live file) no space.
    static let spareFileName = "haven-state.spare"
    static func spareURL(in dir: URL) -> URL { dir.appendingPathComponent(spareFileName) }
    /// Is this one of the temp files a save writes before the rename? One is left when the app dies in between.
    static func isInterruptedSaveName(_ name: String) -> Bool {
        name.hasPrefix(".haven-feed.") && name.contains(".sealing-") || name.hasPrefix(".\(spareFileName)-")
    }

    /// Only the live engine state carries a generation (the shelves and side files are written in
    /// other orders, so a single counter would call their older copies "rolled back").
    private func usesGenerations(_ url: URL) -> Bool {
        generations != nil && sealer.sealGen != nil && sealer.openGen != nil && sealer.check != nil
            && url.lastPathComponent == "haven-feed.json"
    }

    // MARK: Load

    func load(_ url: URL) -> StateLoad {
        let fm = FileManager.default
        lastLoadUsedSpare = false
        guard fm.fileExists(atPath: url.path) else {
            // Gone, but this device saved one: only the spare can say so. (A switch of identity and a factory
            // reset remove the spare with the file.)
            guard usesGenerations(url), let g = generations, fm.fileExists(atPath: Self.spareURL(in: url.deletingLastPathComponent()).path)
            else { return .absent }
            var record: (once: Bool, generation: UInt64) = (false, 0)
            switch g.read() {
            case .found(let once, let n): record = (once, n)
            case .notFound: break
            case .unavailable: return .unavailable
            }
            switch openSpare(beside: url, record: record) {
            case .usable(let plain):
                lastLoadUsedSpare = true
                return .plaintext(plain, wasSealed: true)
            case .locked: return .unavailable
            case .unusable:
                guard let moved = setAside(Self.spareURL(in: url.deletingLastPathComponent())) else { return .unavailable }
                return .setAside(movedTo: moved)
            case .none: return .absent
            }
        }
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
                // deleted), and the last sealed save is used instead if its spare is still here. Without one
                // the app starts fresh from the account seed and relays instead of not booting.
                return replaceWithSpare(url, record: record)
            }
            return .plaintext(raw, wasSealed: false)
        }
        switch keys.read() {
        case .found(let key):
            if gen, let openGen = sealer.openGen, let check = sealer.check {
                guard let opened = openGen(key, raw) else { return replaceWithSpare(url, record: record) }
                if check(true, Int64(clamping: opened.generation), record.generation, record.once) != 0 {
                    // Older than what this device last wrote (a restore brought an old file next to a newer
                    // record): never imported. Kept aside, and the app re-syncs instead of being stuck.
                    return replaceWithSpare(url, record: record)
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

    /// The live file can't be used: move it aside, and answer with the spare if that passes the same rules
    /// as the live file (opens with our key, not older than what this device last recorded).
    private func replaceWithSpare(_ url: URL, record: (once: Bool, generation: UInt64)) -> StateLoad {
        switch openSpare(beside: url, record: record) {
        case .usable(let spare):
            guard setAside(url, superseded: true) != nil else { return .unavailable }
            lastLoadUsedSpare = true
            return .plaintext(spare, wasSealed: true)
        case .locked:
            return .unavailable   // the spare may be the history: decide once it can be read
        case .unusable:
            // Behind the record (a version that keeps no spare saved in between) it is no answer for the live
            // file, but it still holds nearly everything. The next save would replace it: keep it, and
            // `newestLeftover` finds it for the merge.
            guard setAside(Self.spareURL(in: url.deletingLastPathComponent())) != nil else { return .unavailable }
        case .none: break
        }
        return setAside(url).map { .setAside(movedTo: $0) } ?? .unavailable
    }

    private enum Spare { case none, usable(Data), unusable, locked }
    private func openSpare(beside url: URL, record: (once: Bool, generation: UInt64)) -> Spare {
        let file = Self.spareURL(in: url.deletingLastPathComponent())
        guard usesGenerations(url), let openGen = sealer.openGen, let check = sealer.check,
              FileManager.default.fileExists(atPath: file.path) else { return .none }
        guard let raw = try? Data(contentsOf: file) else { return .locked }
        guard sealer.isSealed(raw) else { return .unusable }
        switch keys.read() {
        case .unavailable: return .locked
        case .notFound: return .unusable
        case .found(let key):
            guard let o = openGen(key, raw),
                  check(true, Int64(clamping: o.generation), record.generation, record.once) == 0 else { return .unusable }
            return .usable(o.plaintext)
        }
    }

    /// The bytes `load` answered with opened, and yet the core could make nothing of them. Keep the file (and
    /// its spare) under another name before the app goes on without it, or its next save would be the end of
    /// both. False: something could not be moved, so nothing may be saved here.
    func setAsideUnusable(_ url: URL) -> Bool {
        [url, Self.spareURL(in: url.deletingLastPathComponent())]
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .allSatisfy { setAside($0) != nil }
    }

    /// Bring an identity's shelved state back as the live file. Sealed again, so that it carries this
    /// device's next generation: the shelved file's own is older than what another identity has saved
    /// since, and the live file's rule would refuse it as rolled back. False: nothing changed.
    func unshelve(_ shelf: URL, to live: URL) -> Bool {
        guard !FileManager.default.fileExists(atPath: live.path),   // never over a history that is in use
              let plain = readPlaintext(shelf), !plain.isEmpty, write(plain, to: live) else { return false }
        try? FileManager.default.removeItem(at: shelf)
        return true
    }

    /// Point the spare at what was just saved. Best effort: a volume that can't clone keeps no spare.
    private func refreshSpare(from url: URL) {
        let dir = url.deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".\(Self.spareFileName)-\(UUID().uuidString)")
        guard clonefile(url.path, tmp.path, 0) == 0 else { return }
        let spare = Self.spareURL(in: dir)
        guard rename(tmp.path, spare.path) == 0 else { try? FileManager.default.removeItem(at: tmp); return }
        afterSpare(spare)
    }

    /// The newest history an interrupted save (or a sealed copy moved aside) still holds, for a device whose
    /// own is missing. Opened with this device's key, so nobody else can have planted it. Nothing is moved or
    /// deleted, and the caller MERGES it: it may be older than what the device last saved.
    ///
    /// `skipping`: names already dealt with. It says nothing about WHOSE history it is: a device can have held
    /// more than one account, and all of them are sealed with the same key (the core's `importEarlierCopy` tells).
    func newestLeftover(in dir: URL, limit: Int = 6, skipping: Set<String> = []) -> (name: String, plaintext: Data)? {
        guard case .found(let key) = keys.read(), let openGen = sealer.openGen else { return nil }
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter {
            ($0.hasPrefix(".haven-feed.json.sealing-") || Self.isSetAsideFileName($0) || HistoryCopy.isCopyName($0))
                && !$0.contains(".id-")
                && !skipping.contains($0)
        }
        func modified(_ n: String) -> Date {
            (try? fm.attributesOfItem(atPath: dir.appendingPathComponent(n).path)[.modificationDate]) as? Date ?? .distantPast
        }
        func opened(_ name: String) -> (generation: UInt64, plaintext: Data)? {
            guard let raw = try? Data(contentsOf: dir.appendingPathComponent(name)), sealer.isSealed(raw) else { return nil }
            return openGen(key, raw)
        }
        // One copy in memory at a time: each may be the whole history.
        var found: [(name: String, generation: UInt64)] = []
        for name in names.sorted(by: { modified($0) > modified($1) }).prefix(limit) {
            autoreleasepool { if let o = opened(name), o.generation > 0 { found.append((name, o.generation)) } }
        }
        for f in found.sorted(by: { $0.generation > $1.generation }) {
            if let plain = autoreleasepool(invoking: { opened(f.name)?.plaintext }) { return (f.name, plain) }
        }
        return nil
    }

    /// Remove temp files of saves that never finished. Only for a device whose history is fine.
    @discardableResult
    static func removeInterruptedSaves(in dir: URL, olderThan age: TimeInterval = 24 * 3600, now: Date = Date()) -> Int {
        let fm = FileManager.default
        var n = 0
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where isInterruptedSaveName(name) {
            let u = dir.appendingPathComponent(name)
            guard let m = (try? fm.attributesOfItem(atPath: u.path)[.modificationDate]) as? Date,
                  now.timeIntervalSince(m) > age, (try? fm.removeItem(at: u)) != nil else { continue }
            n += 1
        }
        return n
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

    /// Is there a key to seal with right now? (Asking never mints one.)
    var hasKey: Bool { if case .found = keys.read() { return true }; return false }

    /// A sealed file whose key is gone, or that our key doesn't open. False whenever a later try could still
    /// succeed: the key is locked, or the file can't be read now.
    func canNeverOpen(_ url: URL) -> Bool {
        guard let raw = try? Data(contentsOf: url), sealer.isSealed(raw) else { return false }
        switch keys.read() {
        case .unavailable: return false
        case .notFound: return true
        case .found(let key): return sealer.openGen?(key, raw) == nil && sealer.open(key, raw) == nil
        }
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
        // The bytes first, then the name: after a dead battery the new name must never point at a file that
        // was still on its way (and the spare is a clone of the very same file).
        guard Self.flush(tmp) else {
            try? fm.removeItem(at: tmp)
            return false
        }
        let kept = gen ? keepBefore(url, newSize: UInt64(sealed.count), key: key) : nil
        guard rename(tmp.path, url.path) == 0 else {
            try? fm.removeItem(at: tmp)
            if let kept { try? fm.removeItem(at: kept) }   // nothing was replaced
            return false
        }
        if needsCheck { lock.lock(); verified.insert(destKey); lock.unlock() }
        // Record what landed. If this fails the file is one generation ahead of the record, which the
        // load rule accepts; the next save reuses that number.
        if gen { _ = generations?.write(sealedOnce: true, generation: nextGeneration) }
        if gen { refreshSpare(from: url) }
        afterWrite(url)
        return true
    }

    /// See `HistoryCopy`. The copy it made, if it made one. Best effort: a full disk must not stop the save.
    private func keepBefore(_ live: URL, newSize: UInt64, key: Data) -> URL? {
        let fm = FileManager.default, dir = live.deletingLastPathComponent()
        HistoryCopy.expire(in: dir)
        guard let old = ((try? fm.attributesOfItem(atPath: live.path)[.size]) as? NSNumber)?.uint64Value,
              HistoryCopy.isSuddenShrink(old: old, new: newSize), let raw = try? Data(contentsOf: live) else { return nil }
        let copy = dir.appendingPathComponent(HistoryCopy.name(owner: historyOwner, at: UInt64(Date().timeIntervalSince1970)))
        if sealer.isSealed(raw) {
            if clonefile(live.path, copy.path, 0) != 0 { try? fm.copyItem(at: live, to: copy) }
        } else if let sealed = try? sealer.seal(key, raw) {   // from before this device sealed: no readable copy stays behind
            try? sealed.write(to: copy, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        guard fm.fileExists(atPath: copy.path) else { return nil }
        afterSpare(copy)
        HistoryCopy.expire(in: dir)
        return copy
    }

    private static func flush(_ url: URL) -> Bool {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return fcntl(fd, F_BARRIERFSYNC) == 0 || fsync(fd) == 0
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

    /// Rename `url` to `haven-feed.unreadable-<stamp>-<name>` (`superseded-` when the spare takes its place)
    /// beside it. Nil if the move failed.
    private func setAside(_ url: URL, superseded: Bool = false) -> URL? {
        let stamp = Int(Date().timeIntervalSince1970)
        let dest = url.deletingLastPathComponent()
            .appendingPathComponent("haven-feed.\(superseded ? "superseded" : "unreadable")-\(stamp)-\(UUID().uuidString.prefix(8))-\(url.lastPathComponent)")
        do { try FileManager.default.moveItem(at: url, to: dest) } catch { return nil }
        return dest
    }
}
