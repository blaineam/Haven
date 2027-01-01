import XCTest

/// The two contracts the relay now enforces on calls: time-limited TURN credentials and signed hairpin joins.
final class RelayCallContractsTests: XCTestCase {
    private let now: UInt64 = 1_800_000_000

    // MARK: TURN credentials

    func testExpiryParsesTheRestShapeAndNothingElse() {
        XCTAssertEqual(TurnCredentialPolicy.expiry(of: "1800003600:haven"), 1_800_003_600)
        XCTAssertNil(TurnCredentialPolicy.expiry(of: "haven"), "the retired static user")
        XCTAssertNil(TurnCredentialPolicy.expiry(of: ""))
        XCTAssertNil(TurnCredentialPolicy.expiry(of: ":haven"))
        XCTAssertNil(TurnCredentialPolicy.expiry(of: "1800003600:"))
        XCTAssertNil(TurnCredentialPolicy.expiry(of: "18x:haven"))
        XCTAssertNil(TurnCredentialPolicy.expiry(of: "1234567890123:haven"), "more than 12 digits")
        XCTAssertNil(TurnCredentialPolicy.expiry(of: "1800003600:ha ven"))
    }

    func testTenMinutesOrLessMeansRefresh() {
        XCTAssertFalse(TurnCredentialPolicy.needsRefresh("\(now + 601):haven", now: now))
        XCTAssertTrue(TurnCredentialPolicy.needsRefresh("\(now + 600):haven", now: now))
        XCTAssertTrue(TurnCredentialPolicy.needsRefresh("\(now - 5):haven", now: now))
        XCTAssertTrue(TurnCredentialPolicy.needsRefresh("haven", now: now), "unparsable")
        XCTAssertTrue(TurnCredentialPolicy.needsRefresh(nil, now: now))
    }

    func testCredentialsAreNeverUsedPastTheirExpiry() {
        XCTAssertTrue(TurnCredentialPolicy.mayUse("\(now + 5):haven", now: now))
        XCTAssertFalse(TurnCredentialPolicy.mayUse("\(now):haven", now: now))
        XCTAssertFalse(TurnCredentialPolicy.mayUse("\(now - 1):haven", now: now))
        XCTAssertTrue(TurnCredentialPolicy.mayUse("haven", now: now), "an older relay's static pair still goes through")
    }

    func testExpiredCredentialsFallBackToStunOnly() {
        let d = UserDefaults.standard
        let keys = ["haven.fabric.turnUrls", "haven.fabric.turnUser", "haven.fabric.derpUrls"]
        let saved = keys.map { d.object(forKey: $0) }
        defer {
            for (k, v) in zip(keys, saved) { if let v { d.set(v, forKey: k) } else { d.removeObject(forKey: k) } }
            SealedPrefs.personal.removeObject(forKey: "haven.fabric.turnPass")
        }
        d.set(["turn:relay.example.org:3478"], forKey: keys[0])
        d.set("\(TurnCredentialPolicy.nowSeconds() - 60):haven", forKey: keys[1])
        SealedPrefs.personal.set("pw", forKey: "haven.fabric.turnPass"); d.removeObject(forKey: keys[2])
        let expired = HavenFabric.iceServersFromDefaults()
        XCTAssertFalse(expired.contains { $0["username"] != nil }, "no TURN credential is offered once expired")
        XCTAssertFalse(expired.isEmpty, "STUN is still there")
        d.set("\(TurnCredentialPolicy.nowSeconds() + 3000):haven", forKey: keys[1])
        XCTAssertTrue(HavenFabric.iceServersFromDefaults().contains { $0["username"] != nil })
    }

    // MARK: hairpin join

    private let me = String(repeating: "ab", count: 32)
    private let far = String(repeating: "cd", count: 32)
    private let goodSig = String(repeating: "0f", count: 64)

    func testJoinCarriesTimestampSignatureAndLowercaseIds() throws {
        var seen: (String, String, UInt64)?
        let j = try XCTUnwrap(HavenHairpin.joinObject(session: "s1", me: me.uppercased(), remote: far.uppercased(), ts: 1_800_000_000) {
            seen = ($0, $1, $2); return self.goodSig
        })
        XCTAssertEqual(j["peer"] as? String, me)
        XCTAssertEqual(j["remote"] as? String, far)
        XCTAssertEqual(j["ts"] as? UInt64, 1_800_000_000)
        XCTAssertEqual(j["sig"] as? String, goodSig)
        XCTAssertEqual(j["v"] as? Int, 1)
        XCTAssertEqual(seen?.0, "s1"); XCTAssertEqual(seen?.1, far, "signed over the same lowercase remote that is sent")
        XCTAssertEqual(seen?.2, 1_800_000_000)
    }

    func testNoSignatureOrABadIdMeansNoJoin() {
        XCTAssertNil(HavenHairpin.joinObject(session: "s", me: me, remote: far, ts: 1) { _, _, _ in nil })
        XCTAssertNil(HavenHairpin.joinObject(session: "s", me: me, remote: far, ts: 1) { _, _, _ in "zz" })
        XCTAssertNil(HavenHairpin.joinObject(session: "s", me: me, remote: far, ts: 1) { _, _, _ in self.goodSig.uppercased() })
        XCTAssertNil(HavenHairpin.joinObject(session: "s", me: "short", remote: far, ts: 1) { _, _, _ in self.goodSig })
        XCTAssertNil(HavenHairpin.joinObject(session: "", me: me, remote: far, ts: 1) { _, _, _ in self.goodSig })
    }
}
