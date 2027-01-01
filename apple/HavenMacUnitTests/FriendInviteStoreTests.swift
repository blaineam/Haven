import XCTest
@testable import HavenUITestHost

/// Offline friend invites, store side: minting and reusing the share link, rolling it, its expiry,
/// and what accepting a friend's ticket sets in motion (relay adoption, pending-enrollment tracking).
@MainActor
final class FriendInviteStoreTests: XCTestCase {
    private let myRelay = String(repeating: "d1", count: 32)
    private var cleanup: [String] = []

    /// What the next launch would read: the sealed file through a store of its own. It may not move anything
    /// itself, so a value the app's store never wrote down is not there.
    private func onDisk(_ key: String) -> Any? {
        SealedPrefs.personal.flush()
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return SealedPrefs(group: .personal, directory: support, legacy: .standard, vault: StateVault.shared,
                           mayMove: { false }).object(forKey: key)
    }

    override func setUp() async throws {
        _ = await Harness.feed()
        RelayMailboxStore.shared.add(circleId: "default", nodeHex: myRelay)
    }
    override func tearDown() async throws {
        let r = RelayMailboxStore.shared
        for hex in cleanup + [myRelay] { r.eraseNow(hex); r.dropErased(hex); r.unforget(hex) }
        cleanup = []
        FriendInviteStore.shared.expirySecs = friendInviteDefaultTtlSecs()
    }

    func testTheLinkIsMintedOnceReusedAndRolledOnDemand() async throws {
        let inv = FriendInviteStore.shared
        _ = inv.rollInviteLink()   // a clean slate: retire whatever earlier tests left live
        let first = try XCTUnwrap(inv.currentTicketLinkValue())
        XCTAssertEqual(inv.currentTicketLinkValue(), first, "re-opening the invite screen doesn't grow the pending set")
        let viaAsync = await inv.currentTicketLinkValueAsync()
        XCTAssertEqual(viaAsync, first, "the off-main path reuses the live ticket too")
        let t = try XCTUnwrap(FriendInviteStore.ticket(fromLinkValue: first))
        XCTAssertTrue(t.relays.contains(myRelay), "the ticket carries my relays")
        XCTAssertNil(FriendInviteStore.ticket(fromLinkValue: "not-a-ticket"))

        let rolled = try XCTUnwrap(inv.rollInviteLink())
        XCTAssertNotEqual(rolled, first, "rolling retires the old link")
        let rolledAsyncMaybe = await inv.rollInviteLinkAsync()
        let rolledAsync = try XCTUnwrap(rolledAsyncMaybe)
        XCTAssertNotEqual(rolledAsync, rolled)
        XCTAssertEqual(inv.currentTicketLinkValue(), rolledAsync)
        XCTAssertFalse(inv.issued.filter { $0.consumedAt == nil }.isEmpty)
    }

    func testTheOfflineLinkNeedsARelayToLandIn() async throws {
        let inv = FriendInviteStore.shared
        let r = RelayMailboxStore.shared
        r.eraseNow(myRelay)
        defer { r.unforget(myRelay); r.add(circleId: "default", nodeHex: myRelay) }
        if r.allRelays().isEmpty {
            XCTAssertNil(inv.rollInviteLink(), "no relay, no mailbox for an offline acceptance: the plain live link still works")
            let none = await inv.rollInviteLinkAsync()
            XCTAssertNil(none)
        }
    }

    func testTheLinkExpiryFollowsTheConfiguredLifetime() async throws {
        let inv = FriendInviteStore.shared
        inv.expirySecs = 7 * 86_400
        _ = inv.rollInviteLink()
        let expiry = try XCTUnwrap(inv.currentLinkExpiry())
        XCTAssertEqual(expiry.timeIntervalSinceNow, 7 * 86_400, accuracy: 120)
        inv.expirySecs = 90 * 86_400
        XCTAssertEqual(try XCTUnwrap(inv.currentLinkExpiry()).timeIntervalSinceNow, 90 * 86_400, accuracy: 120,
                       "changing the lifetime retroactively moves the current link's expiry")
        inv.expirySecs = FriendInviteStore.neverExpirySecs
        XCTAssertNil(inv.currentLinkExpiry(), "Never means no expiry to show")
        XCTAssertNotNil(onDisk(FriendInviteRules.expiryKey), "the chosen lifetime is persisted")
        XCTAssertNil(UserDefaults.standard.object(forKey: FriendInviteRules.expiryKey), "sealed, not left in the preferences")
    }

