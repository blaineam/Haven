import XCTest
@testable import HavenUITestHost

/// The relay emoji-pack cache as a state machine: accept, reject-keeps-last-good, image mismatch,
/// removal, pinning and the QA dump shape. The core's signature check and the relay HTTP are
/// replaced by fakes — what is under test is what the CLIENT does with their answers.
@MainActor
final class RelayEmojiPacksTests: XCTestCase {
    private let relay = String(repeating: "ab", count: 32)
    private let pid = "0123456789abcdef"
    private var dir: URL!
    private var defaults: UserDefaults!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("emoji-packs-\(UUID().uuidString)")
        defaults = UserDefaults(suiteName: "emoji-packs-\(UUID().uuidString)")!
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func ffiEntry(_ name: String, ref: String, animated: Bool = false, pack: String? = nil) -> CircleEmojiFfi {
        CircleEmojiFfi(name: name, contentRef: ref, animated: animated, w: 32, h: 32, bytes: 64, author: pack ?? pid,
                       token: EmojiToken.make(name: name, ref: ref) ?? "")
    }
    /// A manifest the fake verifier understands: `ok:<rev>:<name>=<ref>,…`; anything else is "tampered".
    private func manifest(rev: UInt64, _ entries: [(String, String)]) -> Data {
        Data("ok:\(rev):\(entries.map { "\($0.0)=\($0.1)" }.joined(separator: ","))".utf8)
    }
    private func makePacks(imageGood: @escaping (Data, String) -> Bool = { d, ref in String(decoding: d, as: UTF8.self) == "bytes-of-\(ref)" }) -> RelayEmojiPacks {
        let p = RelayEmojiPacks(dir: dir, defaults: defaults, publishes: false)
        p.verify = { json, id in
            let parts = String(decoding: json, as: UTF8.self).split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3, parts[0] == "ok", let rev = UInt64(parts[1]) else { throw NSError(domain: "bad", code: 1) }
            let entries = parts[2].split(separator: ",").map { kv -> CircleEmojiFfi in
                let a = kv.split(separator: "=").map(String.init); return self.ffiEntry(a[0], ref: a[1], pack: id)
            }
            return RelayEmojiPackFfi(name: "Team", rev: rev, entries: entries)
        }
        p.imageMatches = imageGood
        return p
    }
    private let refA = "aaaaaaaa" + String(repeating: "1", count: 56)
    private let refB = "bbbbbbbb" + String(repeating: "2", count: 56)

    func testAcceptReplacesAndPinsTheFirstPack() {
        let p = makePacks()
        XCTAssertEqual(p.ingest(relay: relay, relayName: "Home", packId: pid, manifest: manifest(rev: 1, [("party", refA)])), .accepted)
        XCTAssertEqual(p.packs.count, 1)
        let pack = p.packs[0]
        XCTAssertEqual(pack.rev, 1); XCTAssertTrue(pack.verified); XCTAssertEqual(pack.rejected, 0); XCTAssertTrue(pack.trusted)
        XCTAssertEqual(pack.entries.map(\.name), ["party"])
        XCTAssertEqual(pack.entries.first?.packId, pid)
        XCTAssertEqual(pack.relayName, "Home")
        // The same manifest again changes nothing; a newer one replaces.
        XCTAssertEqual(p.ingest(relay: relay, relayName: "Home", packId: pid, manifest: manifest(rev: 1, [("party", refA)])), .unchanged)
        XCTAssertEqual(p.ingest(relay: relay, relayName: "Home", packId: pid, manifest: manifest(rev: 2, [("party", refA), ("ship", refB)])), .accepted)
        XCTAssertEqual(p.packs[0].entries.map(\.name).sorted(), ["party", "ship"])
        XCTAssertEqual(p.packs[0].rev, 2)
    }

    func testATamperedManifestIsRefusedAndTheLastGoodPackStays() {
        let p = makePacks()
        p.ingest(relay: relay, relayName: "Home", packId: pid, manifest: manifest(rev: 3, [("party", refA)]))
        XCTAssertEqual(p.ingest(relay: relay, relayName: "Home", packId: pid, manifest: Data("tampered".utf8)), .rejected)
        var pack = p.packs[0]
        XCTAssertFalse(pack.verified, "the latest fetch did not verify")
        XCTAssertEqual(pack.rejected, 1)
        XCTAssertEqual(pack.rev, 3, "rev is the last good one")
        XCTAssertEqual(pack.entries.map(\.name), ["party"], "entries are the last good ones")
        p.ingest(relay: relay, relayName: "Home", packId: pid, manifest: Data("tampered again".utf8))
        XCTAssertEqual(p.packs[0].rejected, 2)
        // A good manifest restores `verified`; the refusal count is "since launch" and stays.
        XCTAssertEqual(p.ingest(relay: relay, relayName: "Home", packId: pid, manifest: manifest(rev: 4, [("party", refA)])), .accepted)
        pack = p.packs[0]
        XCTAssertTrue(pack.verified); XCTAssertEqual(pack.rejected, 2); XCTAssertEqual(pack.rev, 4)
    }

