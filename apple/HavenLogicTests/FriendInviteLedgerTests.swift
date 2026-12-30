import XCTest

/// Offline friend-invite bookkeeping: when a ticket is live, what pruning drops, which ticket an
/// approval belongs to, and the UserDefaults round trip. A mistake here either leaves a stale link
/// shared forever or drops a ticket whose acceptor is mid-handshake.
final class FriendInviteLedgerTests: XCTestCase {
    private typealias R = FriendInviteRules
    private let day: UInt64 = 24 * 3600
    private let now: UInt64 = 1_800_000_000

    private func issued(_ t: String, at: UInt64, consumed: UInt64? = nil, acceptor: String? = nil) -> FriendInviteIssued {
        FriendInviteIssued(ticket: t, issuedAt: at, consumedAt: consumed, acceptorHex: acceptor)
    }

    // MARK: Liveness

    func testIsLiveBoundaryIsInclusive() {
        let ttl = 30 * day
        XCTAssertTrue(R.isLive(now - ttl, expirySecs: ttl, now: now))
        XCTAssertFalse(R.isLive(now - ttl - 1, expirySecs: ttl, now: now))
        XCTAssertTrue(R.isLive(now, expirySecs: ttl, now: now))
    }

    func testClockMovedBackwardsCountsAsJustMinted() {
        XCTAssertTrue(R.isLive(now + 10 * day, expirySecs: day, now: now))
    }

    func testNeverExpiryIsAlwaysLive() {
        XCTAssertTrue(R.isLive(0, expirySecs: R.neverExpirySecs, now: now))
        XCTAssertEqual(R.neverExpirySecs, 100 * 365 * 24 * 3600, "~a century, still a real u64 timestamp")
    }

    func testNewestLiveSkipsConsumedAndLapsed() {
        let list = [issued("old", at: now - 40 * day),
                    issued("consumed", at: now - 1 * day, consumed: now),
                    issued("live1", at: now - 2 * day),
                    issued("live2", at: now - 1 * day)]
        XCTAssertEqual(R.newestLive(list, expirySecs: 30 * day, now: now)?.ticket, "live2")
        XCTAssertNil(R.newestLive([issued("old", at: now - 40 * day)], expirySecs: 30 * day, now: now))
        XCTAssertNil(R.newestLive([], expirySecs: 30 * day, now: now))
    }

    func testLinkExpiry() {
        let list = [issued("a", at: now - 10 * day)]
        let d = R.linkExpiry(list, expirySecs: 30 * day, now: now)
        XCTAssertEqual(d, Date(timeIntervalSince1970: TimeInterval(now - 10 * day + 30 * day)))
        XCTAssertNil(R.linkExpiry(list, expirySecs: R.neverExpirySecs, now: now), "Never has no expiry date")
        XCTAssertNil(R.linkExpiry([], expirySecs: 30 * day, now: now))
    }

    // MARK: Prune

    func testPruneDropsLapsedUnconsumedOnly() {
        var iss = [issued("lapsed", at: now - 61 * day),
                   issued("lapsedLastMonth", at: now - 40 * day),
                   issued("lapsedButConsumed", at: now - 61 * day, consumed: now - 39 * day),
                   issued("fresh", at: now - day)]
        var acc: [FriendInviteAccepted] = []
        let changed = R.prune(issued: &iss, accepted: &acc, expirySecs: 30 * day, now: now)
        XCTAssertTrue(changed)
        XCTAssertEqual(iss.map(\.ticket), ["lapsedLastMonth", "lapsedButConsumed", "fresh"],
                       "answers sent while a link was good are read for another month; a consumed one is history approvals still read")
    }

    func testPruneCapsLiveTicketsOldestFirst() {
        var iss = (0..<20).map { issued("t\($0)", at: now - UInt64(20 - $0)) }
        iss.insert(issued("consumed", at: now - 100, consumed: now - 50), at: 3)
        var acc: [FriendInviteAccepted] = []
        XCTAssertTrue(R.prune(issued: &iss, accepted: &acc, expirySecs: 30 * day, now: now))
        XCTAssertEqual(iss.filter { $0.consumedAt == nil }.count, R.maxLive)
        XCTAssertEqual(iss.filter { $0.consumedAt == nil }.first?.ticket, "t4", "oldest four unconsumed were dropped")
        XCTAssertTrue(iss.contains { $0.ticket == "consumed" })
    }

