import Foundation

/// Offline friend invites (`docs/OFFLINE-FRIEND-INVITES.md`): persisted ticket state + the relay
/// I/O for the token-keyed drop/grant handshake, so adding a friend needs NO simultaneous-online
/// window.
///
/// Inviter: share links carry a `?t=` ticket (one-time secret + this device's relays + dial
/// hints). The mailbox pass polls `haven/invite/<my-acct>/` on my relays; every parked acceptance
/// that answers one of my links feeds the NORMAL connection-request prompt (`handleHello`
/// — the drop payload IS the acceptor's hello). Approving writes the reply hello under that
/// friend's grant key; the link stays good for the next friend.
///
/// Acceptor: accepting persists the ticket and a SLOT of my own, parks my hello there on the
/// INVITER's relays (retried until landed, repeated weekly — relays come from the ticket, the exact
/// field the plain link was missing), then polls my grant key; the grant is the inviter's hello, ingested through
/// the normal path, plus `adoptBootstrapRelays(ticket.relays)` so real sync (keys, history,
/// relay entries) flows through the standard mailbox machinery from there.
///
/// The live handshake lanes are untouched and still win when both sides are online — everything
/// here is the durable fallback. A request is sealed to the link's owner, not to the link, because a
/// link may be published; the relay stays blind either way.
@MainActor
final class FriendInviteStore: ObservableObject {
    static let shared = FriendInviteStore()

    typealias Issued = FriendInviteIssued
    typealias Accepted = FriendInviteAccepted

    @Published private(set) var issued: [Issued] = []
    @Published private(set) var accepted: [Accepted] = []

    private var ticking = false

    /// "Never expire" sentinel (~a century). A real u64 timestamp, so the sealed blob's `expires`
    /// field and the relay's `expires > now` check both stay valid — the link simply never lapses.
    static let neverExpirySecs: UInt64 = FriendInviteRules.neverExpirySecs

    /// How long a freshly-minted invite link stays valid. User-configurable (Settings ▸ invite):
    /// 7d / 30d / 90d / 1yr / Never. Applied consistently to both the reuse/prune "is it still
    /// live" check AND the sealed blob's expiry, so changing it retroactively extends or shortens
    /// the CURRENT link (e.g. "Never" makes the link you're already sharing permanent). The link
    /// is otherwise stable — reused until it lapses or you roll it by hand; it never auto-rotates.
    @Published var expirySecs: UInt64 {
        didSet { if expirySecs != oldValue { FriendInviteRules.saveExpiry(expirySecs, to: SealedPrefs.personal) } }
    }

    private init() {
        let snap = FriendInviteRules.load(from: SealedPrefs.personal, defaultExpirySecs: friendInviteDefaultTtlSecs())   // 30 days
        expirySecs = snap.expirySecs
        issued = snap.issued
        accepted = snap.accepted
    }

    private func save() {
        FriendInviteRules.save(issued: issued, accepted: accepted, to: SealedPrefs.personal)
    }

    func reload() {
        let snap = FriendInviteRules.load(from: SealedPrefs.personal, defaultExpirySecs: friendInviteDefaultTtlSecs())
        expirySecs = snap.expirySecs
        issued = snap.issued
        accepted = snap.accepted
    }

    private static func now() -> UInt64 { UInt64(Date().timeIntervalSince1970) }
    private static func ticket(_ text: String) -> FriendTicketFfi? { try? friendTicketParse(text: text) }
    /// Instance (not static) so it reads the user's configured `expirySecs`. "Never" always live.
    private func isLive(_ issuedAt: UInt64) -> Bool {
        FriendInviteRules.isLive(issuedAt, expirySecs: expirySecs, now: Self.now())
    }

    // MARK: - Inviter: minting + the share-link value

    /// The `?t=` value for the invite screen's link/QR. Reuses the newest live ticket so
    /// re-opening the screen doesn't grow the pending set; mints when none is live. Nil when
    /// this device has no relays — there is no mailbox for an offline acceptance to land in,
    /// and the plain live-only link still works.
    func currentTicketLinkValue() -> String? {
        prune()
        if let live = liveInvite() {
            if let v = Self.linkValue(live.ticket) { return v }
            HavenLog.net("friend-invite: live ticket has no haven-friend: prefix — minting a fresh one")
        }
        guard let text = mint() else { return nil }
        guard let v = Self.linkValue(text) else {
            HavenLog.net("friend-invite: minted ticket has no haven-friend: prefix (\(text.prefix(16))…)")
            return nil
        }
        return v
    }

