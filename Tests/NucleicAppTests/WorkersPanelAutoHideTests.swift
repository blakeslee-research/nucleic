import Foundation
import Testing

@testable import NucleicApp

/// The Workers panel follows the chat: it retracts while the open one has no workers to list and
/// comes back when the user returns to one that does. What makes that feel like help rather than
/// interference is the asymmetry — the driver may only ever *re*-open a panel it closed itself — so
/// these pin both halves, plus the hand-close that has to stand against it.
@Suite("Workers panel auto-hide")
@MainActor
struct WorkersPanelAutoHideTests {

    private func store() -> PanelLayoutStore { PanelLayoutStore(defaults: MemoryDefaults()) }

    private func hasWorkersPanel(_ store: PanelLayoutStore) -> Bool {
        workersInstance(store) != nil
    }

    private func workersInstance(_ store: PanelLayoutStore) -> PanelInstance? {
        PanelSlot.allCases.lazy
            .compactMap { store.working.instances(in: $0).first { $0.kind == .workers } }
            .first
    }

    /// The round trip the request describes: open panel, click to a chat with no workers, click
    /// back.
    @Test func hidesOnAChatWithoutWorkersAndRestoresOnOneWithThem() {
        let panels = store()
        panels.revealWorkers()
        #expect(hasWorkersPanel(panels))

        panels.syncWorkers(hasWorkers: false)
        #expect(!hasWorkersPanel(panels))

        panels.syncWorkers(hasWorkers: true)
        #expect(hasWorkersPanel(panels))
    }

}

/// An in-memory `UserDefaults` for the layout store: a real `UserDefaults(suiteName:)` reaches
/// cfprefsd and leaves a plist behind per test, and these tests write the same keys the running app
/// persists its arrangement to. Only the accessors `PanelLayoutStore` uses are overridden.
private final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Any] = [:]

    init() { super.init(suiteName: "nucleic-panels-test-\(UUID().uuidString)")! }

    private func get(_ key: String) -> Any? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }

    private func put(_ value: Any?, _ key: String) {
        lock.lock()
        defer { lock.unlock() }
        storage[key] = value
    }

    override func object(forKey key: String) -> Any? { get(key) }
    override func data(forKey key: String) -> Data? { get(key) as? Data }
    override func string(forKey key: String) -> String? { get(key) as? String }
    override func bool(forKey key: String) -> Bool { get(key) as? Bool ?? false }
    override func set(_ value: Any?, forKey key: String) { put(value, key) }
    override func set(_ value: Bool, forKey key: String) { put(value, key) }
    override func removeObject(forKey key: String) { put(nil, key) }
}
