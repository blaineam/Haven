import SwiftUI
import CoreGraphics
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

// MARK: - Screenshot / demo launch routing
//
// The App Store / portfolio screenshot pipeline (Tools/capture_screenshots.sh →
// _shared/update-screenshots.sh) launches the app in the simulator with a set of
// launch-environment flags so each scene can be captured deterministically and
// WITHOUT any real data:
//
//   HAVEN_DEMO=1            seed the PII-free synthetic dataset (DemoSeeder)
//   HAVEN_SKIP_ONBOARDING=1 jump straight into the app (no onboarding flow)
//   HAVEN_NO_NET=1          talk to NOTHING — no iroh node, no relay HTTP, no Multipeer, no
//                           push, no S3 (offline, fast, deterministic). See `HavenNet`.
//   HAVEN_TAB=<circle|messages|you>   which tab is selected at launch
//   HAVEN_SCENE=<scene>     auto-present a specific scene for its hero shot
//
// Everything here is gated on HAVEN_DEMO so it is impossible to trigger in a real
// build — the synthetic identities, circles, posts, stories, and DMs only ever
// exist when the capture harness asks for them.

/// A deep-link scene the capture harness can ask the app to auto-present.
enum DemoScene: String {
    case feed        // circle feed (default — nothing extra to present)
    case you         // the You profile (default for the `you` tab)
    case messages    // the DM list (default for the `messages` tab)
    case thread      // open the first DM thread
    case story       // full-screen story viewer
    case identity    // the identity switcher / backup sheet
    case call        // an in-progress group call overlay
    case transfer    // UI test: a media placeholder fed simulated peer chunks (QATransferScene)
    case handoff     // UI test: a history handoff waiting on the other device, to cancel
}

enum DemoEnv {
    private static var env: [String: String] { ProcessInfo.processInfo.environment }
    /// True when the PII-free demo dataset should be seeded + shown.
    static var isDemo: Bool {
        // DEBUG-only. A release/TestFlight/App Store build can NEVER run the synthetic demo dataset,
        // so it can't seed a demo identity/profile/contacts into the real store or iCloud Keychain —
        // no matter what env it's launched with. (Screenshots are captured from a debug build.)
        #if DEBUG
        return env["HAVEN_DEMO"] == "1" || UITestMode.impliesDemo
        #else
        return false
        #endif
    }
    /// The scene to auto-present, if any.
    /// DEBUG-only, like `isDemo`: a release build never auto-presents a harness scene.
    static var scene: DemoScene? {
        #if DEBUG
        return env["HAVEN_SCENE"].flatMap(DemoScene.init)
        #else
        return nil
        #endif
    }
}

// MARK: - Demo seeder
//
// Drives the REAL hybrid-PQ social engine with a small cast of fictional people so
// screenshots show a populated, lively app without ever touching real contacts,
// circles, posts, or messages. It does this exactly the way the app does at runtime:
// each "friend" is a full `HavenSocial` identity (a deterministic throwaway seed);
// they handshake into circles, author sealed posts/stories/DMs, and those envelopes
// are `receive()`d into the user's engine — so the feed, reactions, comments, stories
// tray, DM threads, and circle switcher are all genuinely populated, not faked views.

@MainActor
enum DemoSeeder {
    private static var didSeed = false

    /// Friend node ids + the demo circle name, stashed so the `call` scene can spin up a
    /// group-call overlay with the right participants after seeding.
    private(set) static var callParticipants: [String] = []
    private(set) static var callName = "Weekend Crew"

