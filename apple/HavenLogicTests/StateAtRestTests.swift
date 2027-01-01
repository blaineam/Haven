import XCTest

/// The at-rest rules for the engine state file, driven through a stand-in sealer (a 4-byte magic +
/// XOR, enough to tell sealed from plaintext and a right key from a wrong one) and an in-memory key
/// store that can be told to be locked. The production sealer is the core's AES-GCM `sealState`.
final class StateAtRestTests: XCTestCase {
    private var dir: URL!

    final class Keys: StateKeyStoring {
        var stored: Data?
        var locked = false
        var creates = 0
        func read() -> StateKeyRead {
            if locked { return .unavailable }
            return stored.map { .found($0) } ?? .notFound
        }
        func create(_ key: Data) -> Bool { creates += 1; stored = key; return true }
    }

    private static let magic = Data("HSS1".utf8)
    private static let sealer = StateSealer(
        seal: { key, plain in magic + Data(plain.enumerated().map { $0.element ^ key[$0.offset % key.count] }) + key.prefix(4) },
        open: { key, sealed in
            guard sealed.starts(with: magic), sealed.count >= 8, sealed.suffix(4) == key.prefix(4) else { return nil }
            let body = sealed.dropFirst(4).dropLast(4)
            return Data(body.enumerated().map { $0.element ^ key[$0.offset % key.count] })
        },
        isSealed: { $0.starts(with: magic) })