    /// The link being shared — unless it names only relays I no longer use, which would send every
    /// answer where I never look.
    private func liveInvite() -> Issued? {
        guard let live = FriendInviteRules.newestLive(issued, expirySecs: expirySecs, now: Self.now()) else { return nil }
        let mine = Set(RelayMailboxStore.shared.allRelays().map { $0.lowercased() })
        guard !mine.isEmpty, let t = Self.ticket(live.ticket) else { return live }
        return t.relays.contains { mine.contains($0.lowercased()) } ? live : nil
    }

    /// Manually roll the invite link: retire every live, unconsumed ticket and mint a fresh one,
    /// so the shared link changes on demand. Anyone holding the OLD link can no longer complete an
    /// offline add (its drop key stops being polled); live/online adds via the identity part of the
    /// link still work. Returns the new `?t=` value (nil if this device has no relays).
    @discardableResult
    func rollInviteLink() -> String? {
        FriendInviteRules.retireAll(&issued, now: Self.now())
        save()
        guard let text = mint() else { return nil }
        HavenLog.net("friend-invite: link rolled by user")
        return Self.linkValue(text)
    }

    /// When the current live link lapses (nil = none live, or Never). For the settings UI.
    func currentLinkExpiry() -> Date? {
        prune()
        return FriendInviteRules.linkExpiry(issued, expirySecs: expirySecs, now: Self.now())
    }

    private static func linkValue(_ text: String) -> String? { FriendInviteRules.linkValue(text) }

    /// Reassemble a ticket from a link's `?t=` value.
    static func ticket(fromLinkValue v: String) -> FriendTicketFfi? {
        Self.ticket("haven-friend:" + v)
    }

    /// The `?t=` value, minted OFF the main thread when there is no live ticket.
    ///
    /// `friendInviteIssue` is post-quantum key work and `save()` writes a file; doing either while
    /// a SwiftUI body evaluates froze the invite sheet for seconds on a device with relays, and the
    /// watchdog then killed the app — the "tapping add friend crashes it" report on 1.8.4. The
    /// crypto runs detached; only the tiny bookkeeping comes back to the main actor.
    func currentTicketLinkValueAsync() async -> String? {
        prune()
        // The invite link is on screen: someone may accept it any second.
        beginFirstContactFastPoll(seconds: 180)
        if let live = liveInvite(), let v = Self.linkValue(live.ticket) { return v }
        guard let material = mintMaterial() else { return nil }
        let issuedAt = Self.now()
        let text = await Task.detached(priority: .userInitiated) { () -> String? in
            do {
                let t = try friendInviteIssue(accountBundle: material.bundle, issuedAt: issuedAt,
                                              relays: material.relays, deviceHints: material.hints)
                return try friendTicketEncode(ticket: t)
            } catch {
                HavenLog.net("friend-invite: off-main mint FAILED relays=\(material.relays.count) hints=\(material.hints.count) — \(error)")
                return nil
            }
        }.value
        guard let text else { return nil }
        issued.append(Issued(ticket: text, issuedAt: issuedAt, consumedAt: nil, acceptorHex: nil))
        save()
        HavenLog.net("friend-invite: minted ticket off-main (relays=\(material.relays.count))")
        return Self.linkValue(text)
    }

    /// Roll to a fresh ticket without blocking the main thread. Same contract as `rollInviteLink`.
    @discardableResult
    func rollInviteLinkAsync() async -> String? {
        FriendInviteRules.retireAll(&issued, now: Self.now())
        save()
        return await currentTicketLinkValueAsync()
    }

    /// Everything `mint()` needs from the main actor, gathered before the crypto runs.
    private func mintMaterial() -> (bundle: Data, relays: [String], hints: [Data])? {
        let relays = RelayMailboxStore.shared.allRelays()
        guard !relays.isEmpty else {
            HavenLog.net("friend-invite: mint skipped — no relays (live-only link)")
            return nil
        }
        guard let bundle = FeedStore.shared.myPublicBundle() else {
            HavenLog.net("friend-invite: mint skipped — my public bundle not cached yet")
            return nil
        }
        return (bundle, relays, FeedStore.shared.inviteDeviceIds().compactMap(Self.hexData))
    }

