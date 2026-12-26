import XCTest

/// The custom-emoji / GIF-reaction grammar, ':' autocomplete, animated-image sniffing, and the calm
/// animation policy + playback state machine — pure logic (docs/GIFS-AND-CUSTOM-EMOJI.md).
final class EmojiGrammarTests: XCTestCase {
    private let ref = "img_ab12cd34ef56" + String(repeating: "0", count: 48)
    private func entry(_ name: String, ref r: String? = nil, animated: Bool = false) -> EmojiSetEntry {
        let rr = r ?? ref
        return EmojiSetEntry(name: name, ref: rr, animated: animated, width: 64, height: 64, bytes: 900,
                             author: "a", token: EmojiToken.make(name: name, ref: rr) ?? "")
    }

    // MARK: most used

    /// "Frequently used" once drew a custom emoji as its code (":charm#1b87c20b:"). It is offered only where it can be
    /// drawn as its picture, and nothing else that would read as code ever is.
    func testFrequentEmojiOffersOnlyWhatCanBeDrawn() {
        let counts = [":charm#1b87c20b:": 9, "\u{1FAEB}": 8, "gif:img_ab": 7, ":half": 6, "🎉": 5, "🦊": 5, "": 4]
        let none = FrequentEmoji.rank(counts, limit: 4, canDraw: { $0 != "\u{1FAEB}" }) { _, _ in false }
        XCTAssertEqual(none, ["🎉", "🦊", "❤️", "😂"], "without its picture it is left out, and the defaults top up without repeating")
        let with = FrequentEmoji.rank(counts, limit: 3, canDraw: { $0 != "\u{1FAEB}" }) { name, ref8 in name == "charm" && ref8 == "1b87c20b" }
        XCTAssertEqual(with, [":charm#1b87c20b:", "🎉", "🦊"])
        XCTAssertEqual(FrequentEmoji.rank(["\u{1FAEB}": 2], limit: 1) { _, _ in false }, ["\u{1FAEB}"], "a newer system draws it")
        XCTAssertEqual(FrequentEmoji.rank([:], limit: 10) { _, _ in false }, FrequentEmoji.defaults)
    }

    // MARK: names

    func testNameRules() {
        XCTAssertTrue(EmojiName.isValid("party-parrot_2"))
        XCTAssertFalse(EmojiName.isValid(""))
        XCTAssertFalse(EmojiName.isValid("Party"))
        XCTAssertFalse(EmojiName.isValid("a b"))
        XCTAssertFalse(EmojiName.isValid(String(repeating: "a", count: 33)))
        XCTAssertTrue(EmojiName.isValid(String(repeating: "a", count: 32)))
        XCTAssertEqual(EmojiName.problem("", existing: []), .empty)
        XCTAssertEqual(EmojiName.problem("Bad", existing: []), .invalid)
        XCTAssertEqual(EmojiName.problem("ok", existing: ["ok"]), .taken)
        XCTAssertNil(EmojiName.problem("ok", existing: ["no"]))
    }

    func testSuggestedNameFromFilename() {
        XCTAssertEqual(EmojiName.suggested(fromFilename: "Party Parrot.GIF"), "party_parrot")
        XCTAssertEqual(EmojiName.suggested(fromFilename: "  --Ship It!!.png"), "--ship_it")
        XCTAssertEqual(EmojiName.suggested(fromFilename: String(repeating: "x", count: 50) + ".gif").count, 32)
        XCTAssertTrue(EmojiName.isValid(EmojiName.suggested(fromFilename: "Ünïcode name.webp")))
    }

    // MARK: tokens

    func testRef8MatchesTheCoreRule() {
        // Rust: first 8 ASCII hex digits of the whole ref string — "img_" contributes none.
        XCTAssertEqual(EmojiToken.ref8(of: ref), "ab12cd34")
        XCTAssertEqual(EmojiToken.ref8(of: "ABCDEF0123"), "abcdef01")
        XCTAssertNil(EmojiToken.ref8(of: "img_xyz"))
        XCTAssertEqual(EmojiToken.make(name: "ship", ref: ref), ":ship#ab12cd34:")
        XCTAssertNil(EmojiToken.make(name: "Ship", ref: ref))
    }

