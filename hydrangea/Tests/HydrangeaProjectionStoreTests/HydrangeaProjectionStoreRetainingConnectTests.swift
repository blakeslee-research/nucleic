import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaProjectionStore

/// `connect(retainingPayload:)` — the reconnect half of a viewer's disconnect grace. A host that
/// dropped keeps its last-known rows on screen; the redial mints a fresh generation without
/// blanking them first, and the first replace swaps them for the fresh snapshot.
@Suite("Projection store retaining connect")
struct HydrangeaProjectionStoreRetainingConnectTests {
    private func open(
        _ store: HydrangeaProjectionStore, retaining: Bool = false
    ) async -> HydrangeaProjectionConnectionID {
        await store.connect(
            hostID: "host-1", hostLabel: "Studio",
            capabilities: Fixture.capabilities(unifiedProjection: true),
            connectivity: .connected(transport: .lan),
            retainingPayload: retaining)
    }

    @Test("The default connect still clears the previous generation's payload")
    func defaultConnectClears() async {
        let store = HydrangeaProjectionStore()
        let first = await open(store)
        await store.replaceSessions([Fixture.session("a")], for: "host-1", connection: first)

        _ = await open(store)
        #expect(await store.host("host-1")?.sessions.isEmpty == true)
    }

    @Test("A retaining connect keeps rows and dashboard until the first replace")
    func retainingConnectKeepsRowsUntilReplaced() async {
        let store = HydrangeaProjectionStore()
        let first = await open(store)
        let project = Fixture.project("proj-a")
        await store.replaceSessions(
            [Fixture.session("old")], for: "host-1", connection: first)
        await store.setDashboard(
            Fixture.dashboard(projects: [project]), for: "host-1", connection: first)

        let second = await open(store, retaining: true)
        #expect(second != first)
        let held = await store.host("host-1")
        #expect(held?.sessions.map(\.sessionID.rawValue) == ["old"])
        #expect(held?.projects.map(\.id.rawValue) == ["proj-a"])
        #expect(held?.dashboard != nil)

        await store.replaceSessions(
            [Fixture.session("fresh")], for: "host-1", connection: second)
        #expect(await store.host("host-1")?.sessions.map(\.sessionID.rawValue) == ["fresh"])
    }

    @Test("A retaining connect still retires the old generation and drops subscription state")
    func retainingConnectKeepsTheFence() async {
        let store = HydrangeaProjectionStore()
        let first = await open(store)
        await store.replaceSessions([Fixture.session("old")], for: "host-1", connection: first)
        await store.replaceApprovals(
            [Fixture.approval("ap", session: "old")],
            for: SessionID(rawValue: "old"), hostID: "host-1", connection: first)

        let second = await open(store, retaining: true)
        #expect(await store.host("host-1")?.approvalsBySubscription.isEmpty == true)

        // A late frame from the dead socket is refused; the retained rows are untouched.
        await store.upsertSession(Fixture.session("ghost"), for: "host-1", connection: first)
        #expect(await store.host("host-1")?.sessions.map(\.sessionID.rawValue) == ["old"])
        #expect(await store.currentConnection(for: "host-1") == second)
    }

    @Test("A retaining connect to an unknown host is just a connect")
    func retainingConnectToAnUnknownHost() async {
        let store = HydrangeaProjectionStore()
        _ = await open(store, retaining: true)
        #expect(await store.host("host-1")?.sessions.isEmpty == true)
    }
}