    private func mint() -> String? {
        let relays = RelayMailboxStore.shared.allRelays()
        guard !relays.isEmpty else {
            HavenLog.net("friend-invite: mint skipped — no relays (live-only link)")
            return nil
        }
        guard let bundle = FeedStore.shared.myPublicBundle() else {
            HavenLog.net("friend-invite: mint skipped — my public bundle not cached yet")
            return nil
        }
        let hints = FeedStore.shared.inviteDeviceIds().compactMap(Self.hexData)
        let text: String
        do {
            let t = try friendInviteIssue(accountBundle: bundle, issuedAt: Self.now(),
                                          relays: relays, deviceHints: hints)
            text = try friendTicketEncode(ticket: t)
        } catch {
            HavenLog.net("friend-invite: mint FAILED relays=\(relays.count) hints=\(hints.count) bundle=\(bundle.count)B — \(error)")
            return nil
        }
        issued.append(Issued(ticket: text, issuedAt: Self.now(), consumedAt: nil, acceptorHex: nil))
        save()
        HavenLog.net("friend-invite: minted ticket (relays=\(relays.count))")
        return text
    }

    private func prune() {
        if FriendInviteRules.prune(issued: &issued, accepted: &accepted, expirySecs: expirySecs, now: Self.now()) { save() }
    }

    // MARK: - Acceptor: accept + drop write + grant poll

    /// The scanner accepted a ticket-bearing invite (the local contact add already ran).
    func acceptTicket(linkValue: String) {
        guard let t = Self.ticket(fromLinkValue: linkValue),
              let text = try? friendTicketEncode(ticket: t) else { return }
        guard FriendInviteRules.recordAccepted(&accepted, ticket: text, slot: Self.hexString(friendInviteNewSlot()),
                                               now: Self.now()) else { return }
        save()
        HavenLog.net("friend-invite: accepted ticket (relays=\(t.relays.count)) — parking drop")
        // Adopt the inviter's relays NOW, into the default circle — not at grant time, and not only
        // under `__bootstrap__` (which the mailbox poll never reads): this is where their hello,
        // key commit and first posts will land, and polling it from the start is what makes a new
        // friend's content appear in seconds instead of after their 10-min frame-19 re-announce.
        RelayMailboxStore.shared.adoptFriendInviteRelays(t.relays)
        // …and expect them to refuse our writes until the inviter approves and enrolls us, so those
        // 403s ride the short flat retry instead of the long backoffs (see `PendingEnrollment`).
        RelayEnrollment.noteAdopted(PendingEnrollment.relaysToTrack(
            ticketRelays: t.relays, inviterHex: Self.hexString(t.accountId),
            knownRelays: RelayMailboxStore.shared.allRelays()))
        // Learn each relay's HTTP interface over iroh right away (the ticket carries node ids only;
        // the interface otherwise arrives with the inviter's frame-19 announce).
        for r in t.relays where r.count == 64 { FeedStore.shared.refreshRelayInterfaceIfNeeded(r) }
        let inviter = Self.hexString(t.accountId)
        SharedStore.clearRosterPullBackoff(inviter)
        FeedStore.shared.forgiveDials(accountHex: inviter, extra: t.deviceHints.map(Self.hexString))
        beginFirstContactFastPoll()
        Task { await self.tick() }
        FeedStore.shared.pollMailboxNow()
    }

    // MARK: - First-contact fast poll

    private var fastPollUntil = Date.distantPast
    private var fastPollTask: Task<Void, Never>?

