import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaProjectionStore

@Suite("Projection store row semantics")
struct HydrangeaProjectionStoreRowTests {
    /// Open a host that can serve the contract.
    private func open(
        _ store: HydrangeaProjectionStore,
        _ hostID: String = "host-1",
        label: String = "Studio",
        unifiedProjection: Bool = true
    ) async -> HydrangeaProjectionConnectionID {
        await store.connect(
            hostID: hostID,
            hostLabel: label,
            capabilities: Fixture.capabilities(unifiedProjection: unifiedProjection),
            connectivity: .connected(transport: .lan))
    }

    @Test("A session list replaces wholesale, including deletions")
    func sessionListReplacesWholesale() async {
        let store = HydrangeaProjectionStore()
        let connection = await open(store)

        await store.replaceSessions(
            [Fixture.session("a"), Fixture.session("b")], for: "host-1", connection: connection)
        #expect(await store.host("host-1")?.sessions.map(\.sessionID.rawValue) == ["a", "b"])

        await store.replaceSessions([Fixture.session("b")], for: "host-1", connection: connection)
        #expect(await store.host("host-1")?.sessions.map(\.sessionID.rawValue) == ["b"])
    }

    @Test("A stale connection generation is rejected outright")
    func staleGenerationRejected() async {
        let store = HydrangeaProjectionStore()
        let first = await open(store)
        await store.replaceSessions([Fixture.session("a")], for: "host-1", connection: first)

        let second = await open(store)
        #expect(first != second)
        // Reconnecting clears what the retired generation delivered.
        #expect(await store.host("host-1")?.sessions.isEmpty == true)

        await store.replaceSessions([Fixture.session("ghost")], for: "host-1", connection: first)
        await store.upsertSession(Fixture.session("ghost"), for: "host-1", connection: first)
        await store.replaceProjects([Fixture.project("p9")], for: "host-1", connection: first)
        #expect(await store.host("host-1")?.sessions.isEmpty == true)
        #expect(await store.host("host-1")?.projects.isEmpty == true)

        await store.replaceSessions([Fixture.session("b")], for: "host-1", connection: second)
        #expect(await store.host("host-1")?.sessions.map(\.sessionID.rawValue) == ["b"])
    }

    @Test("Per-project pools stay per host when two hosts use the same raw session ids")
    func perProjectPoolsAreHostScoped() async throws {
        let store = HydrangeaProjectionStore()
        let one = await open(store, "host-1")
        let two = await open(store, "host-2", label: "Laptop")

        await store.replaceSessions(
            [
                Fixture.session("s1", project: "p1"),
                Fixture.session("s2", project: "p2", createdAt: 1),
            ],
            for: "host-1", connection: one)
        await store.replaceSessions(
            [
                Fixture.session("s1", project: "p1", title: "other host"),
                Fixture.session("s3", project: "p1", createdAt: 1),
            ],
            for: "host-2", connection: two)

        let first = try #require(await store.host("host-1"))
        let second = try #require(await store.host("host-2"))

        #expect(first.sessionsByProject[ProjectID(rawValue: "p1")]?.map(\.sessionID.rawValue) == ["s1"])
        #expect(first.sessionsByProject[ProjectID(rawValue: "p2")]?.map(\.sessionID.rawValue) == ["s2"])
        #expect(
            second.sessionsByProject[ProjectID(rawValue: "p1")]?.map(\.sessionID.rawValue)
                == ["s1", "s3"])
        #expect(second.sessionsByProject[ProjectID(rawValue: "p2")] == nil)
        #expect(
            first.sessionsByProject[ProjectID(rawValue: "p1")]?.first?.title
                != second.sessionsByProject[ProjectID(rawValue: "p1")]?.first?.title)
        #expect(await store.snapshot().hosts.map(\.id) == ["host-1", "host-2"])
    }

}
