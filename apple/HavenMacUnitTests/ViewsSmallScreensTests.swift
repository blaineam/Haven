import XCTest
import SwiftUI
@testable import HavenUITestHost

/// Smaller screens and the rules behind them: story captions on the wire, connection requests and
/// the blocklist, circle removals that sync, the multi-circle picker and the schedule sheet.
@MainActor
final class ViewsSmallScreensTests: XCTestCase {
    override func setUp() async throws {
        _ = await Harness.feed()
        ViewBench.reset()
    }

    private func hex() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }

    // MARK: Story captions

    func testACaptionAndItsFramingSurviveTheWire() {
        var spec = StoryCaptions.Spec(color: 2, font: 3, styleRaw: StoryCaptions.Style.neon.rawValue)
        spec.x = 0.25; spec.y = 0.75; spec.size = 1.5
        spec.mediaScale = 0.8; spec.mediaOffX = 0.1; spec.mediaOffY = -0.2; spec.mediaRotation = 0.35
        let wire = StoryCaptions.encode("  hello\nthere  ", spec)
        XCTAssertTrue(StoryCaptions.hasSpec(wire))
        let back = StoryCaptions.decode(wire)
        XCTAssertEqual(back.text, "hello\nthere")
        XCTAssertEqual(back.spec, spec)
    }

    func testNoCaptionTravelsOnlyWhenTheMediaWasReframed() {
        XCTAssertEqual(StoryCaptions.encode("   ", StoryCaptions.Spec()), "")
        var framed = StoryCaptions.Spec()
        framed.mediaScale = 1.4
        XCTAssertEqual(StoryCaptions.decode(StoryCaptions.encode("", framed)).spec.mediaScale, 1.4, accuracy: 0.001)
    }

    func testOlderAndUnmarkedStoryBodiesStillRead() {
        XCTAssertEqual(StoryCaptions.decode("plain words").text, "plain words")
        XCTAssertFalse(StoryCaptions.hasSpec("plain words"))
        // The six-field form kept a highlight bit where the style is now.
        let lit = StoryCaptions.decode("\u{1}1,0,1,0.5,0.5,1.0\u{1}old")
        XCTAssertEqual(lit.spec.style, .highlight)
        XCTAssertEqual(StoryCaptions.decode("\u{1}1,0,0,0.5,0.5,1.0\u{1}old").spec.style, .glow)
        XCTAssertEqual(StoryCaptions.decode("\u{1}garbage\u{1}x").text, "\u{1}garbage\u{1}x")
    }

    func testStylesAndFontsCycleAndEveryOneDraws() async {
        var spec = StoryCaptions.Spec()
        let start = spec.font
        for _ in StoryCaptions.fontStyles { spec.cycleFont() }
        XCTAssertEqual(spec.font, start)
        for style in StoryCaptions.Style.allCases {
            spec.styleRaw = style.rawValue
            XCTAssertFalse(style.label.isEmpty)
            XCTAssertFalse(style.icon.isEmpty)
            XCTAssertEqual(StoryCaptions.bgColor(spec) != nil, style == .highlight)
            await ViewBench.renderDrawn(
                VStack {
                    StyledCaption(text: "two\nlines", spec: spec)
                    Text("preview").foregroundStyle(StoryCaptions.textColor(spec)).modifier(CaptionStyleEffect(spec: spec))
                }.padding(20).background(Color.gray), height: 200)
        }
        // Out-of-range choices from a newer client are clamped, not a crash.
        spec.color = 99; spec.font = 99; spec.styleRaw = 99
        XCTAssertEqual(spec.style, .glow)
        await ViewBench.renderDrawn(StyledCaption(text: "clamped", spec: spec).padding().background(Color.gray), height: 120)
        await ViewBench.renderDrawn(CaptionColorRow(spec: .constant(spec)).background(Color.gray), height: 80)
    }

    // MARK: Connection requests, blocking and circle removals

    func testABlockedPersonCannotAskAgainAndTheScreensListThem() async {
        let store = ConnectionsStore.shared
        let id = hex()
        let request = ConnectionRequest(idHex: id, name: "Robin", bundle: Data([1]), safetyWords: ["alpha", "bravo", "charlie"])
        store.addPending(request)
        store.addPending(request)
        XCTAssertEqual(store.pending.filter { $0.idHex == id }.count, 1, "asked twice, listed once")
        await ViewBench.renderDrawn(ConnectionRequestsView(), height: 600)

        store.block(id)
        defer { store.unblock(id) }
        XCTAssertTrue(store.isBlocked(id))
        XCTAssertFalse(store.pending.contains { $0.idHex == id })
        store.addPending(request)
        XCTAssertFalse(store.pending.contains { $0.idHex == id }, "blocked people cannot come back")
        await ViewBench.renderDrawn(BlockedPeopleView(), height: 600)

        store.unblock(id)
        store.addPending(request)
        XCTAssertTrue(store.pending.contains { $0.idHex == id })
        store.removePending(id)
        XCTAssertTrue(store.sharesHistory(id))
    }

    func testTheNewerOfARemovalAndAReAddWins() {
        let store = ConnectionsStore.shared
        let id = hex(), circle = "circle-\(hex())"
        let key = "\(circle)|\(id)"
        XCTAssertFalse(store.isRemovedFromCircle(id, circleId: circle))
        store.removeFromCircle(id, circleId: circle)
        XCTAssertTrue(store.isRemovedFromCircle(id, circleId: circle))
        XCTAssertEqual(store.removedHexes(inCircle: circle), [id])
        XCTAssertTrue(store.mergeReaddedAt(key, ms: 1), "an old re-add from another device changes nothing")
        let later = UInt64(Date().timeIntervalSince1970 * 1000) + 60_000
        XCTAssertFalse(store.mergeReaddedAt(key, ms: later))
        XCTAssertFalse(store.isRemovedFromCircle(id, circleId: circle))
        XCTAssertFalse(store.mergeRemovedAt(key, ms: later - 1), "a stale removal cannot sever them again")
        XCTAssertTrue(store.mergeRemovedAt(key, ms: later + 1))
        store.clearCircleRemoval(id, circleId: circle)
        XCTAssertTrue(store.removedHexes(inCircle: circle).count <= 1)
    }

    // MARK: Screens

    func testTheMultiCirclePickerAndScheduleSheetDraw() async {
        // A sheet with its own navigation reports no fitting size off screen: judge what it painted.
        let picker = await ViewBench.render(CirclePostPicker(activeId: "default", onPost: { _ in }), height: 600)
        XCTAssertGreaterThan(ViewBench.colours(picker), 1)
        let queue = ScheduledStore.shared
        queue.schedule(circleId: "default", isDM: false, body: "later on", media: [], at: Date().addingTimeInterval(7200))
        defer { for item in queue.items where item.body == "later on" { queue.cancel(item.id) } }
        await ViewBench.renderDrawn(SchedulePicker(circleId: "default", isDM: false, onSchedule: { _ in }), height: 700)
        _ = await ViewBench.render(CircleUpgradeBanner(circleId: "default"), height: 300)
        await ViewBench.renderDrawn(OnboardingView(profile: ProfileStore.shared, accountStore: AccountStore()), height: 800)
    }

    func testSignInCodesFollowTheStandard() {
        // RFC 7636, appendix B.
        XCTAssertEqual(PKCE.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"), "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let a = PKCE.verifier(), b = PKCE.verifier()
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a.count, 43)
        XCTAssertNil(a.rangeOfCharacter(from: CharacterSet(charactersIn: "+/=")))
    }
}