    func testSegmentsSplitTokensFromText() {
        let s = EmojiToken.segments("hi :ship#ab12cd34: and :b#00000000:!")
        XCTAssertEqual(s, [.text("hi "), .emoji(name: "ship", ref8: "ab12cd34"), .text(" and "),
                           .emoji(name: "b", ref8: "00000000"), .text("!")])
        XCTAssertEqual(EmojiToken.segments("plain"), [.text("plain")])
        XCTAssertEqual(EmojiToken.segments(""), [])
    }

    func testMalformedTokensStayText() {
        for bad in [":ship#ab12cd3:", ":Ship#ab12cd34:", ":ship#zzzzzzzz:", ":#ab12cd34:", "ship#ab12cd34:", ":ship#ab12cd34"] {
            XCTAssertEqual(EmojiToken.segments(bad), [.text(bad)], bad)
        }
    }

    func testPlainFallbackAndJumbo() {
        XCTAssertEqual(EmojiToken.plain("yo :ship#ab12cd34: ok"), "yo :ship: ok")
        XCTAssertNotNil(EmojiToken.jumboEmoji(":a#00000001: :b#00000002:"))
        XCTAssertEqual(EmojiToken.jumboEmoji(":a#00000001::b#00000002::c#00000003:")?.count, 3)
        XCTAssertNil(EmojiToken.jumboEmoji(":a#00000001::b#00000002::c#00000003::d#00000004:"), "four is not jumbo")
        XCTAssertNil(EmojiToken.jumboEmoji("hi :a#00000001:"))
        XCTAssertNil(EmojiToken.jumboEmoji("nothing"))
    }

    func testRewriteForSend() {
        let set = [entry("ship"), entry("b", ref: "img_00000000" + String(repeating: "1", count: 52))]
        XCTAssertEqual(EmojiToken.rewriteForSend("go :ship: now", set: set), "go :ship#ab12cd34: now")
        XCTAssertEqual(EmojiToken.rewriteForSend(":ship::b:", set: set), ":ship#ab12cd34::b#00000000:", "adjacent tokens")
        XCTAssertEqual(EmojiToken.rewriteForSend(":nope: :ship:", set: set), ":nope: :ship#ab12cd34:", "unknown names stay as typed")
        XCTAssertEqual(EmojiToken.rewriteForSend("12:30:45", set: set), "12:30:45", "times are untouched")
        XCTAssertEqual(EmojiToken.rewriteForSend("see https://x.y/z:ship:", set: set), "see https://x.y/z:ship#ab12cd34:",
                       "a name in the set always rewrites; URLs without one never do")
        XCTAssertEqual(EmojiToken.rewriteForSend("already :ship#ab12cd34:", set: set), "already :ship#ab12cd34:", "tokens pass through")
        XCTAssertEqual(EmojiToken.rewriteForSend(":ship:", set: []), ":ship:")
        XCTAssertEqual(EmojiToken.rewriteForSend("no colons", set: set), "no colons")
    }

    func testResolvePinsTheImageByRef8() {
        let a = entry("party", ref: "img_aaaaaaaa" + String(repeating: "1", count: 52))
        let b = entry("party", ref: "img_bbbbbbbb" + String(repeating: "2", count: 52))
        XCTAssertEqual(EmojiToken.resolve(name: "party", ref8: "bbbbbbbb", in: [a, b])?.ref, b.ref, "ref8 picks the exact image")
        XCTAssertEqual(EmojiToken.resolve(name: "renamed", ref8: "aaaaaaaa", in: [a, b])?.ref, a.ref, "the name is only a hint")
        XCTAssertNil(EmojiToken.resolve(name: "party", ref8: "cccccccc", in: [a, b]))
    }

    // MARK: autocomplete

    func testAutocompleteQuery() {
        XCTAssertEqual(EmojiAutocomplete.activeQuery(in: "hi :par"), "par")
        XCTAssertEqual(EmojiAutocomplete.activeQuery(in: ":p"), "p")
        XCTAssertNil(EmojiAutocomplete.activeQuery(in: "12:30"), "a time is not an emoji")
        XCTAssertNil(EmojiAutocomplete.activeQuery(in: "http://x"), "a URL is not an emoji")
        XCTAssertNil(EmojiAutocomplete.activeQuery(in: "hi :"))
        XCTAssertNil(EmojiAutocomplete.activeQuery(in: "hi :par ty"))
        XCTAssertNil(EmojiAutocomplete.activeQuery(in: "hi :Par"))
        XCTAssertNil(EmojiAutocomplete.activeQuery(in: "no colon"))
    }