    /// Seed the dataset once. Safe to call repeatedly (idempotent within a launch). The whole
    /// cast — four persona engines, every sealed post, reaction, comment, story and DM — is built
    /// in ONE pass on the engine actor (it is real hybrid-PQ crypto, and it used to run on the
    /// main actor under the first render); only the profile, contacts, media and the read-model
    /// refresh touch the main actor.
    static func seed(feed: FeedStore) async {
        guard DemoEnv.isDemo, !didSeed, let engine = feed.demoEngine else { return }
        didSeed = true

        // ── The user ("me") ───────────────────────────────────────────────────────
        let me = ProfileStore.shared
        me.displayName = "Riley Avery"
        me.emoji = "🌿"
        me.bio = "designer · plant hoarder · weekend hiker 🌄"
        me.link = "rileyavery.studio"
        if let avatar = DemoArt.bundledImage("avatar-me") { me.setAvatar(avatar) }

        // The nudge is a PROBLEM state — "this circle has no relay yet". A seeded circle would
        // trip it (4 members, no relay), so every App Store screenshot would open on a banner
        // advertising something missing. A relay is the normal setup, so the demo starts past it.
        RelayNudgeStore.shared.dismiss("default")

        // ── Demo media (abstract, unmistakably synthetic gradient "photos") ─────────
        DemoArt.installPhotos()

        // ── The cast, the feed, the second circle and the DM threads: the engine pass ──
        let cast = await engine.run { main in DemoSeedEngine.seed(into: main) }
        for p in cast {
            ContactsStore.shared.add(name: p.name, idHex: p.hex)
            ContactsStore.shared.setCard(idHex: p.hex, name: p.name, bio: p.bio, link: "",
                                         avatar: DemoArt.avatarBase64(p.avatar), emoji: p.emoji)
            feed.recordHeard(p.hex)   // shows a live green "Online" dot
        }
        callParticipants = Array(cast.prefix(3).map(\.hex))

        await feed.reloadCircles()
        feed.refresh()
        #if DEBUG
        if KlipyFixture.seeds, let gif = KlipyLink.parse(KlipyFixture.link(0)).map(KlipyFixture.gif) {
            _ = await feed.addCustomEmoji(circleId: "default", name: "charm", imageData: gif, autoFit: false)
            var token: String?
            for _ in 0..<50 where token == nil {   // the set is re-read from the engine a moment later
                token = CustomEmojiStore.shared.circleSet("default").first { $0.name == "charm" }?.token
                if token == nil { try? await Task.sleep(for: .milliseconds(100)) }
            }
            for e in [KlipyFixture.undrawable, ":gone#00000000:", token].compactMap({ $0 }) { for _ in 0..<5 { EmojiStore.shared.record(e) } }
        }
        #endif
        feed.demoPersist()
        #if DEBUG
        let fill = ProcessInfo.processInfo.environment
        if let kind = fill["HAVEN_QA_FILL"], let root = fill["HAVEN_QA_FILL_ROOT"] { await feed.qaPostFill(kind, root: root) }
        #endif
    }

    /// Kick off a demo group-call overlay (used by the `call` scene). Slight delay so the
    /// overlay animates in over the seeded feed.
    static func startDemoCall() {
        guard DemoEnv.isDemo, !callParticipants.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            CallManager.shared.enterDemoCall(participants: callParticipants, name: callName)
        }
    }
}

/// The engine half of the demo seed — pure functions over `HavenSocial` handles, run inside one
/// `Engine.run` pass. Nothing here may touch a main-actor store.
enum DemoSeedEngine {
    /// A fictional person in the demo dataset.
    struct Persona {
        let name: String
        let emoji: String
        let bio: String
        let avatar: String      // bundled synthetic-face asset name (AI-generated, not a real person)
        let seedByte: UInt8     // fills a deterministic 32-byte account seed
        var engine: HavenSocial?
        var hex: String = ""
    }

