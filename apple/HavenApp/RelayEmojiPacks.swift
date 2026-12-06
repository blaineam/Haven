import Foundation
import SwiftUI

/// Relay-wide emoji packs (docs/GIFS-AND-CUSTOM-EMOJI.md ▸ "Relay packs"). A relay's operator curates
/// signed packs; members read them. The relay serves them read-only to anyone it serves, over the SAME
/// signed relay GET the media path uses (`SharedStore.relayGet` → `httpGet`: a request signed by this
/// device's key, never a raw bearer):
///
///   `haven/emoji/index`            → `{"packs":["<id>"]}`
///   `haven/emoji/<id>`             → signed manifest (verified by the core: `emojiVerifyRelayPack`)
///   `haven/emoji/<id>.img/<ref>`   → the image bytes, public and unsealed; `<ref>` is their BLAKE3 hex
///                                    (checked by the core: `emojiImageMatches`) before they are drawn
///
/// The state machine, per (relay, pack):
///
/// * **accept** — a manifest that verifies and is not older than what we hold replaces it. Entries that
///   vanished are dropped, along with their cached images (that is how an operator's removal reaches us).
/// * **reject keeps last good** — a manifest that fails verification (tampered, wrong pack id) bumps
///   `rejected` and changes nothing else: the entries and `rev` stay the last good pack. A manifest with an
///   OLDER `rev` than the one held is a replay and is refused the same way.
/// * **image mismatch** — an image whose bytes don't hash to the manifest's `ref` is never written and
///   never drawn; its entry stays `image_ok == false`.
/// * **removal** — a pack the relay's index stops listing is dropped.
///
/// The first pack id a relay shows is pinned (trusted); a different id later is listed as "new" and not
/// used until the person trusts it. Everything verified is cached on disk so tokens resolve offline.
@MainActor
final class RelayEmojiPacks: ObservableObject {
    static let shared = RelayEmojiPacks(dir: RelayEmojiPacks.defaultDir, defaults: .standard, publishes: true)

    /// One pack as one relay serves it.
    struct Pack: Identifiable, Equatable {
        var id: String { "\(relay)/\(packId)" }
        let relay: String              // relay node hex
        var relayName: String
        let packId: String             // fingerprint of the pack's signing key
        var name: String
        var rev: UInt64
        var entries: [EmojiSetEntry]
        var verified: Bool             // the LATEST fetched manifest passed verification
        var rejected: Int              // manifests refused since launch
        var trusted: Bool
        var imageOK: Set<String>       // refs whose bytes hashed to the ref
    }

    @Published private(set) var packs: [Pack] = []

    // Injected so the state machine is testable without a relay.
    var fetch: (_ base: String, _ token: String, _ key: String) async -> Data? = { await SharedStore.relayGet(base: $0, token: $1, key: $2) }
    var verify: (_ json: Data, _ id: String) throws -> RelayEmojiPackFfi = { try emojiVerifyRelayPack(json: $0, expectedId: $1) }
    var imageMatches: (_ bytes: Data, _ ref: String) -> Bool = { emojiImageMatches(bytes: $0, contentRef: $1) }
    /// The relays to ask: (node hex, display name, urls, token). Defaults to the relays the media path uses.
    var relaySource: () -> [(hex: String, name: String, urls: [String], token: String)] = {
        RelayMailboxStore.shared.entries.values.compactMap { e in
            guard e.active, !e.isS3, let http = RelayMailboxStore.shared.httpInterface(e.hex) else { return nil }
            return (e.hex, e.name, http.urls, http.token)
        }
    }