    func testAutocompleteMatchingAndCompletion() {
        let set = [entry("party"), entry("parrot"), entry("super-party"), entry("ship")]
        XCTAssertEqual(EmojiAutocomplete.matches("par", in: set).map(\.name), ["party", "parrot", "super-party"], "prefix first, then contains")
        XCTAssertEqual(EmojiAutocomplete.matches("PAR", in: set).count, 3)
        XCTAssertTrue(EmojiAutocomplete.matches("", in: set).isEmpty)
        XCTAssertEqual(EmojiAutocomplete.matches("a", in: set, limit: 2).count, 2)
        XCTAssertEqual(EmojiAutocomplete.completing("hi :par", with: "party"), "hi :party: ")
    }

    // MARK: reactions

    func testReactionKinds() {
        XCTAssertEqual(ReactionKind.parse("❤️"), .unicode("❤️"))
        XCTAssertEqual(ReactionKind.parse(":ship#ab12cd34:"), .custom(name: "ship", ref8: "ab12cd34"))
        XCTAssertEqual(ReactionKind.parse("gif:img_abc-123_X"), .gif(ref: "img_abc-123_X"))
        for bad in ["", ":x:", ":Bad#ab12cd34:", ":ok#zzzzzzzz:", "gif:", "gif:a b", "a\nb", String(repeating: "x", count: 97), ":ship#ab12cd34: x"] {
            XCTAssertNil(ReactionKind.parse(bad), bad)
        }
        XCTAssertEqual(ReactionKind.gifReaction(forRef: "img_abc"), "gif:img_abc")
        XCTAssertNil(ReactionKind.gifReaction(forRef: "bad ref"))
        XCTAssertEqual(ReactionKind.activityText(":ship#ab12cd34:"), ":ship:")
        XCTAssertEqual(ReactionKind.activityText("gif:img_abc"), "GIF")
        XCTAssertEqual(ReactionKind.activityText("🔥"), "🔥")
        XCTAssertEqual(ReactionKind.activityText(nil), "👍")
    }

    // MARK: sniffing

    private func gifHeader() -> Data { Data("GIF89a".utf8) + Data(repeating: 0, count: 32) }
    private func webp(animated: Bool) -> Data {
        var d = Data("RIFF".utf8) + Data([0, 0, 0, 0]) + Data("WEBP".utf8)
        d += Data("VP8X".utf8) + Data([10, 0, 0, 0]) + Data([animated ? 0x02 : 0x00]) + Data(repeating: 0, count: 9)
        return d
    }
    private func png(animated: Bool) -> Data {
        var d = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        d += Data([0, 0, 0, 13]) + Data("IHDR".utf8) + Data(repeating: 0, count: 13 + 4)
        if animated { d += Data([0, 0, 0, 8]) + Data("acTL".utf8) + Data(repeating: 0, count: 8 + 4) }
        d += Data([0, 0, 0, 0]) + Data("IDAT".utf8) + Data(repeating: 0, count: 4)
        return d
    }

    func testSniffsAnimatedFormats() {
        XCTAssertEqual(AnimatedImageSniffer.kind(of: gifHeader()), .gif)
        XCTAssertEqual(AnimatedImageSniffer.kind(of: webp(animated: true)), .animatedWebP)
        XCTAssertEqual(AnimatedImageSniffer.kind(of: webp(animated: false)), .staticImage)
        XCTAssertEqual(AnimatedImageSniffer.kind(of: png(animated: true)), .apng)
        XCTAssertEqual(AnimatedImageSniffer.kind(of: png(animated: false)), .staticImage)
        XCTAssertEqual(AnimatedImageSniffer.kind(of: Data([0xFF, 0xD8, 0xFF, 0xE0] + [UInt8](repeating: 0, count: 20))), .staticImage)
        XCTAssertNil(AnimatedImageSniffer.kind(of: Data([1, 2, 3])), "too short to be an image")
        XCTAssertTrue(AnimatedImageSniffer.isAnimated(gifHeader()))
        XCTAssertFalse(AnimatedImageSniffer.isAnimated(png(animated: false)))
        XCTAssertFalse(AnimatedImageSniffer.isAnimated(Data()))
    }

    // MARK: policy