    /// Drive the whole seed against `main`. Returns the cast that landed (name, card, hex) for the
    /// main actor to register as contacts.
    static func seed(into main: HavenSocial) -> [Persona] {
        let mainHex = main.myNodeHex()
        main.createCircle(id: "default", name: "Your circle")

        // ── The cast ──────────────────────────────────────────────────────────────
        var people = [
            Persona(name: "Maya Quinn",  emoji: "🌸", bio: "ceramics & cold brew",     avatar: "avatar-maya", seedByte: 0xA1),
            Persona(name: "Theo Park",   emoji: "🦊", bio: "trail runner, map nerd",    avatar: "avatar-theo", seedByte: 0xB2),
            Persona(name: "Nina Brooks", emoji: "🦋", bio: "film photography",          avatar: "avatar-nina", seedByte: 0xC3),
            Persona(name: "Sam Rivera",  emoji: "🌊", bio: "surf + sourdough",          avatar: "avatar-sam",  seedByte: 0xD4),
        ]

        for i in people.indices {
            let engine: HavenSocial
            do { engine = try HavenSocial(accountSeed: seedData(people[i].seedByte)) }
            catch { NSLog("DEMO persona engine FAILED: %@", String(describing: error)); continue }
            people[i].engine = engine
            engine.createCircle(id: "default", name: "Your circle")
            // I learn their keys (so I can open their posts) and they learn mine (so they can
            // seal posts to a circle that includes me).
            let hex: String
            do { hex = try main.addContactBundle(circleId: "default", bundle: engine.myBundle()) }
            catch { NSLog("DEMO addContactBundle FAILED: %@", String(describing: error)); continue }
            do { _ = try engine.addContactBundle(circleId: "default", bundle: main.myBundle()) }
            catch { NSLog("DEMO reverse addContactBundle FAILED: %@", String(describing: error)) }
            people[i].hex = hex
        }
        let valid = people.filter { $0.engine != nil && !$0.hex.isEmpty }

        // ── Stories tray (me + two friends) ─────────────────────────────────────────
        story(main, by: valid.first, refs: ["img_demo_sunset"], caption: "golden hour at the cove 🌅", at: mins(40))
        story(main, by: valid.dropFirst().first, refs: ["img_demo_ridge"], caption: "made it to the ridge 🥾", at: mins(95))
        // My own story.
        _ = try? main.post(circleId: "default", body: "studio fuel ☕️", media: ["img_demo_coffee"],
                           music: nil, retentionSecs: 86_400, story: true, muteVideo: false,
                           createdAt: msAgo(mins(20)))

        // ── The circle feed: a lively mix of friends + me, with reactions + comments ─
        // Friend posts (each is sealed by the friend and received into my engine), so the
        // feed is authentically multi-author.
        let p1 = friendPost(main, valid: valid, by: 0, body: "first throw off the new wheel 🪴 obsessed",
                            media: ["img_demo_pottery"], at: mins(180))
        let p2 = friendPost(main, valid: valid, by: 1, body: "12 miles before breakfast. trail magic is real.",
                            media: ["img_demo_trail"], music: track("Sunrun", "The Wanderers"), at: mins(140))
        let p3 = myPost(main, body: "new little corner of the studio came together today 🌿",
                        media: ["img_demo_plant"], at: mins(75))
        let p4 = friendPost(main, valid: valid, by: 2, body: "everyone, meet the newest member of the crew 🐾",
                            media: ["img_demo_pup"], at: mins(30))
        let p5 = friendPost(main, valid: valid, by: 3, body: "glassy water all morning 🛶",
                            media: ["img_demo_kayak"], at: mins(12))
        // A multi-photo post, so the demo actually exercises the CAROUSEL page shape (its own
        // letterbox backdrop per page) and not just the single-media path — the two lay out through
        // different code, and only the single one was represented here.
        _ = friendPost(main, valid: valid, by: 1, body: "a few from the weekend 🌄",
                       media: ["img_demo_ridge", "img_demo_sunset", "img_demo_trail", "img_demo_plant"],
                       at: mins(8))

        // Reactions + comments fan in from the circle. Friends only react to posts they hold,
        // so we feed my posts to them first (done inside the helpers below).
        react(main, valid: valid, targets: p1, emoji: "🔥", by: [1, 2, 3])
        react(main, valid: valid, targets: p1, emoji: "🪴", by: [0])
        comment(main, valid: valid, target: p1, by: 1, body: "the glaze on this!! 😍", at: mins(170))
        comment(main, valid: valid, target: p1, by: 3, body: "teach me your ways", at: mins(165))

        react(main, valid: valid, targets: p2, emoji: "👟", by: [0, 2])
        comment(main, valid: valid, target: p2, by: 0, body: "those views are unreal", at: mins(130))

        react(main, valid: valid, targets: p3, emoji: "🌿", by: [0, 1, 2, 3])
        comment(main, valid: valid, target: p3, by: 2, body: "cozy!! love the light in here", at: mins(60))

        react(main, valid: valid, targets: p4, emoji: "🐶", by: [0, 1, 3])
        react(main, valid: valid, targets: p4, emoji: "❤️", by: [2])
        comment(main, valid: valid, target: p4, by: 0, body: "the FLOOF 😭🐾", at: mins(24))

        react(main, valid: valid, targets: p5, emoji: "🤤", by: [0, 2])
        #if DEBUG
        if KlipyFixture.seeds {
            _ = friendPost(main, valid: valid, by: 0, body: KlipyFixture.link(3), at: mins(7))
            let mine = myPost(main, body: KlipyFixture.link(1), media: [], at: mins(6))   // the cast holds my posts, not each other's
            react(main, valid: valid, targets: mine, emoji: KlipyFixture.undrawable, by: [1])
            comment(main, valid: valid, target: mine, by: 2, body: KlipyFixture.link(5), at: mins(1))
        }
        #endif

        // ── A second circle, so the switcher is populated ───────────────────────────
        let crew = "demo-weekend-crew"
        main.createCircle(id: crew, name: "Weekend Crew")
        for p in valid.prefix(3) {
            _ = try? main.addExistingToCircle(circleId: crew, nodeHex: p.hex)
            p.engine?.createCircle(id: crew, name: "Weekend Crew")
            _ = try? p.engine?.addContactBundle(circleId: crew, bundle: main.myBundle())
        }
        // Epoch-sealed, like every other friend post above: a bare post envelope cannot be opened without
        // the author's key commit, so replay the friend's whole sync bundle (commit + re-sealed events).
        // The bare `receive` this used to do silently dropped the cabin message from Weekend Crew.
        if let friend = valid.first?.engine,
           (try? friend.post(circleId: crew, body: "who's in for the cabin this weekend? ⛰️",
                             media: [], music: nil, retentionSecs: nil, story: false,
                             muteVideo: false, createdAt: msAgo(mins(220)))) != nil {
            for env in friend.syncEnvelopes(circleId: crew) {
                _ = try? main.receive(circleId: crew, envelope: env)
            }
        }
        _ = try? main.post(circleId: crew, body: "me!! bringing the sourdough 🍞", media: [], music: nil,
                           retentionSecs: nil, story: false, muteVideo: false, createdAt: msAgo(mins(210)))

        // ── DM threads (each DM is a private 2-person circle) ───────────────────────
        if valid.count >= 1 { seedDM(main: main, mainHex: mainHex, friend: valid[0], lines: [
            (false, "did you see the new kiln schedule?", mins(300), nil),
            (true,  "yes! booked us both for saturday 🔥", mins(298), nil),
            (false, "you're the best. coffee after?", mins(295), nil),
            (true,  "always ☕️", mins(292), track("Slow Morning", "Wax & Wane")),
        ]) }
        if valid.count >= 2 {
            var lines: [(mine: Bool, body: String, mins: Int, music: TrackRefFfi?)] = [
                (false, "trail conditions look perfect for sunday", mins(500), nil),
                (true,  "sending the gpx now 🗺️", mins(496), nil),
                (false, "🙌", mins(495), nil),
            ]
            #if DEBUG
            if KlipyFixture.seeds { lines += [(false, KlipyFixture.link(5), mins(4), nil), (true, KlipyFixture.link(2), mins(3), nil), (false, KlipyFixture.link(4), mins(2), nil)] }
            #endif
            seedDM(main: main, mainHex: mainHex, friend: valid[1], lines: lines)
        }
        return valid
    }