    static let refreshInterval: TimeInterval = 15 * 60
    static var defaultDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("haven-emoji-packs", isDirectory: true)
    }

    private let dir: URL
    private let defaults: UserDefaults
    private let publishes: Bool
    private let trustKey = "haven.emoji.packs.trusted"          // [relayHex: [packId]]
    private var pinned: [String: [String]]
    private var lastRefresh: Date?
    private var inFlight = false
    private var downloading = Set<String>()
    /// (relay, pack) → where it was found, for image fetches.
    private var origin: [String: (base: String, token: String)] = [:]
    /// Manifests refused since launch, per "relay/pack" — survives a pack being dropped and re-adopted.
    private var rejections: [String: Int] = [:]

    init(dir: URL, defaults: UserDefaults, publishes: Bool,
         verify: ((Data, String) throws -> RelayEmojiPackFfi)? = nil) {
        self.dir = dir
        self.defaults = defaults
        self.publishes = publishes
        if let verify { self.verify = verify }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        pinned = (defaults.dictionary(forKey: trustKey) as? [String: [String]]) ?? [:]
        loadCache()
    }

    // MARK: paths

    private func packDir(_ packId: String) -> URL {
        let safe = packId.filter { $0.isHexDigit }
        let d = dir.appendingPathComponent(safe, isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private func imageURL(_ packId: String, _ ref: String) -> URL {
        packDir(packId).appendingPathComponent(ref.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
    }
    private func manifestURL(relay: String, packId: String) -> URL {
        dir.appendingPathComponent("\(relay.filter { $0.isHexDigit })_\(packId.filter { $0.isHexDigit }).json")
    }

    /// Where an entry's image lives (or will live) on disk; also kicks off its fetch.
    func expectedPath(for e: EmojiSetEntry) -> String? {
        guard let id = e.packId else { return nil }
        ensureImage(e)
        return imageURL(id, e.ref).path
    }

    /// Path only when the image's bytes have been verified against its ref — a failing image is never drawn.
    func localPath(for e: EmojiSetEntry) -> String? {
        guard let id = e.packId, isImageOK(packId: id, ref: e.ref) else { return nil }
        return imageURL(id, e.ref).path
    }

    private func isImageOK(packId: String, ref: String) -> Bool {
        packs.contains { $0.packId == packId && $0.imageOK.contains(ref) }
    }

    // MARK: refresh

    func refreshIfStale(force: Bool = false) {
        if !force, let t = lastRefresh, Date().timeIntervalSince(t) < Self.refreshInterval { return }
        guard !inFlight else { return }
        inFlight = true
        lastRefresh = Date()
        Task { @MainActor in
            await refresh()
            inFlight = false
        }
    }

    /// Fetch every relay's index and manifests now (the QA driver's `relay_emoji_refresh`, and the poll).
    func refresh() async {
        for r in relaySource() {
            var base = "", indexData: Data?
            for u in r.urls {
                if let d = await fetch(u, r.token, "haven/emoji/index") { indexData = d; base = u; break }
            }
            guard let indexData, let idx = try? JSONSerialization.jsonObject(with: indexData) as? [String: Any],
                  let ids = (idx["packs"] as? [String])?.filter({ $0.count <= 64 && !$0.isEmpty && $0.allSatisfy(\.isHexDigit) })
            else { continue }
            // Removal: a pack this relay used to list and no longer does.
            for gone in packs where gone.relay == r.hex && !ids.contains(gone.packId) { drop(relay: r.hex, packId: gone.packId) }
            for id in ids.prefix(8) {
                origin["\(r.hex)/\(id)"] = (base, r.token)
                guard let manifest = await fetch(base, r.token, "haven/emoji/\(id)") else { continue }
                _ = ingest(relay: r.hex, relayName: r.name, packId: id, manifest: manifest)
            }
        }
        publish()
        // Fetch what the entries name.
        for p in packs where p.trusted { for e in p.entries { ensureImage(e) } }
    }

    // MARK: the state machine

    enum Outcome: Equatable { case accepted, unchanged, rejected }

    /// Apply one fetched manifest. Pure bookkeeping + disk; no network.
    @discardableResult
    func ingest(relay: String, relayName: String, packId: String, manifest: Data) -> Outcome {
        let key = "\(relay)/\(packId)"
        let idx = packs.firstIndex { $0.relay == relay && $0.packId == packId }
        func reject() -> Outcome {
            rejections[key, default: 0] += 1
            if let i = idx {
                packs[i].verified = false
                packs[i].rejected = rejections[key] ?? 0
            } else {
                // Never had a good one: an empty placeholder so the refusal is visible, nothing usable.
                packs.append(Pack(relay: relay, relayName: relayName, packId: packId, name: "", rev: 0, entries: [],
                                  verified: false, rejected: rejections[key] ?? 1, trusted: false, imageOK: []))
            }
            publish()
            return .rejected
        }
        guard let v = try? verify(manifest, packId) else { return reject() }
        if let i = idx, v.rev < packs[i].rev { return reject() }                        // a replayed older pack
        let entries = v.entries.map { Self.entry($0, packId: packId) }
        let trusted = pinnedTrust(relay: relay, packId: packId)
        try? manifest.write(to: manifestURL(relay: relay, packId: packId), options: .atomic)
        if let i = idx, packs[i].rev == v.rev, packs[i].entries == entries, packs[i].verified, packs[i].trusted == trusted { return .unchanged }
        var ok = idx.map { packs[$0].imageOK } ?? []
        // Entries (and their cached images) that vanished.
        let keepRefs = Set(entries.map(\.ref))
        if let i = idx {
            for old in packs[i].entries where !keepRefs.contains(old.ref) { try? FileManager.default.removeItem(at: imageURL(packId, old.ref)) }
        }
        ok = ok.filter { keepRefs.contains($0) }
        // Images already on disk from an earlier fetch are verified once more before they count; one
        // that no longer matches its ref is deleted, never drawn.
        for e in entries where !ok.contains(e.ref) {
            let u = imageURL(packId, e.ref)
            guard let d = try? Data(contentsOf: u) else { continue }
            if imageMatches(d, e.ref) { ok.insert(e.ref) } else { try? FileManager.default.removeItem(at: u) }
        }
        let new = Pack(relay: relay, relayName: relayName.isEmpty ? (idx.map { packs[$0].relayName } ?? "") : relayName,
                       packId: packId, name: v.name, rev: v.rev, entries: entries, verified: true,
                       rejected: rejections[key] ?? 0, trusted: trusted, imageOK: ok)
        if let i = idx { packs[i] = new } else { packs.append(new) }
        packs.sort { ($0.name, $0.relay) < ($1.name, $1.relay) }
        publish()
        return .accepted
    }

    /// An image arrived: it counts only if its bytes hash to the manifest's ref.
    @discardableResult
    func ingestImage(relay: String, packId: String, ref: String, data: Data) -> Bool {
        guard data.count <= EmojiLimits.emojiAnimatedBytes, imageMatches(data, ref),
              let i = packs.firstIndex(where: { $0.relay == relay && $0.packId == packId }),
              packs[i].entries.contains(where: { $0.ref == ref }) else { return false }
        try? data.write(to: imageURL(packId, ref), options: .atomic)
        packs[i].imageOK.insert(ref)
        MediaArrivals.shared.note("relay:\(packId):\(ref)")
        publish()
        return true
    }

    private func drop(relay: String, packId: String) {
        guard let i = packs.firstIndex(where: { $0.relay == relay && $0.packId == packId }) else { return }
        for e in packs[i].entries { try? FileManager.default.removeItem(at: imageURL(packId, e.ref)) }
        try? FileManager.default.removeItem(at: manifestURL(relay: relay, packId: packId))
        packs.remove(at: i)
        if !packs.contains(where: { $0.packId == packId }) { try? FileManager.default.removeItem(at: packDir(packId)) }
        publish()
    }

    // MARK: trust

    /// The first pack id a relay shows is pinned; later ids wait for the person.
    private func pinnedTrust(relay: String, packId: String) -> Bool {
        var l = pinned[relay] ?? []
        if l.isEmpty || l.contains(packId) {
            if !l.contains(packId) { l.append(packId); pinned[relay] = l; defaults.set(pinned, forKey: trustKey) }
            return true
        }
        return false
    }

    /// Trust a pack a relay started offering after its first.
    func trust(_ packId: String) {
        for i in packs.indices where packs[i].packId == packId {
            packs[i].trusted = true
            var l = pinned[packs[i].relay] ?? []
            if !l.contains(packId) { l.append(packId); pinned[packs[i].relay] = l }
        }
        defaults.set(pinned, forKey: trustKey)
        publish()
        for p in packs where p.packId == packId { for e in p.entries { ensureImage(e) } }
    }

    private func publish() {
        guard publishes else { return }
        var seen = Set<String>()
        let usable = packs.filter(\.trusted).flatMap { $0.entries }.filter { seen.insert("\($0.packId ?? ""):\($0.name):\($0.ref)").inserted }
        CustomEmojiStore.shared.setRelayEntries(usable)
    }

    private static func entry(_ e: CircleEmojiFfi, packId: String) -> EmojiSetEntry {
        EmojiSetEntry(name: e.name, ref: e.contentRef, animated: e.animated, width: Int(e.w), height: Int(e.h),
                      bytes: Int(e.bytes), author: e.author, token: e.token, packId: packId)
    }

    // MARK: cache

    /// Re-verify what's on disk at launch so tokens resolve with no network.
    private func loadCache() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for f in files where f.pathExtension == "json" {
            let parts = f.deletingPathExtension().lastPathComponent.split(separator: "_").map(String.init)
            guard parts.count == 2, let data = try? Data(contentsOf: f) else { continue }
            _ = ingest(relay: parts[0], relayName: "", packId: parts[1], manifest: data)
        }
        rejections.removeAll()                       // "since launch": a cache that fails to re-verify isn't a relay's fault
        for i in packs.indices { packs[i].rejected = 0 }
    }

    // MARK: images

    /// Fetch + verify one entry's image if it isn't verified yet. Cheap to call repeatedly.
    func ensureImage(_ e: EmojiSetEntry) {
        guard let id = e.packId, !isImageOK(packId: id, ref: e.ref),
              let p = packs.first(where: { $0.packId == id && $0.entries.contains { $0.ref == e.ref } }),
              let o = origin["\(p.relay)/\(id)"], downloading.insert("\(id)/\(e.ref)").inserted else { return }
        let ref = e.ref, relay = p.relay
        Task { @MainActor in
            defer { downloading.remove("\(id)/\(ref)") }
            guard let data = await fetch(o.base, o.token, "haven/emoji/\(id).img/\(ref)") else { return }
            ingestImage(relay: relay, packId: id, ref: ref, data: data)
        }
    }

    // MARK: QA

    /// The dump's `emoji.relay_packs` (docs/GIFS-AND-CUSTOM-EMOJI.md ▸ Soren QA coverage).
    func qaDump() -> [[String: Any]] {
        packs.map { p in
            ["relay": p.relay, "id": p.packId, "name": p.name, "rev": Int(p.rev), "verified": p.verified, "rejected": p.rejected,
             "entries": p.entries.map { ["name": $0.name, "ref": $0.ref, "animated": $0.animated, "image_ok": p.imageOK.contains($0.ref)] as [String: Any] },
            ] as [String: Any]
        }
    }

    func wipe() {
        packs = []
        pinned = [:]; rejections = [:]; origin = [:]
        defaults.removeObject(forKey: trustKey)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if publishes { CustomEmojiStore.shared.setRelayEntries([]) }
    }
}