    /// The lane end to end on the inviter's side, minus the relay: a friend's request in its own slot
    /// is matched to my link, and only my genuine approval opens on theirs.
    func testAFriendsSlotIsReadBackByTheLinkThatMadeIt() throws {
        let me = Peer(byte: 0x51, name: "Me"), now = UInt64(Date().timeIntervalSince1970)
        let ticket = try friendInviteIssue(accountBundle: me.bundle, issuedAt: now, relays: [myRelay], deviceHints: [])
        let text = try friendTicketEncode(ticket: ticket)
        let slot = friendInviteNewSlot()
        let mine = try friendInviteSlotTicket(ticket: ticket, slot: slot)
        let expires = friendInviteBlobExpires(now: now)
        let drop = try friendInviteBuildSlotDrop(ticket: ticket, slot: slot, expires: expires, payload: Data("hello".utf8))
        let key = try friendInviteDropKey(ticket: mine)
        let a = try XCTUnwrap(me.engine.friendInviteOpenAnswer(tickets: ["junk", text], key: key, blob: drop, now: now))
        XCTAssertEqual(a.ticketIndex, 1); XCTAssertEqual(a.slot, slot); XCTAssertEqual(a.payload, Data("hello".utf8))
        XCTAssertNil(me.engine.friendInviteOpenAnswer(tickets: [], key: key, blob: drop, now: now))
        XCTAssertNil(Peer(byte: 0x91, name: "Another").engine.friendInviteOpenAnswer(tickets: [text], key: key, blob: drop, now: now), "the link is not enough")
        let grant = try friendInviteBuildGrant(ticket: mine, expires: expires, payload: Data("yes".utf8))
        XCTAssertEqual(try friendInviteOpenGrant(ticket: mine, blob: grant, now: now), Data("yes".utf8))
        XCTAssertThrowsError(try friendInviteOpenGrant(ticket: ticket, blob: grant, now: now))
    }

    func testARequestIsKeptAndAnIgnoredOneStaysAway() {
        let c = ConnectionsStore.shared
        let hex = String(repeating: "e7", count: 32)
        defer { c.removePending(hex); c.clearIgnored(hex) }
        let req = ConnectionRequest(idHex: hex, name: "Pest", bundle: Data([1, 2]), safetyWords: ["a", "b"])
        c.addPending(req)
        c.addPending(req)
        XCTAssertEqual(c.pending.filter { $0.idHex == hex }.count, 1)
        let saved = (onDisk("haven.connectionRequests") as? Data)
            .flatMap { try? JSONDecoder().decode([ConnectionRequest].self, from: $0) } ?? []
        XCTAssertTrue(saved.contains(req), "still there the next time the app opens")
        XCTAssertNil(UserDefaults.standard.object(forKey: "haven.connectionRequests"), "sealed, not left in the preferences")
        c.ignore(hex)
        XCTAssertFalse(c.isPending(hex))
        c.addPending(req)
        XCTAssertFalse(c.isPending(hex), "their app repeating its hello does not bring it back")
        c.clearIgnored(hex)
        c.addPending(req)
        XCTAssertTrue(c.isPending(hex))
    }

    func testAcceptingAFriendsTicketAdoptsTheirRelaysAndExpectsToBeRefusedAtFirst() async throws {
        let inv = FriendInviteStore.shared
        let inviter = Peer(byte: 0x31, name: "Inviter")
        let theirRelay = String(repeating: "d7", count: 32)
        cleanup.append(theirRelay)
        let ticket = try friendInviteIssue(accountBundle: inviter.bundle, issuedAt: UInt64(Date().timeIntervalSince1970),
                                           relays: [theirRelay], deviceHints: [Data(repeating: 0x42, count: 32)])
        let text = try friendTicketEncode(ticket: ticket)
        let link = String(text.dropFirst("haven-friend:".count))
        let before = inv.accepted.count

        inv.acceptTicket(linkValue: link)
        XCTAssertEqual(inv.accepted.count, before + 1)
        XCTAssertFalse(inv.accepted.last!.dropLanded, "the drop is parked later, by the poll pass")
        XCTAssertEqual(inv.accepted.last!.slot?.count, 64, "in a slot of my own")
        XCTAssertTrue(RelayMailboxStore.shared.relays(forCircle: "default").contains(theirRelay),
                      "their relays are polled from the start so their first posts arrive in seconds")
        XCTAssertTrue(RelayEnrollment.isTracked(theirRelay), "…and their 403s ride the short flat retry until they enroll us")

        inv.acceptTicket(linkValue: link)
        XCTAssertEqual(inv.accepted.count, before + 1, "accepting the same ticket twice records it once")
        inv.acceptTicket(linkValue: "garbage")
        XCTAssertEqual(inv.accepted.count, before + 1)

        // Approving someone who never used one of my tickets writes no grant.
        let issuedBefore = inv.issued
        inv.noteApproved(accountHex: inviter.hex)
        XCTAssertEqual(inv.issued, issuedBefore)
        await inv.tick()   // a pass with nothing deliverable offline is harmless
    }
}