    func testPruneUnchangedReturnsFalse() {
        var iss = [issued("fresh", at: now - 5)]
        var acc: [FriendInviteAccepted] = []
        XCTAssertFalse(R.prune(issued: &iss, accepted: &acc, expirySecs: 30 * day, now: now))
    }

    func testPruneAgesAcceptances() {
        var iss: [FriendInviteIssued] = []
        var acc = [
            FriendInviteAccepted(ticket: "pending", acceptedAt: now - 2 * day, dropLanded: true, granted: false),
            FriendInviteAccepted(ticket: "grantedRecent", acceptedAt: now - 3600, dropLanded: true, granted: true),
            FriendInviteAccepted(ticket: "grantedOld", acceptedAt: now - 2 * day, dropLanded: true, granted: true),
            FriendInviteAccepted(ticket: "lapsed", acceptedAt: now - 91 * day, dropLanded: false, granted: false),
        ]
        let changed = R.prune(issued: &iss, accepted: &acc, expirySecs: 30 * day, now: now)
        XCTAssertFalse(changed, "only the issued list reports a change (it is what the store persists on)")
        XCTAssertEqual(acc.map(\.ticket), ["pending", "grantedRecent"],
                       "a granted acceptance lingers a day so a re-scan de-dups; a lapsed one goes")
    }

    // MARK: Roll / accept / approve

    func testRetireAllOnlyTouchesLiveTickets() {
        var iss = [issued("a", at: 1), issued("b", at: 2, consumed: 99)]
        R.retireAll(&iss, now: 500)
        XCTAssertEqual(iss[0].consumedAt, 500)
        XCTAssertEqual(iss[1].consumedAt, 99, "an already-consumed ticket keeps its original stamp")
    }

    func testRecordAcceptedDeDuplicates() {
        var acc: [FriendInviteAccepted] = []
        XCTAssertTrue(R.recordAccepted(&acc, ticket: "T", now: 5))
        XCTAssertFalse(R.recordAccepted(&acc, ticket: "T", now: 6), "a re-scan must not park a second drop")
        XCTAssertEqual(acc, [FriendInviteAccepted(ticket: "T", acceptedAt: 5, dropLanded: false, granted: false)])
    }

    func testOneLinkServesManyFriends() {
        var iss = [issued("link", at: now), issued("other", at: now)]
        let mum = String(repeating: "aa", count: 32), bo = String(repeating: "bb", count: 32)
        XCTAssertNotNil(R.noteGuest(&iss, ticket: "link", slot: "s1", acceptorHex: mum.uppercased(), now: now))
        XCTAssertNotNil(R.noteGuest(&iss, ticket: "link", slot: "s2", acceptorHex: bo, now: now))
        XCTAssertNotNil(R.noteGuest(&iss, ticket: "link", slot: "", acceptorHex: mum, now: now), "an older version's shared key")
        XCTAssertEqual(R.noteGuest(&iss, ticket: "link", slot: "s1", acceptorHex: mum, now: now + 9)?.seenAt, now, "seen again, recorded once")
        XCTAssertNil(R.noteGuest(&iss, ticket: "gone", slot: "s1", acceptorHex: mum, now: now))
        XCTAssertEqual(iss[0].guests?.count, 3)

        // Approving one friend answers every place they used and nobody else.
        XCTAssertEqual(R.pendingAcceptances(iss, accountHex: mum.uppercased()).map { $0.slot }, ["s1", ""])
        R.noteGranted(&iss, ticket: "link", slot: "s1", acceptorHex: mum, now: now)
        XCTAssertEqual(R.pendingAcceptances(iss, accountHex: mum).map { $0.slot }, [""])
        XCTAssertEqual(R.pendingAcceptances(iss, accountHex: mum, again: true).map { $0.slot }, ["s1", ""])
        XCTAssertEqual(R.pendingAcceptances(iss, accountHex: bo).map { $0.slot }, ["s2"])
        XCTAssertNil(iss[0].consumedAt, "the link stays good for the next friend")
        XCTAssertEqual(R.newestLive(iss.dropLast(), expirySecs: 30 * day, now: now)?.ticket, "link")

        // Replacing the link does not strand a request that already arrived.
        R.retireAll(&iss, now: now)
        XCTAssertEqual(R.pendingAcceptances(iss, accountHex: bo).map { $0.ticket }, ["link"])
    }

