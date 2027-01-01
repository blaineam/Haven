import Foundation

/// A state key held in memory, and a vault that seals with it (a stand-in: this target links no core).
final class FixtureStateKeys: StateKeyStoring {
    var stored: Data?
    var locked = false
    init(stored: Data?) { self.stored = stored }
    func read() -> StateKeyRead { locked ? .unavailable : (stored.map { .found($0) } ?? .notFound) }
    func create(_ key: Data) -> Bool { stored = key; return true }

    static func vault(_ keys: FixtureStateKeys) -> StateAtRest {
        let magic = Data("HSS1".utf8)
        func mixed(_ d: Data, _ key: Data) -> Data { Data(d.enumerated().map { $0.element ^ key[$0.offset % key.count] ^ 0x5a }) }
        return StateAtRest(sealer: StateSealer(
            seal: { key, plain in magic + mixed(plain, key) + key.prefix(4) },
            open: { key, sealed in
                guard sealed.starts(with: magic), sealed.count >= 8, sealed.suffix(4) == key.prefix(4) else { return nil }
                return mixed(Data(sealed.dropFirst(4).dropLast(4)), key)
            },
            isSealed: { $0.starts(with: magic) }), keys: keys)
    }
}

/// The app wires this to its own vault (`StateVault.swift`); here `HavenFabric` gets a scratch one.
extension SealedPrefs {
    static let personal: SealedPrefs = {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("personal-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return SealedPrefs(group: .personal, directory: dir, legacy: .standard,
                           vault: FixtureStateKeys.vault(FixtureStateKeys(stored: Data(repeating: 1, count: 32))))
    }()
}