    /// While a handshake is in flight — a ticket just accepted and awaiting its grant, an invite
    /// link just shown, a drop just opened, a request just approved — poll every few seconds for a
    /// couple of minutes instead of the 45–90s idle cadence. Every leg of the offline handshake is a
    /// relay round trip the OTHER side only sees on its next poll, so at idle cadence four legs cost
    /// minutes; this collapses them to seconds while someone is actually waiting. Bounded (the
    /// window only extends on a new handshake event) and foreground-only.
    func beginFirstContactFastPoll(seconds: TimeInterval = 120) {
        guard !HavenNet.offline else { return }
        fastPollUntil = max(fastPollUntil, Date().addingTimeInterval(seconds))
        guard fastPollTask == nil else { return }
        HavenLog.net("friend-invite: first-contact fast poll on (\(Int(seconds))s)")
        fastPollTask = Task { @MainActor [weak self] in
            while let self, Date() < self.fastPollUntil, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.fastPollIntervalNs)
                guard FeedStore.shared.appIsForeground else { continue }
                FeedStore.shared.pollMailboxNow()   // single-flight downstream; also runs tick()
            }
            self?.fastPollTask = nil
        }
    }
    private static let fastPollIntervalNs: UInt64 = 7_000_000_000

    // MARK: - The poll pass (both roles)

    /// One pass of every pending duty. Called from the mailbox polling loop; cheap when idle
    /// (all four lists empty = no I/O). Single-flight.
    func tick() async {
        guard !HavenNet.httpOffline else { return }   // HAVEN_NO_NET: every duty here is a relay op
        guard !ticking else { return }
        ticking = true
        defer { ticking = false }
        prune()
        await writePendingDrops()
        await pollGrants()
        await pollIncomingDrops()
    }

    /// The per-friend ticket for a slot; the link's own ticket for an empty one.
    private static func slotTicket(_ t: FriendTicketFfi, _ slotHex: String) -> FriendTicketFfi? {
        try? friendInviteSlotTicket(ticket: t, slot: hexData(slotHex) ?? Data())
    }

    /// Relay I/O of the lane. The relay THIS device hosts is written and read directly —
    /// RelayClients refuses self-dials (shared-relay circles, and the QA fleet's stub).
    private static func put(_ relay: String, _ key: String, _ blob: Data) async -> Bool {
        if RelayHost.shared.serving, relay == RelayHost.shared.nodeId { return RelayHost.shared.localPut(key, blob) }
        guard let c = await RelayClients.client(relay) else { return false }
        return (try? await c.put(key: key, data: blob)) != nil
    }
    private static func get(_ relay: String, _ key: String) async -> Data? {
        if RelayHost.shared.serving, relay == RelayHost.shared.nodeId {
            return RelayHost.shared.localGet(key).flatMap { $0.isEmpty ? nil : $0 }
        }
        guard let c = await RelayClients.client(relay), let b = await c.get(key: key), !b.isEmpty else { return nil }
        return b
    }

    /// Park my request in my own slot on the inviter's relays, and again every week until they answer.
    private func writePendingDrops() async {
        for a in accepted where FriendInviteRules.dueToSend(a, now: Self.now()) {
            guard let t = Self.ticket(a.ticket) else { continue }
            let inviter = Self.hexString(t.accountId)
            // I have since removed or blocked them: take the request back instead of repeating it.
            if ConnectionsStore.shared.isBlocked(inviter) || ContactsStore.shared.isContactRemoved(inviter)
                || ConnectionsStore.shared.isRemovedFromCircle(inviter, circleId: "default") {
                await clearSlot(t, a.slot ?? "")
                accepted.removeAll { $0.ticket == a.ticket }
                save()
                continue
            }
            guard let hello = FeedStore.shared.inviteHelloBody() else { continue }
            var wasShared = a.shared ?? false
            // A request sent before slots existed gets one now. Saved before it leaves — a re-send
            // must reuse it.
            let slotHex: String
            if let s = a.slot, !s.isEmpty { slotHex = s } else {
                slotHex = Self.hexString(friendInviteNewSlot())
                wasShared = wasShared || a.dropLanded
                updateAccepted(a.ticket) { $0.slot = slotHex; $0.shared = wasShared }
            }
            let expires = friendInviteBlobExpires(now: Self.now())
            guard let slot = Self.hexData(slotHex), let mine = Self.slotTicket(t, slotHex),
                  let key = try? friendInviteDropKey(ticket: mine),
                  let blob = try? friendInviteBuildSlotDrop(ticket: t, slot: slot, expires: expires, payload: hello) else { continue }
            let tidyShared = wasShared
            let me = AccountStore.currentNodeHex()
            // Every relay at once: one dead relay's timeout no longer delays the drop on the others.
            let results = await SharedStore.fanOut(t.relays, limit: Self.relayFanOut) { relay -> Bool in
                guard await Self.put(relay, key, blob) else {
                    RelayHealth.shared.recordFailure(relay)
                    return false
                }
                RelayHealth.shared.recordSuccess(relay)
                HavenLog.net("friend-invite: drop landed on \(relay.prefix(8))")
                // What an earlier version of this app left at the shared key goes, now that this is here.
                if tidyShared { await Self.emptyShared(t, on: relay, from: me) }
                return true
            }
            if results.contains(true) {
                updateAccepted(a.ticket) {
                    $0.dropLanded = true
                    $0.landedAt = Self.now()
                    $0.sealed = true
                }
                // Wake the inviter (silent, no banner): their next poll opens the drop and shows the
                // approval prompt now, not whenever their phone next happens to poll.
                PushManager.shared.wake(inviter, silent: true)
            }
        }
    }

    private func updateAccepted(_ ticket: String, _ change: (inout Accepted) -> Void) {
        guard let i = accepted.firstIndex(where: { $0.ticket == ticket }) else { return }
        change(&accepted[i])
        save()
    }

    /// Empty the link's shared key on one relay if it still holds `sender`'s request — never somebody
    /// else's. Reads the hosted relay directly, like every op of this lane.
    private static func emptyShared(_ t: FriendTicketFfi, on relay: String, from sender: String) async {
        guard let key = try? friendInviteDropKey(ticket: t), let blob = await get(relay, key),
              let hello = try? friendInviteOpenDrop(ticket: t, blob: blob, now: now()),
              FeedStore.shared.helloSenderHex(hello)?.lowercased() == sender.lowercased(),
              let empty = try? friendInviteBuildDrop(ticket: t, expires: now() + 3600, payload: Data()) else { return }
        _ = await put(relay, key, empty)
    }

    /// Nothing is lost when this person's request leaves the relay: it is kept here, or needs no answer.
    private static func isSettledHere(_ hex: String) -> Bool {
        let c = ConnectionsStore.shared
        return c.isPending(hex) || c.isIgnored(hex) || c.isBlocked(hex) || FeedStore.shared.isContact(hex)
    }

    /// Empty my slot on their relays (request answered or taken back): nothing about me stays there,
    /// and the relay's hourly sweep frees the room. Best effort — both blobs expire anyway.
    private func clearSlot(_ t: FriendTicketFfi, _ slotHex: String) async {
        let soon = Self.now() + 3600
        guard !slotHex.isEmpty, let slot = Self.hexData(slotHex), let mine = Self.slotTicket(t, slotHex),
              let dropKey = try? friendInviteDropKey(ticket: mine),
              let grantKey = try? friendInviteGrantKey(ticket: mine),
              let drop = try? friendInviteBuildSlotDrop(ticket: t, slot: slot, expires: soon, payload: Data()),
              let grant = try? friendInviteBuildGrant(ticket: mine, expires: soon, payload: Data()) else { return }
        _ = await SharedStore.fanOut(t.relays, limit: Self.relayFanOut) { relay -> Bool in
            let cleared = await Self.put(relay, dropKey, drop)
            if await Self.get(relay, grantKey) != nil { _ = await Self.put(relay, grantKey, grant) }
            return cleared
        }
    }

    private func pollGrants() async {
        for a in accepted where a.dropLanded && !a.granted {
            guard let t = Self.ticket(a.ticket) else { continue }
            // My slot's answer; the shared key's only when my own request is the one standing there.
            let slotHex = a.slot ?? ""
            var asks: [FriendTicketFfi] = []
            if !slotHex.isEmpty, let mine = Self.slotTicket(t, slotHex) { asks.append(mine) }
            if slotHex.isEmpty || a.shared == true { asks.append(t) }
            guard let hello = await firstGrant(asks, link: t) else { continue }
            HavenLog.net("friend-invite: grant received — completing friendship")
            // The inviter approved us: ingest their hello through the normal path (we added
            // them as a contact at accept time, so the known-account branch consumes it),
            // adopt the ticket relays as REAL relays, and let standard sync carry the rest
            // (epoch keys, history, relay entries).
            await FeedStore.shared.ingestInviteHello(hello)
            RelayMailboxStore.shared.adoptFriendInviteRelays(t.relays)   // idempotent (also at accept)
            // The inviter approved (and enrolled us on their relays): retry whatever their
            // relays refused while we were pending, now rather than on a backoff.
            RelayEnrollment.triggerNow(relays: t.relays, reason: "grant")
            updateAccepted(a.ticket) { $0.granted = true }
            await clearSlot(t, slotHex)
            // The friendship is real now: un-gate their roster pull and dials, and keep polling
            // fast while their key commit and first page of history land.
            let inviter = Self.hexString(t.accountId)
            SharedStore.clearRosterPullBackoff(inviter)
            FeedStore.shared.forgiveDials(accountHex: inviter)
            beginFirstContactFastPoll()
            FeedStore.shared.syncWithContacts(force: true)
            FeedStore.shared.pollMailboxNow()
        }
    }

    /// The first genuine approval at any of these keys, asking every ticket relay at once.
    private func firstGrant(_ asks: [FriendTicketFfi], link: FriendTicketFfi) async -> Data? {
        for ask in asks {
            guard let key = try? friendInviteGrantKey(ticket: ask) else { continue }
            let fetched = await SharedStore.fanOut(link.relays, limit: Self.relayFanOut) { relay -> Data? in
                await Self.get(relay, key)
            }
            for blob in fetched.compactMap({ $0 }) {
                // Whoever holds the link could write to the shared key: the answer must carry the very
                // identity the link promised.
                if let hello = try? friendInviteOpenGrant(ticket: ask, blob: blob, now: Self.now()),
                   let bundle = FeedStore.shared.helloSenderBundle(hello),
                   (try? friendTicketMatches(ticket: link, accountBundle: bundle)) == true { return hello }
                HavenLog.net("friend-invite: grant blob refused (tamper/expiry/identity)")
            }
        }
        return nil
    }

    // MARK: - Inviter: incoming drops + grant on approval

    /// Blobs under my invite prefix that answer none of the links THIS device made (another of my
    /// devices made them, or they are junk): not fetched again while the app runs.
    private var foreignKeys: Set<String> = []
    /// Relay key → when it was last looked at again although its request is settled.
    private var checkedAt: [String: UInt64] = [:]

    private static func dropKey(_ ticketText: String, slot: String) -> String? {
        guard let t = ticket(ticketText), let mine = slotTicket(t, slot) else { return nil }
        return try? friendInviteDropKey(ticket: mine)
    }

    private func pollIncomingDrops() async {
        // Newest link first: it is the one being shared.
        let links = Array(issued.filter {
            $0.consumedAt == nil && FriendInviteRules.isReadable($0.issuedAt, expirySecs: expirySecs, now: Self.now())
        }.reversed())
        guard !links.isEmpty else { return }
        let myAcct = AccountStore.currentNodeHex().lowercased()
        guard myAcct.count == 64 else { return }
        let prefix = "haven/invite/\(myAcct)/"
        // My own relays hold the drops: the hosted relay's local store first, then each remote.
        var keys: Set<String> = []
        if RelayHost.shared.serving {
            keys.formUnion(RelayHost.shared.localList(prefix))
        }
        let relays = RelayMailboxStore.shared.allRelays()
        let listings = await SharedStore.fanOut(relays, limit: Self.relayFanOut) { relay -> [String] in
            guard let c = await RelayClients.client(relay), let listed = try? await c.list(prefix: prefix) else { return [] }
            return listed
        }
        for l in listings { keys.formUnion(l) }
        keys = keys.filter { !$0.hasSuffix(".grant") && !foreignKeys.contains($0) }
        guard !keys.isEmpty else { return }
        // Which relay key belongs to which link, or to which friend already known to have used one.
        var sharedKeys: [String: Issued] = [:]
        var knownKeys: [String: FriendInviteGuest] = [:]
        for l in links {
            if let k = Self.dropKey(l.ticket, slot: "") { sharedKeys[k] = l }
            for g in l.guests ?? [] where !g.slot.isEmpty {
                if let k = Self.dropKey(l.ticket, slot: g.slot) { knownKeys[k] = g }
            }
        }
        let tickets = links.map(\.ticket)
        for key in keys.sorted() {
            let recheck = FriendInviteRules.recheck(
                sharedGuests: sharedKeys[key].map { $0.guests ?? [] }, known: knownKeys[key],
                onScreen: { ConnectionsStore.shared.isPending($0) })
            switch recheck {
            case .no: continue
            case .now: break
            case .every(let secs):
                let now = Self.now()
                if now - min(checkedAt[key] ?? 0, now) < secs { continue }
                checkedAt[key] = now
            }
            var blob: Data? = RelayHost.shared.serving ? RelayHost.shared.localGet(key) : nil
            if blob?.isEmpty ?? true {
                let got = await SharedStore.fanOut(relays, limit: Self.relayFanOut) { relay -> Data? in
                    await Self.get(relay, key)
                }
                blob = got.lazy.compactMap { $0 }.first
            }
            guard let blob else { continue }
            guard let a = await FeedStore.shared.openInviteAnswer(tickets: tickets, key: key, blob: blob, now: Self.now()) else {
                // No engine to open it with (starting, or switching accounts) says nothing about the blob.
                guard FeedStore.shared.myPublicBundle() != nil else { return }
                if sharedKeys[key] == nil, knownKeys[key] == nil, foreignKeys.count < 4096 { foreignKeys.insert(key) }
                continue
            }
            // An emptied slot (answered and collected, or taken back) carries no hello.
            guard links.indices.contains(Int(a.ticketIndex)),
                  let acceptor = FeedStore.shared.helloSenderHex(a.payload)?.lowercased(), acceptor != myAcct else { continue }
            let link = links[Int(a.ticketIndex)]
            await answered(link, slot: Self.hexString(a.slot), acceptor: acceptor, hello: a.payload)
            // A friend on an older Haven left this at the link's shared key. It has been read, and is
            // kept here if it needs an answer: free the place, for the next one too.
            if sharedKeys[key] != nil, Self.isSettledHere(acceptor), let t = Self.ticket(link.ticket) {
                let hosted = RelayHost.shared.serving ? [RelayHost.shared.nodeId] : []
                for relay in Set(relays + hosted) { await Self.emptyShared(t, on: relay, from: acceptor) }
            }
        }
    }

    /// Somebody answered one of my links: put their request on screen, or — when we are friends
    /// already — answer it without asking.
    private func answered(_ link: Issued, slot: String, acceptor: String, hello: Data) async {
        guard !ConnectionsStore.shared.isBlocked(acceptor),
              let guest = FriendInviteRules.noteGuest(&issued, ticket: link.ticket, slot: slot,
                                                      acceptorHex: acceptor, now: Self.now()) else { return }
        save()
        if guest.grantedAt != nil {
            // Approved before. Still friends: put the answer back where they can collect it. Removed
            // since: the old request is spent, and asking again takes a new one.
            if FeedStore.shared.isContact(acceptor), !ContactsStore.shared.isContactRemoved(acceptor),
               !ConnectionsStore.shared.isRemovedFromCircle(acceptor, circleId: "default") {
                noteApproved(accountHex: acceptor, again: true)
            }
            return
        }
        // Ignored — unless they are answering a link I made after that, which is a fresh start.
        if let at = ConnectionsStore.shared.ignoredAt(acceptor) {
            guard link.issuedAt > at else { return }
            ConnectionsStore.shared.clearIgnored(acceptor)
        }
        // The drop payload is the acceptor's hello. Feeding it through handleHello surfaces
        // the EXISTING approval prompt (targeted, MAC already proved link possession — this
        // is not a cold call) and holds it exactly like a held mailbox hello.
        HavenLog.net("friend-invite: acceptance drop opened (from \(acceptor.prefix(8))) — surfacing prompt")
        beginFirstContactFastPoll()   // the acceptor is likely still looking at their screen
        // Auto-consumed = we had ALREADY added them (mutual invite race): there will be no
        // approval tap, so the approval IS implicit — park the grant right now, or an offline
        // acceptor would wait on reply lanes that need them online (the exact bug this
        // feature removes).
        if await FeedStore.shared.ingestInviteHello(hello), FeedStore.shared.isContact(acceptor) {
            noteApproved(accountHex: acceptor)
        }
    }

    /// The user approved a connection request. For every link that friend answered, write the grant
    /// (my reply hello) under their own grant key — their poll completes the friendship whenever they
    /// next come online. The link itself stays good for the next friend. `again`: also rewrite grants
    /// written before (a friend who was away longer than a relay keeps one).
    func noteApproved(accountHex: String, again: Bool = false) {
        let hex = accountHex.lowercased()
        let matches = FriendInviteRules.pendingAcceptances(issued, accountHex: hex, again: again)
        HavenLog.net("friend-invite: noteApproved(\(hex.prefix(8))) matches=\(matches.count)")
        guard !matches.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            guard let hello = FeedStore.shared.inviteHelloBody() else { return }
            var any = false
            for m in matches {
                guard let link = Self.ticket(m.ticket), let t = Self.slotTicket(link, m.slot),
                      let key = try? friendInviteGrantKey(ticket: t),
                      let blob = try? friendInviteBuildGrant(ticket: t, expires: friendInviteBlobExpires(now: Self.now()),
                                                             payload: hello) else { continue }
                var landed = RelayHost.shared.serving && RelayHost.shared.localPut(key, blob)
                let relays = RelayMailboxStore.shared.allRelays()
                let puts = await SharedStore.fanOut(relays, limit: Self.relayFanOut) { relay -> Bool in
                    await Self.put(relay, key, blob)
                }
                if puts.contains(true) { landed = true }
                HavenLog.net("friend-invite: grant → relays=\(relays.count) landed=\(landed)")
                if landed {
                    any = true
                    FriendInviteRules.noteGranted(&self.issued, ticket: m.ticket, slot: m.slot, acceptorHex: hex, now: Self.now())
                    self.save()
                }
            }
            // Wake the acceptor (silent): their grant poll completes the friendship now.
            if any, !again { PushManager.shared.wake(hex, silent: true) }
        }
    }

    // MARK: - Helpers

    /// Relays written/read at once by the handshake legs (tickets carry a handful).
    private static let relayFanOut = 6

    private static func hexString(_ d: Data) -> String { FriendInviteRules.hexString(d) }

    private static func hexData(_ s: String) -> Data? { FriendInviteRules.hexData(s) }
}

