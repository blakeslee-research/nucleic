import Foundation
import Testing

@testable import NucleicApp

/// The Subagents panel follows the chat: it retracts while the open one has no workers to list and
/// comes back when the user returns to one that does. What makes that feel like help rather than
/// interference is the asymmetry — the driver may only ever *re*-open a panel it closed itself — so
/// these pin both halves, plus the hand-close that has to stand against it.
@Suite("Subagents panel auto-hide")
@MainActor
struct SubagentsPanelAutoHideTests {

    private func store() -> PanelLayoutStore { PanelLayoutStore(defaults: MemoryDefaults()) }

    private func hasSubagentsPanel(_ store: PanelLayoutStore) -> Bool {
        subagentsInstance(store) != nil
    }

    private func subagentsInstance(_ store: PanelLayoutStore) -> PanelInstance? {
        PanelSlot.allCases.lazy
            .compactMap { store.working.instances(in: $0).first { $0.kind == .subagents } }
            .first
    }

    /// The round trip the request describes: open panel, click to a chat with no workers, click
    /// back.
    @Test func hidesOnAChatWithoutWorkersAndRestoresOnOneWithThem() {
        let panels = store()
        panels.revealSubagents()
        #expect(hasSubagentsPanel(panels))

        panels.syncSubagents(hasSubagents: false)
        #expect(!hasSubagentsPanel(panels))

        panels.syncSubagents(hasSubagents: true)
        #expect(hasSubagentsPanel(panels))
    }

    /// The load-bearing half: a chat full of workers must not *open* a panel the user never had.
    /// Only a panel this driver hid is owed back.
    @Test func neverOpensAPanelTheUserDidNotHave() {
        let panels = store()
        panels.syncSubagents(hasSubagents: true)
        #expect(!hasSubagentsPanel(panels))
        // Nor does passing through a chat without workers manufacture a debt — there was nothing
        // to hide.
        panels.syncSubagents(hasSubagents: false)
        panels.syncSubagents(hasSubagents: true)
        #expect(!hasSubagentsPanel(panels))
    }

    /// Closing the panel by hand is a decision, not a retraction: the next chat with workers leaves
    /// it closed. Without this the close button would look broken on the very next click.
    @Test func handCloseStandsThroughLaterChats() throws {
        let panels = store()
        panels.revealSubagents()
        panels.remove(try #require(subagentsInstance(panels)).id)
        #expect(!hasSubagentsPanel(panels))

        panels.syncSubagents(hasSubagents: true)
        #expect(!hasSubagentsPanel(panels))
    }

    /// A hand-close *after* the driver re-docked the panel also stands — closing it has to retire
    /// the flag that owed it back, not merely the next hide.
    @Test func handCloseAfterARestoreAlsoStands() throws {
        let panels = store()
        panels.revealSubagents()
        panels.syncSubagents(hasSubagents: false)
        panels.syncSubagents(hasSubagents: true)
        panels.remove(try #require(subagentsInstance(panels)).id)

        panels.syncSubagents(hasSubagents: false)
        panels.syncSubagents(hasSubagents: true)
        #expect(!hasSubagentsPanel(panels))
    }

    /// The panel comes back where the user put it — same column, same place in it — rather than
    /// drifting to the bottom of the right column every time they click between chats.
    @Test func restoresToWhereItStood() {
        let panels = store()
        panels.add(.subagents, to: .left)
        panels.add(.fileExplorer, to: .left)
        #expect(panels.working.instances(in: .left).map(\.kind) == [.subagents, .fileExplorer])

        panels.syncSubagents(hasSubagents: false)
        #expect(panels.working.instances(in: .left).map(\.kind) == [.fileExplorer])

        panels.syncSubagents(hasSubagents: true)
        #expect(panels.working.instances(in: .left).map(\.kind) == [.subagents, .fileExplorer])
        #expect(panels.working.instances(in: .right).isEmpty)
    }

    /// A panel that's already on screen isn't disturbed by arriving at another chat with workers —
    /// no second copy, no reshuffle.
    @Test func aChatWithWorkersLeavesAnOpenPanelAlone() throws {
        let panels = store()
        panels.revealSubagents()
        let instance = try #require(subagentsInstance(panels))
        panels.syncSubagents(hasSubagents: true)
        #expect(subagentsInstance(panels)?.id == instance.id)
        #expect(panels.working.instances(in: .right).count == 1)
    }

    /// The debt survives a relaunch: quitting while the panel is auto-hidden saves a working layout
    /// without it, so if the flag didn't persist alongside, the user's panel would be gone for good.
    @Test func theDebtOutlivesALaunch() {
        let defaults = MemoryDefaults()
        let first = PanelLayoutStore(defaults: defaults)
        first.revealSubagents()
        first.syncSubagents(hasSubagents: false)
        #expect(!hasSubagentsPanel(first))

        let relaunched = PanelLayoutStore(defaults: defaults)
        #expect(!hasSubagentsPanel(relaunched))
        relaunched.syncSubagents(hasSubagents: true)
        #expect(hasSubagentsPanel(relaunched))
    }

    /// An explicit reveal settles the question the other way: the panel is open because the user
    /// asked for it, so nothing is owed back until the driver hides it again.
    @Test func explicitRevealTakesOverFromTheDriver() {
        let panels = store()
        panels.revealSubagents()
        panels.syncSubagents(hasSubagents: false)
        #expect(!hasSubagentsPanel(panels))

        panels.revealSubagents()
        #expect(hasSubagentsPanel(panels))
        panels.syncSubagents(hasSubagents: true)
        #expect(hasSubagentsPanel(panels))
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
