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

    @Test("A single update upserts and never deletes a sibling")
    func singleUpdateUpserts() async {
        let store = HydrangeaProjectionStore()
        let connection = await open(store)
        await store.replaceSessions(
            [Fixture.session("a"), Fixture.session("b", createdAt: 1)],
            for: "host-1", connection: connection)

        await store.upsertSession(
            Fixture.session("c", createdAt: 2), for: "host-1", connection: connection)
        #expect(await store.host("host-1")?.sessions.map(\.sessionID.rawValue) == ["a", "b", "c"])

        await store.upsertSession(
            Fixture.session("b", title: "renamed", createdAt: 1),
            for: "host-1", connection: connection)
        let sessions = await store.host("host-1")?.sessions ?? []
        #expect(sessions.count == 3)
        #expect(sessions.first { $0.sessionID.rawValue == "b" }?.title == "renamed")
    }

    @Test("A dashboard carries the host's projects")
    func dashboardCarriesProjects() async {
        let store = HydrangeaProjectionStore()
        let connection = await open(store)
        await store.setDashboard(
            Fixture.dashboard(projects: [Fixture.project("p2"), Fixture.project("p1")]),
            for: "host-1", connection: connection)

        let host = await store.host("host-1")
        #expect(host?.projects.map(\.id.rawValue) == ["p1", "p2"])
        #expect(host?.dashboard?.projects.count == 2)
    }

    @Test("Disconnect clears the payload but keeps the identity row")
    func disconnectClearsPayload() async {
        let store = HydrangeaProjectionStore()
        let connection = await open(store)
        await store.replaceProjects([Fixture.project("p1")], for: "host-1", connection: connection)
        await store.replaceSessions([Fixture.session("a")], for: "host-1", connection: connection)
        await store.setPeerFacets(["com.example.x": .string("v")], for: "host-1", connection: connection)

        await store.disconnect(hostID: "host-1", connection: connection)

        let host = await store.host("host-1")
        #expect(host != nil)
        #expect(host?.hostLabel == "Studio")
        #expect(host?.sessions.isEmpty == true)
        #expect(host?.projects.isEmpty == true)
        #expect(host?.peerFacets == nil)
        #expect(host?.capabilities == nil)
        #expect(host?.connectivity == .disconnected)
        #expect(await store.currentConnection(for: "host-1") == nil)
    }

    @Test("Forget removes the host outright")
    func forgetRemovesHost() async {
        let store = HydrangeaProjectionStore()
        let connection = await open(store)
        await store.replaceSessions([Fixture.session("a")], for: "host-1", connection: connection)

        await store.forget(hostID: "host-1")
        #expect(await store.host("host-1") == nil)
        #expect(await store.snapshot().hosts.isEmpty)
    }

    @Test("Revision advances on every real change and stands still on a no-op")
    func revisionIsMonotonicAndChangeGated() async {
        let store = HydrangeaProjectionStore()
        let connection = await open(store)
        var seen: [UInt64] = [await store.snapshot().revision]

        await store.replaceSessions([Fixture.session("a")], for: "host-1", connection: connection)
        seen.append(await store.snapshot().revision)

        // Byte-identical redelivery: no new revision on either counter.
        let hostRevision = await store.host("host-1")?.revision
        await store.replaceSessions([Fixture.session("a")], for: "host-1", connection: connection)
        #expect(await store.snapshot().revision == seen.last)
        #expect(await store.host("host-1")?.revision == hostRevision)

        await store.upsertSession(
            Fixture.session("a", title: "moved"), for: "host-1", connection: connection)
        seen.append(await store.snapshot().revision)

        #expect(seen == seen.sorted())
        #expect(Set(seen).count == seen.count)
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

    @Test("Connectivity changes without disturbing the rows already delivered")
    func connectivityChangeKeepsRows() async {
        let store = HydrangeaProjectionStore()
        let connection = await open(store)
        await store.replaceSessions([Fixture.session("a")], for: "host-1", connection: connection)

        await store.setConnectivity(
            .connected(transport: .direct), for: "host-1", connection: connection)
        let host = await store.host("host-1")
        #expect(host?.connectivity == .connected(transport: .direct))
        #expect(host?.sessions.count == 1)
    }

    @Test("A host lacking the generic capability is hard-blocked, and unblocks when it gains it")
    func hardBlockDerivationFollowsCapability() async {
        let store = HydrangeaProjectionStore()
        let old = await open(store, label: "Old Mac", unifiedProjection: false)
        #expect(await store.host("host-1")?.availability == .requiresUpdate(hostLabel: "Old Mac"))

        // Every payload mutation is discarded while blocked.
        await store.replaceSessions([Fixture.session("a")], for: "host-1", connection: old)
        await store.replaceProjects([Fixture.project("p1")], for: "host-1", connection: old)
        await store.setDashboard(
            Fixture.dashboard(projects: [Fixture.project("p1")]), for: "host-1", connection: old)
        await store.upsertApproval(
            Fixture.approval("ap-1", session: "a"), for: SessionID(rawValue: "a"),
            hostID: "host-1", connection: old)
        await store.setPeerFacets(["com.example.x": .bool(true)], for: "host-1", connection: old)

        let blocked = await store.host("host-1")
        #expect(blocked?.sessions.isEmpty == true)
        #expect(blocked?.projects.isEmpty == true)
        #expect(blocked?.dashboard == nil)
        #expect(blocked?.approvalsBySubscription.isEmpty == true)
        #expect(blocked?.peerFacets == nil)

        let upgraded = await open(store, label: "New Mac", unifiedProjection: true)
        #expect(await store.host("host-1")?.availability == .ready)
        await store.replaceSessions([Fixture.session("a")], for: "host-1", connection: upgraded)
        #expect(await store.host("host-1")?.sessions.count == 1)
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

    @Test("Opaque facets are stored verbatim and drive change detection")
    func facetsAreStoredVerbatim() async throws {
        let store = HydrangeaProjectionStore()
        let connection = await open(store)
        let facets: [String: JSONValue] = [
            "com.example.badge": .object([
                "count": .number(3),
                "labels": .array([.string("a"), .string("b")]),
                "nested": .object(["deep": .bool(true)]),
            ]),
            "com.example.other": .null,
        ]

        await store.replaceSessions(
            [Fixture.session("a", facets: facets)], for: "host-1", connection: connection)
        await store.setPeerFacets(facets, for: "host-1", connection: connection)
        await store.replaceProjects(
            [Fixture.project("p1", facets: facets)], for: "host-1", connection: connection)

        let host = try #require(await store.host("host-1"))
        #expect(host.sessions.first?.appFacets == facets)
        #expect(host.projects.first?.appFacets == facets)
        #expect(host.peerFacets == facets)

        // An unchanged facet map is not a change.
        let revision = host.revision
        await store.upsertSession(
            Fixture.session("a", facets: facets), for: "host-1", connection: connection)
        #expect(await store.host("host-1")?.revision == revision)

        // A changed one is, and it lands verbatim again.
        var changed = facets
        changed["com.example.badge"] = .object(["count": .number(4)])
        await store.upsertSession(
            Fixture.session("a", facets: changed), for: "host-1", connection: connection)
        let after = try #require(await store.host("host-1"))
        #expect(after.revision > revision)
        #expect(after.sessions.first?.appFacets == changed)
    }

    @Test("The change stream publishes a complete replacement snapshot")
    func changeStreamPublishesSnapshots() async {
        let store = HydrangeaProjectionStore()
        var iterator = store.changes().makeAsyncIterator()
        let connection = await open(store)
        await store.replaceSessions([Fixture.session("a")], for: "host-1", connection: connection)

        guard case .replaced(let snapshot)? = await iterator.next() else {
            Issue.record("expected a replacement snapshot")
            return
        }
        #expect(snapshot.revision > 0)
        #expect(snapshot.hosts.count == 1)
    }

    @Test("Each subscriber gets its own stream rather than competing for one")
    func changeStreamFansOutPerSubscriber() async {
        let store = HydrangeaProjectionStore()
        var first = store.changes().makeAsyncIterator()
        var second = store.changes().makeAsyncIterator()
        let connection = await open(store)
        await store.replaceSessions([Fixture.session("a")], for: "host-1", connection: connection)

        guard case .replaced(let left)? = await first.next(),
            case .replaced(let right)? = await second.next()
        else {
            Issue.record("expected both subscribers to receive a replacement snapshot")
            return
        }
        // A single shared stream would have handed this element to exactly one of them.
        #expect(left.hosts.map(\.id) == ["host-1"])
        #expect(right.hosts.map(\.id) == ["host-1"])
        #expect(left.revision == right.revision)
    }
}