    func testAReplayedOlderRevisionIsRefused() {
        let p = makePacks()
        p.ingest(relay: relay, relayName: "Home", packId: pid, manifest: manifest(rev: 5, [("party", refA), ("ship", refB)]))
        XCTAssertEqual(p.ingest(relay: relay, relayName: "Home", packId: pid, manifest: manifest(rev: 4, [("party", refA)])), .rejected)
        XCTAssertEqual(p.packs[0].entries.count, 2)
        XCTAssertEqual(p.packs[0].rev, 5)
    }

    func testARejectedFirstFetchLeavesNothingUsable() {
        let p = makePacks()
        XCTAssertEqual(p.ingest(relay: relay, relayName: "Home", packId: pid, manifest: Data("tampered".utf8)), .rejected)
        XCTAssertEqual(p.packs.count, 1)
        XCTAssertTrue(p.packs[0].entries.isEmpty)
        XCTAssertFalse(p.packs[0].verified)
        XCTAssertFalse(p.packs[0].trusted)
        XCTAssertEqual(p.packs[0].rejected, 1)
    }

    func testAnImageThatFailsItsHashIsNeverDrawn() throws {
        let p = makePacks()
        p.ingest(relay: relay, relayName: "Home", packId: pid, manifest: manifest(rev: 1, [("party", refA)]))
        let entry = p.packs[0].entries[0]
        XCTAssertNil(p.localPath(for: entry), "no image yet")
        XCTAssertFalse(p.ingestImage(relay: relay, packId: pid, ref: refA, data: Data("wrong bytes".utf8)), "hash mismatch")
        XCTAssertNil(p.localPath(for: entry))
        XCTAssertFalse(p.packs[0].imageOK.contains(refA))
        XCTAssertFalse(p.qaDump()[0]["entries"].flatMap { ($0 as? [[String: Any]])?.first?["image_ok"] as? Bool } ?? true)
        // The right bytes count.
        XCTAssertTrue(p.ingestImage(relay: relay, packId: pid, ref: refA, data: Data("bytes-of-\(refA)".utf8)))
        let path = try XCTUnwrap(p.localPath(for: entry))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        // A ref the manifest never named is refused outright.
        XCTAssertFalse(p.ingestImage(relay: relay, packId: pid, ref: refB, data: Data("bytes-of-\(refB)".utf8)))
    }