    func testALinkTakesNoMoreGuestsThanARelayHolds() {
        var iss = [issued("link", at: now)]
        for i in 0..<R.maxGuests { XCTAssertNotNil(R.noteGuest(&iss, ticket: "link", slot: "\(i)", acceptorHex: "a", now: now)) }
        XCTAssertNil(R.noteGuest(&iss, ticket: "link", slot: "one more", acceptorHex: "a", now: now))
        // A link that never lapses is not full for good: an answered one makes room, or a month's silence.
        R.noteGranted(&iss, ticket: "link", slot: "7", acceptorHex: "a", now: now)
        XCTAssertNotNil(R.noteGuest(&iss, ticket: "link", slot: "one more", acceptorHex: "a", now: now))
        XCTAssertNil(R.noteGuest(&iss, ticket: "link", slot: "and another", acceptorHex: "a", now: now))
        XCTAssertNotNil(R.noteGuest(&iss, ticket: "link", slot: "and another", acceptorHex: "a", now: now + 30 * day))
        XCTAssertEqual(iss[0].guests?.count, R.maxGuests)
        XCTAssertFalse(iss[0].guests!.contains { $0.slot == "7" || $0.slot == "0" })
    }

    func testAnOlderVersionsWaitingRequestIsCarriedOver() throws {
        // Exactly what the previous version wrote: no guests, no slot.
        let old = Data(#"[{"ticket":"t","issuedAt":\#(now),"acceptorHex":"AB"}]"#.utf8)
        var iss = try JSONDecoder().decode([FriendInviteIssued].self, from: old)
        var acc = try JSONDecoder().decode([FriendInviteAccepted].self, from:
            Data(#"[{"ticket":"x","acceptedAt":\#(now),"dropLanded":true,"granted":false}]"#.utf8))
        XCTAssertTrue(R.prune(issued: &iss, accepted: &acc, expirySecs: 30 * day, now: now))
        XCTAssertEqual(iss[0].guests, [FriendInviteGuest(slot: "", acceptorHex: "ab", seenAt: now)])
        XCTAssertFalse(R.prune(issued: &iss, accepted: &acc, expirySecs: 30 * day, now: now), "once")
        XCTAssertTrue(R.dueToSend(acc[0], now: now), "sent before slots existed: goes out once more in its own")
    }

    func testALapsedLinkWaitsForTheRequestOnScreen() {
        var i = issued("t", at: now - 200 * day)
        XCTAssertFalse(R.keepsLink(i, expirySecs: 30 * day, now: now))
        i.guests = [FriendInviteGuest(slot: "s", acceptorHex: "a", seenAt: now - 3 * day)]
        XCTAssertTrue(R.keepsLink(i, expirySecs: 30 * day, now: now), "approving it needs the link's secret")
        i.guests?[0].grantedAt = now
        XCTAssertFalse(R.keepsLink(i, expirySecs: 30 * day, now: now))
    }

    func testARequestIsSentUntilItLandsThenWeeklyUntilAnswered() {
        var a = FriendInviteAccepted(ticket: "t", acceptedAt: now, dropLanded: false, granted: false)
        XCTAssertTrue(R.dueToSend(a, now: now))
        a.dropLanded = true; a.landedAt = now
        XCTAssertTrue(R.dueToSend(a, now: now), "sent by an earlier version: again now, not next week")
        a.sealed = true; a.landedAt = now - 6 * day
        XCTAssertFalse(R.dueToSend(a, now: now))
        a.landedAt = now - 7 * day
        XCTAssertTrue(R.dueToSend(a, now: now))
        a.granted = true
        XCTAssertFalse(R.dueToSend(a, now: now))
    }

    func testOnlyWhatCanHaveChangedIsDownloaded() {
        let waiting = FriendInviteGuest(slot: "s", acceptorHex: "a", seenAt: now)
        let done = FriendInviteGuest(slot: "s", acceptorHex: "a", seenAt: now, grantedAt: now)
        let old = FriendInviteGuest(slot: "", acceptorHex: "a", seenAt: now)
        let nobody: (String) -> Bool = { _ in false }, onScreen: (String) -> Bool = { $0 == "a" }
        XCTAssertEqual(R.recheck(sharedGuests: nil, known: nil, onScreen: nobody), .now, "a new key")
        XCTAssertEqual(R.recheck(sharedGuests: nil, known: waiting, onScreen: onScreen), .no)
        XCTAssertEqual(R.recheck(sharedGuests: nil, known: waiting, onScreen: nobody), .now, "its approval is still to be written")
        XCTAssertEqual(R.recheck(sharedGuests: nil, known: done, onScreen: nobody), .every(day))
        XCTAssertEqual(R.recheck(sharedGuests: [], known: nil, onScreen: nobody), .now)
        XCTAssertEqual(R.recheck(sharedGuests: [old], known: nil, onScreen: onScreen), .every(600))
        XCTAssertEqual(R.recheck(sharedGuests: [done], known: nil, onScreen: nobody), .now, "a slot's guest says nothing about the shared key")
    }

    // MARK: Link value + hex

    func testLinkValue() {
        XCTAssertEqual(R.linkValue("haven-friend:abc123"), "abc123")
        XCTAssertEqual(R.linkValue("haven-friend:"), "")
        XCTAssertNil(R.linkValue("abc123"))
        XCTAssertNil(R.linkValue("Haven-Friend:abc"), "the prefix is case-sensitive")
    }

    func testHexRoundTrip() {
        let d = Data([0x00, 0x0f, 0xa5, 0xff])
        XCTAssertEqual(R.hexString(d), "000fa5ff")
        XCTAssertEqual(R.hexData("000FA5FF"), d)
        XCTAssertEqual(R.hexData(R.hexString(d)), d)
        XCTAssertEqual(R.hexData(""), Data())
    }

    func testHexDataRejectsOddAndNonHex() {
        XCTAssertNil(R.hexData("abc"))
        XCTAssertNil(R.hexData("zz"))
        XCTAssertNil(R.hexData("0g"))
    }

    // MARK: Persistence

    private func freshDefaults() -> UserDefaults {
        let name = "haven.test.friendInvites.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        addTeardownBlock { d.removePersistentDomain(forName: name) }
        return d
    }

    func testLoadDefaultsWhenEmpty() {
        let snap = R.load(from: freshDefaults(), defaultExpirySecs: 7 * day)
        XCTAssertEqual(snap, R.Snapshot(issued: [], accepted: [], expirySecs: 7 * day))
    }

    func testSaveLoadRoundTrip() {
        let d = freshDefaults()
        let iss = [issued("a", at: 5, consumed: 9, acceptor: "ab")]
        let acc = [FriendInviteAccepted(ticket: "x", acceptedAt: 3, dropLanded: true, granted: false)]
        R.save(issued: iss, accepted: acc, to: d)
        R.saveExpiry(90 * day, to: d)
        let snap = R.load(from: d, defaultExpirySecs: day)
        XCTAssertEqual(snap.issued, iss)
        XCTAssertEqual(snap.accepted, acc)
        XCTAssertEqual(snap.expirySecs, 90 * day)
    }

    func testLoadIgnoresCorruptBlobs() {
        let d = freshDefaults()
        d.set(Data("not json".utf8), forKey: R.issuedKey)
        d.set("not a number", forKey: R.expiryKey)
        let snap = R.load(from: d, defaultExpirySecs: 3)
        XCTAssertTrue(snap.issued.isEmpty)
        XCTAssertEqual(snap.expirySecs, 3)
    }
}