    // MARK: - Authoring helpers

    /// A friend authors a post into the default circle; it's received into my engine. Returns
    /// the shared post id (so reactions/comments can target it).
    @discardableResult
    private static func friendPost(_ main: HavenSocial, valid: [Persona], by i: Int, body: String,
                                   media: [String] = [], music: TrackRefFfi? = nil, at minutesAgo: Int) -> String? {
        guard valid.indices.contains(i), let engine = valid[i].engine else { return nil }
        let ts = msAgo(minutesAgo)
        guard (try? engine.post(circleId: "default", body: body, media: media, music: music,
                                retentionSecs: nil, story: false, muteVideo: false, createdAt: ts)) != nil else {
            NSLog("DEMO friendPost: post() FAILED for persona %d", i); return nil
        }
        // Epoch-sealed events can only be opened with the AUTHOR's key commit — replay the friend's
        // sync bundle (commit + re-sealed events) into my engine, exactly like a real hello
        // back-fill does. (A bare post envelope alone stopped opening once group keying required
        // the commit, which is why the demo cast silently vanished from the feed.)
        replayIntoMain(main, from: engine)
        let id = idForCreatedAt(main, ts)
        if id == nil { NSLog("DEMO friendPost: persona %d post did not land after sync replay", i) }
        return id
    }