    func testAnEntryTheOperatorRemovesLosesItsCachedImage() throws {
        let p = makePacks()
        p.ingest(relay: relay, relayName: "Home", packId: pid, manifest: manifest(rev: 1, [("party", refA), ("ship", refB)]))
        p.ingestImage(relay: relay, packId: pid, ref: refA, data: Data("bytes-of-\(refA)".utf8))
        p.ingestImage(relay: relay, packId: pid, ref: refB, data: Data("bytes-of-\(refB)".utf8))
        let gone = p.packs[0].entries.first { $0.name == "ship" }!
        let path = try XCTUnwrap(p.localPath(for: gone))
        p.ingest(relay: relay, relayName: "Home", packId: pid, manifest: manifest(rev: 2, [("party", refA)]))
        XCTAssertEqual(p.packs[0].entries.map(\.name), ["party"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "its image is deleted")
        XCTAssertFalse(p.packs[0].imageOK.contains(refB))
        XCTAssertTrue(p.packs[0].imageOK.contains(refA), "the other image is untouched")
    }

    func testRefreshFetchesIndexManifestAndImagesAndHonoursRemoval() async throws {
        let p = makePacks()
        var served: [String: Data] = [
            "haven/emoji/index": Data(#"{"packs":["\#(pid)"]}"#.utf8),
            "haven/emoji/\(pid)": manifest(rev: 1, [("party", refA)]),
            "haven/emoji/\(pid).img/\(refA)": Data("bytes-of-\(refA)".utf8),
        ]
        var asked: [String] = []
        p.fetch = { _, token, key in asked.append("\(token):\(key)"); return served[key] }
        p.relaySource = { [relay] in [(relay, "Home", ["http://relay.test"], "tok")] }
        await p.refresh()
        try await Task.sleep(nanoseconds: 300_000_000)        // the image fetch is its own task
        XCTAssertEqual(p.packs.count, 1)
        XCTAssertTrue(asked.contains("tok:haven/emoji/index"), "asked through the relay's signed GET with its token")
        XCTAssertTrue(p.packs[0].imageOK.contains(refA), "the image was fetched and verified")
        XCTAssertNotNil(p.localPath(for: p.packs[0].entries[0]))

        // A tampered manifest: refused, last good kept, image still fine.
        served["haven/emoji/\(pid)"] = Data("tampered".utf8)
        await p.refresh()
        XCTAssertEqual(p.packs[0].rejected, 1)
        XCTAssertFalse(p.packs[0].verified)
        XCTAssertEqual(p.packs[0].entries.map(\.name), ["party"])

        // The operator removes the pack: the index stops listing it.
        let path = try XCTUnwrap(p.localPath(for: p.packs[0].entries[0]))
        served["haven/emoji/index"] = Data(#"{"packs":[]}"#.utf8)
        await p.refresh()
        XCTAssertTrue(p.packs.isEmpty, "removal reaches the client")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "and its cached images go with it")

        // A relay that is unreachable changes nothing.
        served["haven/emoji/index"] = Data(#"{"packs":["\#(pid)"]}"#.utf8)
        served["haven/emoji/\(pid)"] = manifest(rev: 2, [("party", refA)])
        await p.refresh()
        XCTAssertEqual(p.packs.count, 1)
        p.fetch = { _, _, _ in nil }
        await p.refresh()
        XCTAssertEqual(p.packs.count, 1, "no answer is not a removal")
    }

    func testASecondPackIdFromTheSameRelayWaitsForTrust() {
        let p = makePacks()
        let other = "fedcba9876543210"
        p.ingest(relay: relay, relayName: "Home", packId: pid, manifest: manifest(rev: 1, [("party", refA)]))
        p.ingest(relay: relay, relayName: "Home", packId: other, manifest: manifest(rev: 1, [("evil", refB)]))
        XCTAssertTrue(p.packs.first { $0.packId == pid }!.trusted, "the first pack id is pinned")
        XCTAssertFalse(p.packs.first { $0.packId == other }!.trusted, "a later one is shown, not trusted")
        p.trust(other)
        XCTAssertTrue(p.packs.first { $0.packId == other }!.trusted)
        // The pin survives a relaunch.
        let again = RelayEmojiPacks(dir: dir, defaults: defaults, publishes: false, verify: p.verify)
        XCTAssertEqual(again.packs.count, 2, "verified manifests are cached on disk")
        XCTAssertTrue(again.packs.allSatisfy(\.trusted))
        XCTAssertTrue(again.packs.allSatisfy { $0.rejected == 0 }, "rejections count since launch")
    }

    func testTheQaDumpShape() {
        let p = makePacks()
        p.ingest(relay: relay, relayName: "Home", packId: pid, manifest: manifest(rev: 7, [("party", refA)]))
        p.ingest(relay: relay, relayName: "Home", packId: pid, manifest: Data("tampered".utf8))
        let d = p.qaDump()
        XCTAssertEqual(d.count, 1)
        XCTAssertEqual(d[0]["relay"] as? String, relay)
        XCTAssertEqual(d[0]["id"] as? String, pid)
        XCTAssertEqual(d[0]["name"] as? String, "Team")
        XCTAssertEqual(d[0]["rev"] as? Int, 7)
        XCTAssertEqual(d[0]["verified"] as? Bool, false)
        XCTAssertEqual(d[0]["rejected"] as? Int, 1)
        let e = (d[0]["entries"] as? [[String: Any]])?.first
        XCTAssertEqual(e?["name"] as? String, "party")
        XCTAssertEqual(e?["ref"] as? String, refA)
        XCTAssertEqual(e?["animated"] as? Bool, false)
        XCTAssertEqual(e?["image_ok"] as? Bool, false)
        p.wipe()
        XCTAssertTrue(p.qaDump().isEmpty)
    }

    func testRelayPackEmojiResolveLikeCircleOnes() async throws {
        // The singleton's publish path: a trusted pack's entries join the store's available set.
        let store = CustomEmojiStore.shared
        store.wipe()
        let shared = RelayEmojiPacks(dir: dir, defaults: defaults, publishes: true)
        shared.verify = makePacks().verify
        shared.imageMatches = { _, _ in true }
        shared.ingest(relay: relay, relayName: "Home", packId: pid, manifest: manifest(rev: 1, [("party", refA)]))
        XCTAssertEqual(store.available(circleId: "any").map(\.name), ["party"])
        XCTAssertNotNil(store.resolve(name: "party", ref8: "aaaaaaaa", circleId: "any"))
        XCTAssertEqual(store.rewrite("hi :party:", circleId: "any"), "hi :party#aaaaaaaa:", "typed :name: works for relay-pack emoji too")
        shared.wipe()
        XCTAssertTrue(store.available(circleId: "any").isEmpty)
    }
}
