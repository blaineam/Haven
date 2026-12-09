import XCTest

/// The per-device key mirror must live outside UserDefaults (which rides backups), migrate an
/// existing plist copy on the next launch, and stay out of backups itself.
final class DeviceKeyMirrorTests: XCTestCase {
    private var dir: URL!
    private var defaults: UserDefaults!
    private let key = "haven.deviceKeySeed.v1"

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("dkm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        DeviceKeyMirror.directoryOverride = dir
        defaults = UserDefaults(suiteName: "dkm-\(UUID().uuidString)")
    }
    override func tearDownWithError() throws {
        DeviceKeyMirror.directoryOverride = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private let seed = Data((0..<32).map { UInt8($0 &+ 3) })

    func testRoundTripAndBackupExclusion() throws {
        XCTAssertNil(DeviceKeyMirror.read())
        XCTAssertTrue(DeviceKeyMirror.write(seed))
        XCTAssertEqual(DeviceKeyMirror.read(), seed)
        let url = dir.appendingPathComponent(DeviceKeyMirror.fileName)
        XCTAssertTrue(BackupPolicy.isExcluded(url), "the mirror never rides a backup")
        DeviceKeyMirror.delete()
        XCTAssertNil(DeviceKeyMirror.read())
    }

    func testWrongSizeIsRefused() {
        XCTAssertFalse(DeviceKeyMirror.write(Data([1, 2, 3])))
        XCTAssertNil(DeviceKeyMirror.read())
    }

    func testLegacyPlistCopyMovesIntoTheFileAndLeavesThePlist() {
        defaults.set(seed.base64EncodedString(), forKey: key)
        XCTAssertEqual(DeviceKeyMirror.adopt(defaults: defaults, legacyKey: key), seed, "same device id as before")
        XCTAssertNil(defaults.string(forKey: key), "no copy stays in the backed-up plist")
        XCTAssertEqual(DeviceKeyMirror.read(), seed)
        XCTAssertEqual(DeviceKeyMirror.adopt(defaults: defaults, legacyKey: key), seed)
    }

    func testFileWinsAndAStaleLegacyCopyIsScrubbed() {
        DeviceKeyMirror.write(seed)
        defaults.set(Data(repeating: 9, count: 32).base64EncodedString(), forKey: key)
        XCTAssertEqual(DeviceKeyMirror.adopt(defaults: defaults, legacyKey: key), seed)
        XCTAssertNil(defaults.string(forKey: key))
    }

    func testNothingStoredMeansNil() {
        XCTAssertNil(DeviceKeyMirror.adopt(defaults: defaults, legacyKey: key))
        defaults.set("not base64 of 32 bytes", forKey: key)
        XCTAssertNil(DeviceKeyMirror.adopt(defaults: defaults, legacyKey: key))
    }
}
