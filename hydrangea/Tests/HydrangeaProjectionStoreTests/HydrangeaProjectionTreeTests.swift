import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaProjectionStore

@Suite("Lineage derivation and repair")
struct HydrangeaProjectionTreeTests {
    private func store(
        _ sessions: [SessionSummary]
    ) async -> (HydrangeaProjectionStore, HydrangeaProjectionConnectionID) {
        let store = HydrangeaProjectionStore()
        let connection = await store.connect(
            hostID: "host-1",
            hostLabel: "Studio",
            capabilities: Fixture.capabilities(unifiedProjection: true),
            connectivity: .connected(transport: .lan))
        await store.replaceSessions(sessions, for: "host-1", connection: connection)
        return (store, connection)
    }

    @Test("A three-level worker tree derives parents, children and one shared root")
    func nestedWorkerTree() async throws {
        let (store, _) = await store([
            Fixture.session("root", createdAt: 0),
            Fixture.session("mid", createdAt: 1, workerParent: "root", workerRoot: "root"),
            Fixture.session("leaf-a", createdAt: 2, workerParent: "mid", workerRoot: "root"),
            Fixture.session("leaf-b", createdAt: 3, workerParent: "mid", workerRoot: "root"),
        ])
        let tree = try #require(await store.host("host-1")?.tree)

        #expect(tree.parentBySession[SessionID(rawValue: "mid")] == SessionID(rawValue: "root"))
        #expect(tree.parentBySession[SessionID(rawValue: "leaf-a")] == SessionID(rawValue: "mid"))
        #expect(tree.parentBySession[SessionID(rawValue: "root")] == nil)
        #expect(
            tree.childrenBySession[SessionID(rawValue: "mid")]?.map(\.rawValue)
                == ["leaf-a", "leaf-b"])
        for id in ["root", "mid", "leaf-a", "leaf-b"] {
            #expect(tree.rootBySession[SessionID(rawValue: id)] == SessionID(rawValue: "root"))
        }
        #expect(tree.ancestors(of: SessionID(rawValue: "leaf-a")).map(\.rawValue) == ["mid", "root"])
        #expect(
            tree.descendants(of: SessionID(rawValue: "root")).map(\.rawValue)
                == ["mid", "leaf-a", "leaf-b"])
        #expect(await store.diagnostics(for: "host-1").isEmpty)
    }

    @Test("A cycle is cut deterministically above its lowest id")
    func cycleRepair() async throws {
        let (store, _) = await store([
            Fixture.session("cyc-a", createdAt: 0, workerParent: "cyc-b"),
            Fixture.session("cyc-b", createdAt: 1, workerParent: "cyc-a"),
        ])
        let tree = try #require(await store.host("host-1")?.tree)
        let a = SessionID(rawValue: "cyc-a")
        let b = SessionID(rawValue: "cyc-b")

        #expect(tree.parentBySession[a] == nil)
        #expect(tree.parentBySession[b] == a)
        #expect(tree.rootBySession[a] == a)
        #expect(tree.rootBySession[b] == a)
        #expect(
            await store.diagnostics(for: "host-1")
                .contains(HydrangeaProjectionDiagnostic(session: a, kind: .cycle(members: [a, b]))))
    }

}