/// App-side holder of `PendingEnrollment` (see ReachPolicy.swift): which friend-invite relays are
/// still expected to refuse us, the short retry driver while they do, and the immediate re-drive
/// when the grant / an announce / a first successful write says enrollment has landed.
@MainActor
enum RelayEnrollment {
    private static var policy = PendingEnrollment()
    private static var retryTask: Task<Void, Never>?
    private static var lastTriggerMs: UInt64 = 0

    private static func nowMs() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }

    static func noteAdopted(_ relays: [String]) {
        for r in relays where r.count == 64 { policy.noteAdopted(r, nowMs: nowMs()) }
    }
    static func isTracked(_ relay: String) -> Bool { policy.isTracked(relay) }
    /// False while `relay` is held after a pending-enrollment refusal — every relay loop checks
    /// this and skips the relay (no request, no strike) until the flat gap elapses or enrollment
    /// is signalled. Always true for a relay that isn't pending enrollment.
    static func mayAttempt(_ relay: String) -> Bool { policy.mayAttempt(relay, nowMs: nowMs()) }
    /// Relays still inside their pending-enrollment window (DEBUG qa dump, `relay_backoff`).
    static func pendingRelays() -> [String] {
        let now = nowMs()
        return policy.adoptedAtMs.keys.filter { policy.isPending($0, nowMs: now) }.sorted()
    }
    static func isPending(_ relay: String) -> Bool { policy.isPending(relay, nowMs: nowMs()) }
    static func anyPending() -> Bool { policy.anyPending(nowMs: nowMs()) }

    /// Error text from the iroh relay lane for a membership refusal (the HTTP lane has its own type).
    nonisolated static func isForbidden(_ error: Error) -> Bool {
        if error is SharedStore.RelayForbidden { return true }
        let s = String(describing: error).lowercased()
        return s.contains("forbidden") || s.contains("refused")
    }

    /// A refusal from `relay`. Returns TRUE when it is the expected pending-enrollment 403 — the
    /// caller must then skip every long backoff (relay health, media stall); a short flat retry is
    /// scheduled here instead, and `ref`'s media backoff becomes the same short gap.
    @discardableResult
    static func absorbRefusal(_ relay: String, ref: String? = nil) -> Bool {
        guard case .retrySoon = policy.noteRefusal(relay, nowMs: nowMs()) else { return false }
        QaMediaStats.bump("pending_enrollment_refusals")
        if let ref { MediaBackupBackoff.notePendingEnrollment(ref) }
        scheduleRetry()
        return true
    }

    /// An authorized write succeeded on `relay`: enrollment has landed. Re-drive everything that
    /// was deferred for it (a post that landed ELSEWHERE is never retried here on its own).
    static func confirm(_ relay: String) {
        guard policy.confirm(relay) else { return }
        HavenLog.relay("relay \(relay.prefix(8)) enrollment confirmed — re-driving deferred uploads")
        FeedStore.shared.retryPendingEnrollmentUploads(relays: [relay.lowercased()], full: true)
    }

    /// The grant arrived / the inviter announced the relay: enrollment is (about to be) in place.
    /// Re-open the pending window for relays still unconfirmed and retry now, then once more
    /// shortly after (the inviter's enroll call may land a beat after its grant).
    static func triggerNow(relays: [String], reason: String) {
        let tracked = relays.map { $0.lowercased() }.filter { policy.isTracked($0) }
        guard !tracked.isEmpty else { return }
        let now = nowMs()
        for r in tracked { policy.refresh(r, nowMs: now) }
        guard now &- lastTriggerMs > 10_000 else { return }   // announces repeat — don't stampede
        lastTriggerMs = now
        for r in tracked { policy.releaseHold(r) }   // the re-drive below must reach the relay
        HavenLog.relay("pending-enrollment retry (\(reason)) relays=\(tracked.count)")
        FeedStore.shared.retryPendingEnrollmentUploads(relays: tracked, full: true)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            FeedStore.shared.retryPendingEnrollmentUploads(relays: tracked, full: true)
        }
    }

    /// The flat short-gap driver: while any relay is pending and something was refused, retry the
    /// deferred media + queued events every `retryGapMs` — never escalating, never past the window.
    private static func scheduleRetry() {
        guard retryTask == nil else { return }
        retryTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: PendingEnrollment.retryGapMs * 1_000_000)
            retryTask = nil
            guard anyPending() else { return }
            FeedStore.shared.retryPendingEnrollmentUploads(relays: [], full: false)
        }
    }
}