    func testEffectivePolicy() {
        XCTAssertEqual(AnimationPolicy.effective(MotionContext()), .autoplay)
        XCTAssertEqual(AnimationPolicy.effective(MotionContext(mode: .tapToPlay)), .tapToPlay)
        XCTAssertEqual(AnimationPolicy.effective(MotionContext(mode: .never)), .never)
        XCTAssertEqual(AnimationPolicy.effective(MotionContext(reduceMotion: true)), .tapToPlay)
        XCTAssertEqual(AnimationPolicy.effective(MotionContext(lowPower: true)), .tapToPlay)
        XCTAssertEqual(AnimationPolicy.effective(MotionContext(lowData: true)), .tapToPlay)
        XCTAssertEqual(AnimationPolicy.effective(MotionContext(mode: .never, reduceMotion: true)), .never, "never stays never")
        XCTAssertFalse(AnimationPolicy.fetchesAnimatedFrames(MotionContext(lowData: true)))
        XCTAssertTrue(AnimationPolicy.fetchesAnimatedFrames(MotionContext(mode: .tapToPlay, lowData: true)))
        XCTAssertTrue(AnimationPolicy.fetchesAnimatedFrames(MotionContext()))
        XCTAssertFalse(AnimationPolicy.fetchesAnimatedFrames(MotionContext(mode: .never)))
    }

    func testRunDurationIsTwoLoopsOrThreeSecondsCappedAtSix() {
        XCTAssertEqual(AnimationPolicy.runDuration(loop: 0.5), 3, "short loops run 3 s")
        XCTAssertEqual(AnimationPolicy.runDuration(loop: 2), 4, "two loops")
        XCTAssertEqual(AnimationPolicy.runDuration(loop: 2.9), 5.8, accuracy: 0.001)
        XCTAssertEqual(AnimationPolicy.runDuration(loop: 10), 6, "capped")
        XCTAssertEqual(AnimationPolicy.runDuration(loop: -1), 3)
    }

    func testFrameSelectionLoopsThenRests() {
        let delays: [TimeInterval] = [0.5, 0.5, 1.0]            // loop = 2 s → run = 4 s
        XCTAssertEqual(AnimationPolicy.frame(atElapsed: 0, delays: delays).index, 0)
        XCTAssertEqual(AnimationPolicy.frame(atElapsed: 0.6, delays: delays).index, 1)
        XCTAssertEqual(AnimationPolicy.frame(atElapsed: 1.5, delays: delays).index, 2)
        XCTAssertEqual(AnimationPolicy.frame(atElapsed: 2.1, delays: delays).index, 0, "second loop")
        XCTAssertFalse(AnimationPolicy.frame(atElapsed: 3.9, delays: delays).finished)
        let done = AnimationPolicy.frame(atElapsed: 4.0, delays: delays)
        XCTAssertTrue(done.finished)
        XCTAssertEqual(done.index, 0, "rests on the poster")
        XCTAssertTrue(AnimationPolicy.frame(atElapsed: 0, delays: [0.1]).finished, "a single frame never plays")
        XCTAssertTrue(AnimationPolicy.frame(atElapsed: 1, delays: []).finished)
    }

    // MARK: playback state machine

    func testPlaybackStartsWhenVisibleAndAutoplayAllowed() {
        var s = PlaybackState()
        s.visibilityChanged(visible: true, now: 10, canAutoplay: true)
        XCTAssertTrue(s.isPlaying)
        XCTAssertEqual(s.elapsed(now: 11.5) ?? -1, 1.5, accuracy: 0.001)
        s.finished()
        XCTAssertFalse(s.isPlaying)
        XCTAssertNil(s.elapsed(now: 20))
    }

    func testNoAutoplayLeavesItResting() {
        var s = PlaybackState()
        s.visibilityChanged(visible: true, now: 0, canAutoplay: false)
        XCTAssertFalse(s.isPlaying)
        s.tapped(now: 5)
        XCTAssertTrue(s.isPlaying, "a tap plays from the start")
        XCTAssertEqual(s.elapsed(now: 6) ?? -1, 1, accuracy: 0.001)
    }

