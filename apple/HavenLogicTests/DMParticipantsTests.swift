import XCTest

/// Who a DM is with. Every new DM on a phone that had lost its history read "Direct message" with the first
/// contact's photo: the circles had no members yet, and a lookup with an empty id matched the first contact.
final class DMParticipantsTests: XCTestCase {
    private let me = String(repeating: "5a", count: 32)
    private func person(_ byte: String) -> String { String(repeating: byte, count: 32) }
    private func dm(_ others: String...) -> String { "dm:" + (others + [me]).sorted().joined(separator: "-") }

    func testSeveralNewDMsWithNoMembersYetEachNameTheirOwnPerson() {
        let people = ["01", "2b", "9c", "ff"].map(person)   // sorting before and after me
        for p in people {
            XCTAssertEqual(DMParticipants.others(circleId: dm(p), me: me, members: []), [p])
        }
    }

    func testAMemberChangesNothingAboutWhoTheDMIsWith() {
        let p = person("2b")
        XCTAssertEqual(DMParticipants.others(circleId: dm(p), me: me, members: [p]), [p])
        XCTAssertEqual(DMParticipants.others(circleId: dm(p), me: me, members: [me, p]), [p])
        XCTAssertEqual(DMParticipants.others(circleId: dm(p), me: me.uppercased(), members: [p.uppercased()]), [p])
        XCTAssertEqual(DMParticipants.others(circleId: dm(p), me: me, members: [person("ee"), p]), [p], "a stranger in the circle is never its face")
    }

    func testAGroupWithSomeMembersStillNamesEverybody() {
        let a = person("01"), b = person("2b"), c = person("9c")
        XCTAssertEqual(DMParticipants.others(circleId: dm(a, b, c), me: me, members: [c]), [c, a, b])
        XCTAssertEqual(DMParticipants.others(circleId: dm(a, b, c), me: me, members: [b, a, c]), [b, a, c], "known members keep their order")
    }

    func testAnIdThatNamesNobodyForCertainFallsBackToTheMembers() {
        let p = person("2b")
        XCTAssertEqual(DMParticipants.others(circleId: "dm:abc-def", me: me, members: [me, p]), [p])
        XCTAssertEqual(DMParticipants.others(circleId: "dm:" + person("01") + "-" + p, me: me, members: [p]), [p], "not my DM")
        XCTAssertEqual(DMParticipants.others(circleId: dm(p), me: "", members: []), [], "my own id isn't known yet: never name me as the other person")
        XCTAssertEqual(DMParticipants.ids("default"), [])
        XCTAssertEqual(DMParticipants.ids("dm:" + p), [])
        XCTAssertEqual(DMParticipants.ids("dm:" + p + "-"), [])
        XCTAssertEqual(DMParticipants.ids("dm:" + p + "-" + String(repeating: "zz", count: 32)), [])
    }

    func testAPersonJoinsTheirDMOnceTheirKeysAreHereAndNobodyElseDoes() {
        let p = person("2b"), other = person("9c")
        XCTAssertEqual(DMParticipants.joinable(circleId: dm(p), me: me, members: [], reachable: [other]), [], "their keys haven't arrived")
        XCTAssertEqual(DMParticipants.joinable(circleId: dm(p), me: me, members: [], reachable: [other, p, me]), [p])
        XCTAssertEqual(DMParticipants.joinable(circleId: dm(p), me: me, members: [p], reachable: [p]), [], "already in it")
        XCTAssertEqual(DMParticipants.joinable(circleId: "dm:" + [p, other].joined(separator: "-"), me: me, members: [], reachable: [p, other]), [], "not my DM")
        XCTAssertEqual(DMParticipants.joinable(circleId: "default", me: me, members: [], reachable: [p]), [])
        XCTAssertEqual(DMParticipants.joinable(circleId: dm(p), me: "", members: [], reachable: [p]), [])
    }

    func testTitles() {
        XCTAssertEqual(DMParticipants.title(names: []), "Direct message")
        XCTAssertEqual(DMParticipants.title(names: ["Dee"]), "Dee")
        XCTAssertEqual(DMParticipants.title(names: ["Eli", "Dee"]), "Dee & Eli")
        XCTAssertEqual(DMParticipants.title(names: ["Gus", "Eli", "Dee"]), "Dee, Eli & Gus")
    }

    func testNoIdMatchesNobody() {
        XCTAssertFalse(NodePrefix.matches(person("2b"), ""))
        XCTAssertTrue(NodePrefix.matches(person("2b"), "2b2b2b2b"))
        XCTAssertTrue(NodePrefix.matches(person("2b"), person("2b")))
        XCTAssertFalse(NodePrefix.matches(person("2b"), "9c"))
    }
}
