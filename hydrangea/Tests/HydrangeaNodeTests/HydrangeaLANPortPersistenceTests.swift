import Foundation
import Testing

@testable import HydrangeaNode

@Suite("LAN port persistence (D1 slice 4a)", .serialized)
struct HydrangeaLANPortPersistenceTests {
    private static func freshRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-lanport-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("A rooted node keeps the port below its root and never touches the user defaults")
    func rootedStoreWritesBelowTheRoot() throws {
        let root = Self.freshRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaultsBefore = UserDefaults.standard.integer(forKey: "nucleic.sync.lanPort")
        let store = HydrangeaPersistenceRuntime.lanPortStore(root: root)
        #expect(store.load() == nil)

        store.save(48_213)
        #expect(store.load() == 48_213)
        // A second store on the same root (a restart) reads it back.
        #expect(HydrangeaPersistenceRuntime.lanPortStore(root: root).load() == 48_213)

        let file = HydrangeaRootedPersistenceLayout(root: root).legacyDirectory
            .appendingPathComponent("lan-port")
        #expect(try String(contentsOf: file, encoding: .utf8) == "48213\n")
        #expect(UserDefaults.standard.integer(forKey: "nucleic.sync.lanPort") == defaultsBefore)

        // Another root has its own port.
        let other = Self.freshRoot()
        defer { try? FileManager.default.removeItem(at: other) }
        #expect(HydrangeaPersistenceRuntime.lanPortStore(root: other).load() == nil)
    }

    @Test("A corrupt or out-of-range file is no preference")
    func badFileIsNoPreference() throws {
        let root = Self.freshRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydrangeaPersistenceRuntime.lanPortStore(root: root)
        store.save(4_000)
        let file = HydrangeaRootedPersistenceLayout(root: root).legacyDirectory
            .appendingPathComponent("lan-port")
        for text in ["", "abc", "0", "70000", "-5"] {
            try Data(text.utf8).write(to: file)
            #expect(store.load() == nil, "\(text)")
        }
    }

    @Test("The default factory still uses the user defaults, and a rooted factory carries its store")
    func factories() {
        let saved = UserDefaults.standard.object(forKey: "nucleic.sync.lanPort")
        defer { UserDefaults.standard.set(saved, forKey: "nucleic.sync.lanPort") }
        UserDefaults.standard.set(51_000, forKey: "nucleic.sync.lanPort")
        #expect(HydrangeaListenerFactory.live.lanPortStore.load() == 51_000)
        HydrangeaListenerFactory.live.lanPortStore.save(51_001)
        #expect(UserDefaults.standard.integer(forKey: "nucleic.sync.lanPort") == 51_001)

        let root = Self.freshRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let rooted = HydrangeaListenerFactory.live(
            lanPortStore: HydrangeaPersistenceRuntime.lanPortStore(root: root))
        #expect(rooted.lanPortStore.load() == nil)
        rooted.lanPortStore.save(51_002)
        #expect(rooted.lanPortStore.load() == 51_002)
        #expect(UserDefaults.standard.integer(forKey: "nucleic.sync.lanPort") == 51_001)
    }
}