    func testQuickScrollAwayResumesLongAbsenceReplays() {
        var s = PlaybackState()
        s.visibilityChanged(visible: true, now: 0, canAutoplay: true)
        s.visibilityChanged(visible: false, now: 2, canAutoplay: true)      // 2 s in, scrolled away
        XCTAssertFalse(s.isPlaying, "frozen off screen")
        s.visibilityChanged(visible: true, now: 2.5, canAutoplay: true)     // back within 1 s
        XCTAssertEqual(s.elapsed(now: 2.5) ?? -1, 2, accuracy: 0.001, "resumes the same run")

        s.finished()
        s.visibilityChanged(visible: false, now: 10, canAutoplay: true)
        s.visibilityChanged(visible: true, now: 10.5, canAutoplay: true)
        XCTAssertFalse(s.isPlaying, "a quick return after a finished run stays at rest")

        s.visibilityChanged(visible: false, now: 11, canAutoplay: true)
        s.visibilityChanged(visible: true, now: 13, canAutoplay: true)      // ≥ 1 s away
        XCTAssertTrue(s.isPlaying, "re-entry after a real absence plays again")
        XCTAssertEqual(s.elapsed(now: 13) ?? -1, 0, accuracy: 0.001)
    }

    func testGrantAutoplayOnlyOnceWhileVisible() {
        var s = PlaybackState()
        s.grantAutoplay(now: 1)
        XCTAssertFalse(s.isPlaying, "not visible, nothing to grant")
        s.visibilityChanged(visible: true, now: 2, canAutoplay: false)      // visible but not the arbiter's pick
        s.grantAutoplay(now: 3)
        XCTAssertTrue(s.isPlaying)
        s.finished()
        s.grantAutoplay(now: 9)
        XCTAssertFalse(s.isPlaying, "a finished run is not granted again")
        s.stop()
        XCTAssertFalse(s.isPlaying)
    }

    // MARK: arbiter

    func testOnlyTheMostVisibleLargeImagePlays() {
        typealias C = AnimationArbiter.Candidate
        let cands = [C(id: "a", fraction: 0.6, wantsToPlay: true), C(id: "b", fraction: 0.9, wantsToPlay: true), C(id: "c", fraction: 0.3, wantsToPlay: true)]
        XCTAssertEqual(AnimationArbiter.winner(current: nil, candidates: cands), "b")
        // The current winner keeps playing while still visible, even if another is now more visible.
        XCTAssertEqual(AnimationArbiter.winner(current: "a", candidates: cands), "a")
        // …until it finishes (no longer wants to play), then the next most visible takes over.
        let after = [C(id: "a", fraction: 0.6, wantsToPlay: false), C(id: "b", fraction: 0.9, wantsToPlay: true)]
        XCTAssertEqual(AnimationArbiter.winner(current: "a", candidates: after), "b")
        // Below half visible never wins; ties break by id so the pick is stable.
        XCTAssertNil(AnimationArbiter.winner(current: nil, candidates: [C(id: "z", fraction: 0.4, wantsToPlay: true)]))
        XCTAssertEqual(AnimationArbiter.winner(current: nil, candidates: [C(id: "y", fraction: 0.8, wantsToPlay: true), C(id: "x", fraction: 0.8, wantsToPlay: true)]), "x")
        XCTAssertNil(AnimationArbiter.winner(current: nil, candidates: []))
    }
}

/// Lock-screen copy never shows wire syntax for a custom emoji or a GIF reaction.
final class EmojiBannerCopyTests: XCTestCase {
    func testBannersReadCustomEmojiAsTextNotTokens() {
        let post = PushBanner.forPost(circleId: "default", circleName: "Fam", body: "see :party#ab12cd34: now", media: [], story: false)
        XCTAssertEqual(post.body, "Fam: see :party: now")
        let comment = PushBanner.forComment(body: ":ok#00000001: yes", circleId: "default", circleName: "Fam")
        XCTAssertEqual(comment.body, "Commented in Fam: :ok: yes")
        XCTAssertEqual(PushBanner.forReaction(emoji: ":party#ab12cd34:", circleId: "default").body, "Reacted :party: to your post")
        XCTAssertEqual(PushBanner.forReaction(emoji: "gif:img_abc", circleId: "dm:x").body, "Reacted GIF to your message")
        XCTAssertEqual(PushBanner.forReaction(emoji: "🔥", circleId: "default").body, "Reacted 🔥 to your post")
        XCTAssertEqual(PushBanner.forReaction(emoji: ":party#ab12cd34:", circleId: "default").emoji, ":party:")
    }
}