    private let legacy = Data(#"{"circles":[{"id":"default","events":[1,2,3]}]}"#.utf8)

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("state-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private var live: URL { dir.appendingPathComponent("haven-feed.json") }
    private func vault(_ keys: Keys) -> StateAtRest {
        let v = StateAtRest(sealer: Self.sealer, keys: keys)
        v.makeKey = { Data((0..<32).map { UInt8($0 &+ 7) }) }
        return v
    }
    private func names() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() }

    func testAbsentFileBootsEmpty() {
        XCTAssertEqual(vault(Keys()).load(live), .absent)
    }

    func testLegacyPlaintextLoadsThenMigratesOnTheNextWrite() throws {
        try legacy.write(to: live)
        let keys = Keys()
        let v = vault(keys)
        XCTAssertEqual(v.load(live), .plaintext(legacy, wasSealed: false))
        XCTAssertTrue(v.write(legacy, to: live))
        let onDisk = try Data(contentsOf: live)
        XCTAssertTrue(Self.sealer.isSealed(onDisk), "rewritten sealed")
        XCTAssertFalse(onDisk.range(of: Data("circles".utf8)) != nil, "no plaintext left in the file")
        XCTAssertEqual(keys.creates, 1)
        XCTAssertEqual(v.load(live), .plaintext(legacy, wasSealed: true))
        XCTAssertEqual(names(), ["haven-feed.json"], "no temp files left behind")
    }

    func testLockedKeyNeverBootsNeverWritesNeverMints() throws {
        let keys = Keys()
        let v = vault(keys)
        XCTAssertTrue(v.write(legacy, to: live))
        let sealedBytes = try Data(contentsOf: live)
        keys.locked = true
        XCTAssertEqual(v.load(live), .unavailable, "a sealed file behind a locked key is not 'no state'")
        XCTAssertFalse(v.write(Data("{}".utf8), to: live), "and nothing overwrites it")
        XCTAssertEqual(try Data(contentsOf: live), sealedBytes)
        XCTAssertEqual(keys.creates, 1, "no new key minted over sealed data")
        keys.locked = false
        XCTAssertEqual(v.load(live), .plaintext(legacy, wasSealed: true))
    }

    func testLockedKeyStillLetsLegacyLoadButNotWrite() throws {
        try legacy.write(to: live)
        let keys = Keys(); keys.locked = true
        let v = vault(keys)
        XCTAssertEqual(v.load(live), .plaintext(legacy, wasSealed: false))
        XCTAssertFalse(v.write(legacy, to: live))
        XCTAssertEqual(try Data(contentsOf: live), legacy, "legacy file untouched until a key is readable")
        XCTAssertEqual(keys.creates, 0)
    }

    func testSealedFileWithAMissingKeyIsMovedAsideNotDeleted() throws {
        let keys = Keys()
        XCTAssertTrue(vault(keys).write(legacy, to: live))
        let sealedBytes = try Data(contentsOf: live)
        keys.stored = nil   // the key is definitively gone
        let v = vault(keys)
        guard case .setAside(let moved) = v.load(live) else { return XCTFail("expected set aside") }
        XCTAssertEqual(try Data(contentsOf: moved), sealedBytes, "kept byte-for-byte")
        XCTAssertTrue(StateAtRest.isSetAsideFileName(moved.lastPathComponent))
        XCTAssertFalse(FileManager.default.fileExists(atPath: live.path))
    }

    func testWrongKeyOrDamagedFileIsMovedAside() throws {
        let keys = Keys()
        XCTAssertTrue(vault(keys).write(legacy, to: live))
        keys.stored = Data(repeating: 0xEE, count: 32)
        guard case .setAside = vault(keys).load(live) else { return XCTFail("expected set aside") }
    }

    func testMintingAKeyFirstMovesOrphanedSealedShelvesAside() throws {
        let keys = Keys()
        let shelf = dir.appendingPathComponent("haven-feed.id-abc.json")
        XCTAssertTrue(vault(keys).write(legacy, to: shelf))
        keys.stored = nil
        let v = vault(keys)
        XCTAssertTrue(v.write(legacy, to: live))
        XCTAssertFalse(FileManager.default.fileExists(atPath: shelf.path))
        XCTAssertTrue(names().contains { StateAtRest.isSetAsideFileName($0) && $0.hasSuffix("haven-feed.id-abc.json") })
    }

    func testReadPlaintextOpensSealedAndLegacyShelves() throws {
        let keys = Keys()
        let v = vault(keys)
        let prev = dir.appendingPathComponent("haven-feed.prev.json")
        try legacy.write(to: prev)
        XCTAssertEqual(v.readPlaintext(prev), legacy)
        XCTAssertTrue(v.write(legacy, to: prev))
        XCTAssertEqual(v.readPlaintext(prev), legacy)
        keys.locked = true
        XCTAssertNil(v.readPlaintext(prev))
    }

    func testFailedReadBackLeavesTheOldFile() throws {
        try legacy.write(to: live)
        let keys = Keys()
        let broken = StateSealer(seal: Self.sealer.seal, open: { _, _ in nil }, isSealed: Self.sealer.isSealed)
        let v = StateAtRest(sealer: broken, keys: keys)
        XCTAssertFalse(v.write(Data("new".utf8), to: live))
        XCTAssertEqual(try Data(contentsOf: live), legacy)
        XCTAssertEqual(names(), ["haven-feed.json"])
    }

    func testStateFileNames() {
        XCTAssertTrue(StateAtRest.isStateFileName("haven-feed.json"))
        XCTAssertTrue(StateAtRest.isStateFileName("haven-feed.prev.json"))
        XCTAssertTrue(StateAtRest.isStateFileName("haven-feed.id-ab12.json"))
        XCTAssertFalse(StateAtRest.isStateFileName("haven-feed.prev.recovered-1.json"))
        XCTAssertFalse(StateAtRest.isStateFileName("haven-feed.unreadable-1-x-haven-feed.json"))
    }

    func testBackupMatrixSealedStateFollowsTheEscrowAndPlaintextNeverRides() throws {
        XCTAssertFalse(BackupPolicy.excludeEvenWithEscrow)
        // Sealed state: rides only with the escrow ON (its key then migrates in encrypted backups / iCloud).
        XCTAssertFalse(BackupPolicy.excludes(.sealed, escrowEnabled: true))
        XCTAssertTrue(BackupPolicy.excludes(.sealed, escrowEnabled: false))
        XCTAssertTrue(BackupPolicy.stateKeyMigrates(escrowEnabled: true))
        XCTAssertFalse(BackupPolicy.stateKeyMigrates(escrowEnabled: false), "no escrow: the key is ThisDeviceOnly")
        // Plaintext at rest: never, whatever the escrow says.
        XCTAssertTrue(BackupPolicy.excludes(.plaintext, escrowEnabled: true))
        XCTAssertTrue(BackupPolicy.excludes(.plaintext, escrowEnabled: false))
    }

    func testExclusionPlanListsEveryFileByWhatIsInIt() {
        let names = ["haven-feed.json", "haven-feed.prev.json", "haven-feed.id-ab12.json",
                     "haven-feed.unreadable-1-x-haven-feed.json", "unrelated.txt"]
        let sealedAll = BackupPolicy.exclusionPlan(fileNames: names, escrowEnabled: true, isSealed: { _ in true })
        XCTAssertEqual(sealedAll["haven-feed.json"], false)
        XCTAssertEqual(sealedAll["haven-feed.prev.json"], false)
        XCTAssertEqual(sealedAll["haven-feed.id-ab12.json"], false)
        XCTAssertEqual(sealedAll["haven-feed.unreadable-1-x-haven-feed.json"], true, "a set-aside copy may be plaintext")
        XCTAssertNil(sealedAll["unrelated.txt"], "files Haven does not own are left alone")
        XCTAssertEqual(sealedAll["haven-media"], true)
        XCTAssertEqual(sealedAll["haven-prefs"], true)
        let noEscrow = BackupPolicy.exclusionPlan(fileNames: names, escrowEnabled: false, isSealed: { _ in true })
        XCTAssertEqual(noEscrow["haven-feed.json"], true)
        let plain = BackupPolicy.exclusionPlan(fileNames: names, escrowEnabled: true, isSealed: { $0 != "haven-feed.prev.json" })
        XCTAssertEqual(plain["haven-feed.prev.json"], true, "a still-plaintext state file never rides")
        XCTAssertEqual(plain["haven-feed.json"], false)
    }

    func testSetExcludedRoundTrips() throws {
        try legacy.write(to: live)
        XCTAssertTrue(BackupPolicy.setExcluded(live, true))
        XCTAssertTrue(BackupPolicy.isExcluded(live))
        XCTAssertTrue(BackupPolicy.setExcluded(live, false))
        // macOS answers from its backup service, which on a busy machine may hear of the change a moment later.
        let end = Date().addingTimeInterval(5)
        // The answer can flip back for a moment after it first clears, so the assertion is on the reading the wait ended with.
        var excluded = BackupPolicy.isExcluded(live)
        while excluded, Date() < end {
            Thread.sleep(forTimeInterval: 0.05)
            excluded = BackupPolicy.isExcluded(live)
        }
        XCTAssertFalse(excluded)
    }

    func testRestoreWithoutHistoryIsExplainedOnce() {
        XCTAssertTrue(BackupPolicy.shouldExplainEmptyRestore(stateAbsent: true, restoredToNewDevice: true, alreadyExplained: false))
        XCTAssertFalse(BackupPolicy.shouldExplainEmptyRestore(stateAbsent: true, restoredToNewDevice: true, alreadyExplained: true))
        XCTAssertFalse(BackupPolicy.shouldExplainEmptyRestore(stateAbsent: false, restoredToNewDevice: true, alreadyExplained: false))
        XCTAssertFalse(BackupPolicy.shouldExplainEmptyRestore(stateAbsent: true, restoredToNewDevice: false, alreadyExplained: false),
                       "a brand-new install is not a restore")
    }
}