    /// I author a post into the default circle. Returns its id.
    @discardableResult
    private static func myPost(_ main: HavenSocial, body: String, media: [String] = [],
                              music: TrackRefFfi? = nil, at minutesAgo: Int) -> String? {
        let ts = msAgo(minutesAgo)
        guard (try? main.post(circleId: "default", body: body, media: media, music: music,
                              retentionSecs: nil, story: false, muteVideo: false, createdAt: ts)) != nil
        else { return nil }
        return idForCreatedAt(main, ts)
    }

    /// Friends react to a target post. `by` are indices into `valid`.
    private static func react(_ main: HavenSocial, valid: [Persona], targets id: String?, emoji: String, by: [Int]) {
        guard let id else { return }
        for i in by {
            guard valid.indices.contains(i), let engine = valid[i].engine else { continue }
            // Ensure the friend holds the target post (receive my circle's envelopes once).
            ensureHasCircleHistory(main: main, friend: engine)
            if let env = try? engine.react(circleId: "default", target: id, emoji: emoji, createdAt: msAgo(mins(5))) {
                _ = try? main.receive(circleId: "default", envelope: env)
                replayIntoMain(main, from: engine)   // their key may have rolled since their last post: bring the commit too
            }
        }
    }

    private static func comment(_ main: HavenSocial, valid: [Persona], target id: String?, by i: Int,
                                body: String, at minutesAgo: Int) {
        guard let id, valid.indices.contains(i), let engine = valid[i].engine else { return }
        ensureHasCircleHistory(main: main, friend: engine)
        if let env = try? engine.comment(circleId: "default", target: id, body: body, media: [], createdAt: msAgo(minutesAgo)) {
            _ = try? main.receive(circleId: "default", envelope: env)
            replayIntoMain(main, from: engine)
        }
    }

    /// Replay my whole default-circle history into a friend's engine so they can react/comment on
    /// my posts (idempotent — receiving a known envelope is a no-op).
    private static func ensureHasCircleHistory(main: HavenSocial, friend: HavenSocial) {
        for env in main.syncEnvelopes(circleId: "default") {
            _ = try? friend.receive(circleId: "default", envelope: env)
        }
    }

    /// Replay a friend's default-circle sync bundle (their epoch KEY COMMIT + re-sealed events)
    /// into my engine — what a real hello back-fill delivers. Idempotent.
    private static func replayIntoMain(_ main: HavenSocial, from friend: HavenSocial) {
        for env in friend.syncEnvelopes(circleId: "default") {
            _ = try? main.receive(circleId: "default", envelope: env)
        }
    }

    private static func story(_ main: HavenSocial, by persona: Persona?, refs: [String], caption: String, at minutesAgo: Int) {
        guard let engine = persona?.engine else { return }
        if (try? engine.post(circleId: "default", body: caption, media: refs, music: nil,
                             retentionSecs: 86_400, story: true, muteVideo: false, createdAt: msAgo(minutesAgo))) != nil {
            replayIntoMain(main, from: engine)   // commit + re-sealed events (see friendPost)
        }
    }

    /// Build a two-person DM circle and a short back-and-forth thread.
    private static func seedDM(main: HavenSocial, mainHex: String, friend: Persona,
                               lines: [(mine: Bool, body: String, mins: Int, music: TrackRefFfi?)]) {
        guard let engine = friend.engine else { return }
        let dmId = "dm:" + [mainHex, friend.hex].sorted().joined(separator: "-")
        main.createCircle(id: dmId, name: friend.name)
        _ = try? main.addExistingToCircle(circleId: dmId, nodeHex: friend.hex)
        engine.createCircle(id: dmId, name: "Riley Avery")
        _ = try? engine.addContactBundle(circleId: dmId, bundle: main.myBundle())
        for line in lines {
            let ts = msAgo(line.mins)
            if line.mine {
                _ = try? main.post(circleId: dmId, body: line.body, media: [], music: line.music,
                                   retentionSecs: nil, story: false, muteVideo: false, createdAt: ts)
            } else if (try? engine.post(circleId: dmId, body: line.body, media: [], music: line.music,
                                        retentionSecs: nil, story: false, muteVideo: false, createdAt: ts)) != nil {
                // Epoch-sealed: replay the friend's DM sync bundle (their key commit + events).
                for env in engine.syncEnvelopes(circleId: dmId) {
                    _ = try? main.receive(circleId: dmId, envelope: env)
                }
            }
        }
    }

