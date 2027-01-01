import XCTest

/// The lists of who a person knows live in sealed side files. What matters: nothing is lost on the way
/// there, nothing readable stays behind, and a list that can't be read is never taken for an empty one.
final class SealedPrefsTests: XCTestCase {
    private var dir: URL!
    private var defaults: UserDefaults!
    private var suite = ""
    private let keys = FixtureStateKeys(stored: Data(repeating: 7, count: 32))
    private let hexA = String(repeating: "ab", count: 32)
    private let hexB = String(repeating: "cd", count: 32)

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("prefs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        suite = "haven.test.sealedPrefs.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }
    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }

    private func open(_ group: SealedPrefs.Group, mayMove: @escaping () -> Bool = { true }) -> SealedPrefs {
        SealedPrefs(group: group, directory: dir, legacy: defaults, vault: FixtureStateKeys.vault(keys), mayMove: mayMove)
    }
    private var peopleFile: URL { dir.appendingPathComponent(SealedPrefs.Group.people.fileName) }
    private var personalFile: URL { dir.appendingPathComponent(SealedPrefs.Group.personal.fileName) }

    private func contacts(_ people: [(hex: String, name: String)]) -> Data {
        try! JSONSerialization.data(withJSONObject: people.map { ["idHex": $0.hex, "name": $0.name] })
    }
    private func names(_ p: SealedPrefs) -> [String] {
        let all = p.data(forKey: "haven.contacts").flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [[String: Any]]
        return (all ?? []).compactMap { $0["name"] as? String }
    }

    // MARK: Moving

    func testTheListsMoveOnceAndNothingReadableStaysBehind() throws {
        defaults.set(contacts([(hexA, "Tracy Example")]), forKey: "haven.contacts")
        defaults.set([hexB: NSNumber(value: UInt64(9))], forKey: "haven.contacts.removedAt.v1")
        XCTAssertEqual(names(open(.people)), ["Tracy Example"])
        XCTAssertNil(defaults.object(forKey: "haven.contacts"))
        XCTAssertNil(defaults.object(forKey: "haven.contacts.removedAt.v1"))
        XCTAssertNil(try Data(contentsOf: peopleFile).range(of: Data("Tracy".utf8)))
        let next = open(.people)   // the next launch
        XCTAssertEqual(names(next), ["Tracy Example"])
        XCTAssertEqual((next.dictionary(forKey: "haven.contacts.removedAt.v1") as? [String: NSNumber])?[hexB]?.uint64Value, 9)
    }

    func testWithoutAKeyTheOldPlaceStaysInUseAndNoKeyIsMinted() {
        for unavailable in [true, false] {   // locked, or none minted yet
            let k = FixtureStateKeys(stored: nil); k.locked = unavailable
            defaults.set(contacts([(hexA, "Tracy")]), forKey: "haven.contacts")
            let p = SealedPrefs(group: .people, directory: dir, legacy: defaults, vault: FixtureStateKeys.vault(k))
            XCTAssertTrue(p.isReadable)
            XCTAssertEqual(names(p), ["Tracy"])
            p.set(contacts([(hexA, "Tracy"), (hexB, "Sam")]), forKey: "haven.contacts")
            XCTAssertEqual(names(p), ["Tracy", "Sam"])
            XCTAssertNotNil(defaults.data(forKey: "haven.contacts"), "what is set meanwhile survives a restart")
            XCTAssertNil(k.stored)
            XCTAssertFalse(FileManager.default.fileExists(atPath: peopleFile.path))
            // The key is there later on: everything moves, the later change included.
            k.stored = Data(repeating: 3, count: 32); k.locked = false
            XCTAssertTrue(p.retry())
            XCTAssertEqual(names(p), ["Tracy", "Sam"])
            XCTAssertNil(defaults.object(forKey: "haven.contacts"))
            p.removeAll()
        }
    }

    func testNothingLeavesTheOldPlaceBeforeItMay() {
        defaults.set([hexA], forKey: "haven.blocked")
        var allowed = false
        let p = open(.personal) { allowed }
        XCTAssertEqual(p.array(forKey: "haven.blocked") as? [String], [hexA])
        XCTAssertNotNil(defaults.object(forKey: "haven.blocked"))
        allowed = true
        p.retry()
        XCTAssertNil(defaults.object(forKey: "haven.blocked"))
        XCTAssertEqual(p.array(forKey: "haven.blocked") as? [String], [hexA])
    }

    func testOnlyItsOwnKeysMove() {
        let mine = ["haven.displayName.\(hexA)", "haven.emoji", "haven.profileFieldTs.v1.\(hexA)", "haven.fabric.turnPass",
                    "haven.friendInvites.issued", "haven.circle.nickname", "haven.blocked"]
        for k in mine { XCTAssertTrue(SealedPrefs.Group.personal.owns(k), k) }
        for k in ["haven.emoji.packs.trusted", "haven.emojiCounts", "haven.onboarded", "haven.fabric.turnUrls", "haven.contacts",
                  "haven.circle.biometric", "haven.displayName.short"] {
            XCTAssertFalse(SealedPrefs.Group.personal.owns(k), k)
        }
        defaults.set(true, forKey: "haven.onboarded"); defaults.set("Ari", forKey: "haven.displayName.\(hexA)")
        XCTAssertEqual(open(.personal).string(forKey: "haven.displayName.\(hexA)"), "Ari")
        XCTAssertTrue(defaults.bool(forKey: "haven.onboarded"))
    }

    // MARK: Writing

    func testAChangeIsSealedAndThereOnTheNextLaunch() throws {
        let p = open(.personal)
        p.set("swordfish", forKey: "haven.fabric.turnPass")
        XCTAssertEqual(p.string(forKey: "haven.fabric.turnPass"), "swordfish", "at once, before it is on disk")
        p.flush()
        XCTAssertNil(try Data(contentsOf: personalFile).range(of: Data("swordfish".utf8)))
        XCTAssertNil(defaults.object(forKey: "haven.fabric.turnPass"))
        XCTAssertEqual(open(.personal).string(forKey: "haven.fabric.turnPass"), "swordfish")
        p.removeObject(forKey: "haven.fabric.turnPass"); p.flush()
        XCTAssertNil(open(.personal).string(forKey: "haven.fabric.turnPass"))
    }

    // MARK: Not readable now

    func testAListThatCannotBeReadIsNotAnEmptyOneAndIsNeverWrittenOver() throws {
        let first = open(.people)
        first.set(contacts([(hexA, "Tracy")]), forKey: "haven.contacts"); first.flush()
        let before = try Data(contentsOf: peopleFile)
        keys.locked = true
        let p = open(.people)
        XCTAssertFalse(p.isReadable)
        XCTAssertFalse(p.retry())
        p.set(contacts([(hexB, "Only One")]), forKey: "haven.contacts"); p.flush()
        XCTAssertEqual(try Data(contentsOf: peopleFile), before)
        XCTAssertNil(defaults.object(forKey: "haven.contacts"), "and nothing readable is left in its place")
        keys.locked = false
        XCTAssertTrue(p.retry(), "the stores are told to read again")
        XCTAssertTrue(p.isReadable)
        XCTAssertEqual(names(p), ["Tracy"])
    }

    /// A backup without the sealing key: the file is kept, and the lists start over from what sync brings.
    func testAFileWhoseKeyIsGoneIsMovedAsideAndExcludedFromBackup() throws {
        let first = open(.people)
        first.set(contacts([(hexA, "Tracy")]), forKey: "haven.contacts"); first.flush()
        let sealed = try Data(contentsOf: peopleFile)
        keys.stored = nil
        let p = open(.people)
        XCTAssertTrue(p.isReadable)
        XCTAssertEqual(names(p), [])
        let aside = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix(StateAtRest.privateSetAsidePrefix) }
        XCTAssertEqual(aside.count, 1)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(aside[0])), sealed)
        XCTAssertFalse(StateAtRest.isSetAsideFileName(aside[0]), "it is not the history that is missing")
        XCTAssertEqual(BackupPolicy.exclusionPlan(fileNames: aside, escrowEnabled: true, isSealed: { _ in true })[aside[0]], true)
        p.removeAll()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
    }

    func testTheFilesFollowTheSealedBackupRule() {
        for n in [SealedPrefs.Group.people.fileName, SealedPrefs.Group.personal.fileName, StateAtRest.selfSyncBaseName] {
            func excluded(escrow: Bool, sealed: Bool) -> Bool? {
                BackupPolicy.exclusionPlan(fileNames: [n], escrowEnabled: escrow, isSealed: { _ in sealed })[n]
            }
            XCTAssertEqual(excluded(escrow: true, sealed: true), false, "restores with the key that rides beside it")
            XCTAssertEqual(excluded(escrow: false, sealed: true), true)
            XCTAssertEqual(excluded(escrow: true, sealed: false), true, "still readable: never in a backup")
        }
    }

    // MARK: An older version ran in between

    func testWhatAnOlderVersionWroteIsAddedAndNobodyIsDropped() {
        let first = open(.people)
        first.set(contacts([(hexA, "Tracy"), (hexB, "Sam")]), forKey: "haven.contacts"); first.flush()
        // It found no list, and the person added someone and deleted Sam there.
        let hexC = String(repeating: "ef", count: 32)
        defaults.set(contacts([(hexC, "New Friend"), (hexA, "Placeholder")]), forKey: "haven.contacts")
        defaults.set([hexB: NSNumber(value: UInt64(50))], forKey: "haven.contacts.removedAt.v1")
        let p = open(.people)
        XCTAssertEqual(names(p), ["Tracy", "New Friend"])
        XCTAssertNil(defaults.object(forKey: "haven.contacts"))
        XCTAssertEqual(names(open(.people)), ["Tracy", "New Friend"])
    }

    func testBlockedPeopleStayBlockedAndTheLaterProfileEditCounts() {
        let first = open(.personal)
        first.set([hexA], forKey: "haven.blocked")
        first.set("Ari", forKey: "haven.displayName.\(hexA)")
        first.set("likes tea", forKey: "haven.bio.\(hexA)")
        first.set(["name": NSNumber(value: UInt64(100)), "bio": NSNumber(value: UInt64(100))], forKey: "haven.profileFieldTs.v1.\(hexA)")
        first.set(["work": "Desk"], forKey: "haven.circle.nickname")
        first.flush()
        defaults.set([hexB], forKey: "haven.blocked")
        defaults.set("", forKey: "haven.displayName.\(hexA)")          // the older version's blank, never edited
        defaults.set("likes coffee", forKey: "haven.bio.\(hexA)")      // edited there, later
        defaults.set(["bio": NSNumber(value: UInt64(200))], forKey: "haven.profileFieldTs.v1.\(hexA)")
        defaults.set(["home": "Sofa"], forKey: "haven.circle.nickname")
        let p = open(.personal)
        XCTAssertEqual(Set(p.array(forKey: "haven.blocked") as? [String] ?? []), [hexA, hexB])
        XCTAssertEqual(p.string(forKey: "haven.displayName.\(hexA)"), "Ari")
        XCTAssertEqual(p.string(forKey: "haven.bio.\(hexA)"), "likes coffee")
        XCTAssertEqual(p.dictionary(forKey: "haven.circle.nickname") as? [String: String], ["work": "Desk", "home": "Sofa"])
    }

    func testInviteTicketsOfBothSidesStayLive() {
        let first = open(.personal)
        func ticket(_ t: String) -> FriendInviteIssued { FriendInviteIssued(ticket: t, issuedAt: 5, consumedAt: nil, acceptorHex: nil) }
        FriendInviteRules.save(issued: [ticket("a")], accepted: [], to: first); first.flush()
        FriendInviteRules.save(issued: [ticket("b")], accepted: [], to: defaults)
        XCTAssertEqual(FriendInviteRules.load(from: open(.personal), defaultExpirySecs: 1).issued.map(\.ticket), ["a", "b"])
    }
}
