import XCTest

/// `VoipPushPolicy`: every VoIP push maps to an action that reports a call to CallKit — PushKit
/// terminates the app (`_terminateAppIfThereAreUnhandledVoIPPushes`) for any push that doesn't.
final class VoipPushPolicyTests: XCTestCase {
    private let me = String(repeating: "a", count: 64)
    private let myDevice = String(repeating: "d", count: 64)
    private let bob = String(repeating: "b", count: 64)
    private let carol = String(repeating: "c", count: 64)

    private func state(active: Bool = false, roster: Set<String> = [], callKit: Bool = false,
                       ended: Set<String> = []) -> VoipPushCallState {
        VoipPushCallState(active: active, roster: roster, myHex: me, myDeviceHex: myDevice,
                          reportedToCallKit: callKit, recentlyEndedPeers: ended)
    }
    private func bobCalling() -> VoipPushCaller { VoipPushCaller(name: "Bob", peerHex: bob) }

    func testIdleValidPushRings() {
        XCTAssertEqual(VoipPushPolicy.decide(caller: bobCalling(), state: state()), .ring(bobCalling()))
    }

    func testMalformedPayloadsReportAndEnd() {
        XCTAssertEqual(VoipPushPolicy.decide(caller: nil, state: state()), .reportAndEnd(.malformed),
                       "undecryptable / unsigned / '_' payload")
        XCTAssertEqual(VoipPushPolicy.decide(caller: VoipPushCaller(name: "X", peerHex: ""), state: state()),
                       .reportAndEnd(.malformed))
        XCTAssertEqual(VoipPushPolicy.decide(caller: VoipPushCaller(name: "X", peerHex: "abc"), state: state()),
                       .reportAndEnd(.malformed))
        // A malformed push during a live call still has to be reported — and must not touch it.
        XCTAssertEqual(VoipPushPolicy.decide(caller: nil, state: state(active: true, roster: [bob, me], callKit: true)),
                       .reportAndEnd(.malformed))
    }

    func testOwnAccountOrDeviceNeverRings() {
        XCTAssertEqual(VoipPushPolicy.decide(caller: VoipPushCaller(name: "Me", peerHex: me), state: state()),
                       .reportAndEnd(.ownAccount))
        XCTAssertEqual(VoipPushPolicy.decide(caller: VoipPushCaller(name: "Me", peerHex: myDevice), state: state()),
                       .reportAndEnd(.ownAccount))
    }

    /// The crash: the sealed iroh invite beats the push, so the push finds us already ringing for
    /// the same call. That path used to return without reporting anything.
    func testPushForTheCallAlreadyRingingIsReported() {
        XCTAssertEqual(VoipPushPolicy.decide(caller: bobCalling(), state: state(active: true, roster: [bob, me], callKit: true)),
                       .reReportExisting)
        // Same call, but CallKit doesn't know it (simulator in-app ring) → a placeholder instead.
        XCTAssertEqual(VoipPushPolicy.decide(caller: bobCalling(), state: state(active: true, roster: [bob, me], callKit: false)),
                       .reportAndEnd(.duplicate))
    }

    func testPushFromSomeoneElseDuringACallIsBusy() {
        XCTAssertEqual(VoipPushPolicy.decide(caller: bobCalling(), state: state(active: true, roster: [carol, me], callKit: true)),
                       .reportAndEnd(.busy))
    }

    func testLatePushForAnEndedCallDoesNotReRing() {
        XCTAssertEqual(VoipPushPolicy.decide(caller: bobCalling(), state: state(ended: [bob])),
                       .reportAndEnd(.recentlyEnded))
        XCTAssertEqual(VoipPushPolicy.decide(caller: bobCalling(), state: state(ended: [carol])), .ring(bobCalling()))
    }

    func testParseOpenedPayload() {
        let ok = Data(#"{"t":"Bob","h":"\#(bob)"}"#.utf8)
        XCTAssertEqual(VoipPushCaller.parse(opened: ok), bobCalling())
        XCTAssertEqual(VoipPushCaller.parse(opened: Data(#"{"h":"\#(bob)"}"#.utf8))?.name, "Someone")
        XCTAssertEqual(VoipPushCaller.parse(opened: Data(#"{"t":"","h":"x"}"#.utf8))?.name, "Someone")
        XCTAssertNil(VoipPushCaller.parse(opened: Data("not json".utf8)))
        XCTAssertNil(VoipPushCaller.parse(opened: Data("[1,2]".utf8)))
        // Non-string fields don't make the whole push unparseable — the policy rejects the bad id.
        let weird = VoipPushCaller.parse(opened: Data(#"{"t":5,"h":7}"#.utf8))
        XCTAssertEqual(weird, VoipPushCaller(name: "Someone", peerHex: ""))
        XCTAssertEqual(VoipPushPolicy.decide(caller: weird, state: state()), .reportAndEnd(.malformed))
    }

    // MARK: - Signer check (who may ring this phone, and under what name)

    private func directory(blocked: Set<String> = []) -> [String: SharedPushSenders.Entry] {
        SharedPushSenders.directory(contacts: [(account: bob, name: "Bob (mine)", devices: [String(repeating: "d", count: 64)])],
                                    blocked: blocked)
    }

    func testOnlyAKnownSignerMatchingTheClaimedCallerRings() {
        let payload = Data(#"{"t":"Mom","h":"\#(bob)"}"#.utf8)
        // Bob signed, claims Bob → rings, named as WE know him (not the payload's "Mom").
        let ok = VoipPushCaller.authenticated(opened: payload, signerHex: bob, directory: directory())
        XCTAssertEqual(ok, VoipPushCaller(name: "Bob (mine)", peerHex: bob))
        // One of Bob's authorized devices signed → still Bob.
        XCTAssertEqual(VoipPushCaller.authenticated(opened: payload, signerHex: String(repeating: "d", count: 64),
                                                    directory: directory())?.name, "Bob (mine)")
        // A stranger signed a payload claiming to be Bob → no caller → report-and-end.
        let spoof = VoipPushCaller.authenticated(opened: payload, signerHex: carol, directory: directory())
        XCTAssertNil(spoof)
        XCTAssertEqual(VoipPushPolicy.decide(caller: spoof, state: state()), .reportAndEnd(.malformed))
        // Bob signed but claims to be Carol → rejected.
        XCTAssertNil(VoipPushCaller.authenticated(opened: Data(#"{"t":"Carol","h":"\#(carol)"}"#.utf8),
                                                  signerHex: bob, directory: directory()))
        // Blocked Bob → rejected.
        XCTAssertNil(VoipPushCaller.authenticated(opened: payload, signerHex: bob, directory: directory(blocked: [bob])))
        // No directory at all (never written) → nobody rings by name.
        XCTAssertNil(VoipPushCaller.authenticated(opened: payload, signerHex: bob, directory: [:]))
    }
}
