import XCTest
@testable import HavenUITestHost

/// Contacts, profile, block list and the self-sync base on this device's disk: sealed under the state key,
/// none of it in the preferences, and all of it there again when a store reads anew.
@MainActor
final class SealedListsTests: XCTestCase {
    private var support: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0] }
    private let hex = String(repeating: "7d", count: 32)

    override func setUp() async throws {
        _ = await Harness.feed()
        // The first sealed save on a device is what mints the key; the lists only ever use it.
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("mint-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        XCTAssertTrue(StateVault.shared.write(Data("x".utf8), to: scratch))
        XCTAssertTrue(PersonalStores.makeReadable())
    }
    override func tearDown() async throws {
        if let c = ContactsStore.shared.contacts.first(where: { $0.idHex == hex }) { ContactsStore.shared.remove(c) }
        ConnectionsStore.shared.unblock(hex)
    }

    func testTheListsAreSealedAndGoneFromThePreferences() throws {
        ContactsStore.shared.add(name: "Quiet Quentin", idHex: hex)
        ContactsStore.shared.setNickname(idHex: hex, "Q")
        ConnectionsStore.shared.block(hex)
        PersonalStores.flush()
        for group in [SealedPrefs.Group.people, .personal] {
            let file = support.appendingPathComponent(group.fileName)
            XCTAssertTrue(StateVault.fileIsSealed(file), group.fileName)
            XCTAssertNil(try Data(contentsOf: file).range(of: Data("Quentin".utf8)))
            XCTAssertEqual(UserDefaults.standard.dictionaryRepresentation().keys.filter(group.owns), [])
        }
        ContactsStore.shared.reload(); ConnectionsStore.shared.reload()
        XCTAssertEqual(ContactsStore.shared.contact(forNodePrefix: hex)?.displayName, "Q")
        XCTAssertTrue(ConnectionsStore.shared.isBlocked(hex))
    }

    /// An older version of the app must start from no base rather than compare this one with its empty lists.
    func testTheSelfSyncBaseIsSealedAndNoOlderVersionReadsIt() async throws {
        let base = support.appendingPathComponent(StateAtRest.selfSyncBaseName)
        let engine = Engine(try HavenSocial(accountSeed: XCTUnwrap(AccountStore.storedSeed())))
        SelfSyncCoordinator.shared.reset()
        ConnectionsStore.shared.block(hex)
        let slot = await SelfSyncCoordinator.shared.sealedLocalSlot(engine: engine)
        XCTAssertNotNil(slot)
        XCTAssertTrue(StateVault.fileIsSealed(base))
        XCTAssertThrowsError(try AccountStateHandle.fromBytes(bytes: Data(contentsOf: base)))
        let plain = try XCTUnwrap(StateVault.shared.readPlaintext(base))
        XCTAssertEqual(try AccountStateHandle.fromBytes(bytes: plain).get(key: "blocked:\(hex)"), Data([1]))
        SelfSyncCoordinator.shared.reset()
    }
}