    // MARK: - Small utilities

    private static func idForCreatedAt(_ main: HavenSocial, _ ts: UInt64) -> String? {
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        return main.feed(circleId: "default", nowMs: now, viewerRetentionSecs: nil)
            .first { $0.createdAt == ts }?.id
    }

    private static func track(_ title: String, _ artist: String) -> TrackRefFfi {
        TrackRefFfi(catalogId: "demo-\(title)", title: title, artist: artist, artworkUrl: "", durationMs: 192_000)
    }

    private static func mins(_ m: Int) -> Int { m }
    private static func msAgo(_ minutesAgo: Int) -> UInt64 {
        UInt64(max(0, Date().timeIntervalSince1970 - Double(minutesAgo) * 60) * 1000)
    }

    /// A deterministic 32-byte account seed from a single distinguishing byte.
    private static func seedData(_ b: UInt8) -> Data {
        var d = Data(count: 32)
        for i in 0..<32 { d[i] = b &+ UInt8(i) }
        return d
    }
}

// MARK: - Demo art
//
// Demo imagery is bundled with the app (HavenApp/DemoAssets) and loaded by name:
//   • post/story photos — real, royalty-free LANDSCAPE / OBJECT / FOOD / PET photographs
//     with NO identifiable people, so nothing here is PII.
//   • avatars — AI-GENERATED faces (StyleGAN, thispersondoesnotexist-style). They look
//     like real profile photos but depict no real person, so they're PII-free too.
// A gradient is used only as a last-ditch fallback if an asset is somehow missing.

@MainActor
enum DemoArt {
    /// ref → bundled photo asset name. These fill the demo posts/stories.
    private static let photoMap: [(ref: String, asset: String)] = [
        ("img_demo_sunset",  "photo-sunset"),
        ("img_demo_ridge",   "photo-ridge"),
        ("img_demo_pottery", "photo-pottery"),
        ("img_demo_trail",   "photo-trail"),
        ("img_demo_plant",   "photo-plant"),
        ("img_demo_pup",     "photo-pup"),
        ("img_demo_coffee",  "photo-coffee"),
        ("img_demo_kayak",  "photo-kayak"),
    ]

    /// Install the demo photos into MediaStore under fixed refs (idempotent).
    static func installPhotos() {
        for (ref, asset) in photoMap where !MediaStore.shared.has(ref) {
            if let img = bundledImage(asset), let data = img.jpegData(compressionQuality: 0.9) {
                MediaStore.shared.store(ref, data, seeding: true)
            } else if let img = fallbackGradient(), let data = img.jpegData(compressionQuality: 0.9) {
                MediaStore.shared.store(ref, data, seeding: true)   // only if the bundled asset is missing
            }
        }
    }

    /// Load a bundled demo image (`<name>.jpg` in the app bundle).
    static func bundledImage(_ name: String) -> PlatformImage? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "jpg"),
              let data = try? Data(contentsOf: url) else { return nil }
        return PlatformImage(data: data)
    }

    /// Base64 of a bundled avatar JPEG, for riding a contact's signed profile card.
    static func avatarBase64(_ name: String) -> String {
        guard let url = Bundle.main.url(forResource: name, withExtension: "jpg"),
              let data = try? Data(contentsOf: url) else { return "" }
        return data.base64EncodedString()
    }

    /// Last-ditch placeholder if a bundled asset is missing — a soft gradient.
    private static func fallbackGradient(w: Int = 1080, h: Int = 1350) -> PlatformImage? {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let grad = CGGradient(colorsSpace: cs,
                                    colors: [CGColor(colorSpace: cs, components: [0.40, 0.62, 0.82, 1])!,
                                             CGColor(colorSpace: cs, components: [0.20, 0.30, 0.50, 1])!] as CFArray,
                                    locations: [0, 1]) else { return nil }
        ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: h), end: CGPoint(x: w, y: 0), options: [])
        return ctx.makeImage().map { PlatformImage(cgImage: $0) }
    }
}
