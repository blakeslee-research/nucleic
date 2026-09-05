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

    @Test("A session whose parent is not mirrored becomes a navigation root and keeps its root id")
    func missingParentRepair() async throws {
        let (store, _) = await store([
            Fixture.session("orphan", workerParent: "absent", workerRoot: "absent")
        ])
        let tree = try #require(await store.host("host-1")?.tree)
        let orphan = SessionID(rawValue: "orphan")

        #expect(tree.parentBySession[orphan] == nil)
        #expect(tree.childrenBySession.isEmpty)
        #expect(tree.rootBySession[orphan] == SessionID(rawValue: "absent"))

        let diagnostics = await store.diagnostics(for: "host-1")
        #expect(
            diagnostics.contains(
                HydrangeaProjectionDiagnostic(
                    session: orphan, kind: .missingParent(parent: SessionID(rawValue: "absent")))))
    }

    @Test("A session naming itself as parent drops the edge")
    func selfParentRepair() async throws {
        let (store, _) = await store([Fixture.session("solo", workerParent: "solo")])
        let tree = try #require(await store.host("host-1")?.tree)
        let solo = SessionID(rawValue: "solo")

        #expect(tree.parentBySession.isEmpty)
        #expect(tree.rootBySession[solo] == solo)
        #expect(
            await store.diagnostics(for: "host-1")
                .contains(HydrangeaProjectionDiagnostic(session: solo, kind: .selfParent)))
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

    @Test("The same rows delivered in any order derive the same tree")
    func repairIsOrderIndependent() async throws {
        let rows = [
            Fixture.session("cyc-a", createdAt: 0, workerParent: "cyc-b"),
            Fixture.session("cyc-b", createdAt: 1, workerParent: "cyc-a"),
            Fixture.session("free", createdAt: 2, workerParent: "cyc-b"),
        ]
        let (forward, _) = await store(rows)
        let (backward, _) = await store(rows.reversed())
        let forwardTree = try #require(await forward.host("host-1")?.tree)
        let backwardTree = try #require(await backward.host("host-1")?.tree)

        #expect(forwardTree == backwardTree)
    }

    @Test("A structurally derived root overrules a contradicting advertised one")
    func rootMismatchPrefersStructure() async throws {
        let (store, _) = await store([
            Fixture.session("parent", createdAt: 0),
            Fixture.session("child", createdAt: 1, workerParent: "parent", workerRoot: "elsewhere"),
        ])
        let tree = try #require(await store.host("host-1")?.tree)
        let child = SessionID(rawValue: "child")

        #expect(tree.rootBySession[child] == SessionID(rawValue: "parent"))
        #expect(
            await store.diagnostics(for: "host-1")
                .contains(
                    HydrangeaProjectionDiagnostic(
                        session: child,
                        kind: .rootMismatch(
                            advertised: SessionID(rawValue: "elsewhere"),
                            derived: SessionID(rawValue: "parent")))))
    }

    @Test("An advertised root sitting below its own node is refused")
    func rootBelowNodeRefused() async throws {
        let (store, _) = await store([
            Fixture.session("top", createdAt: 0, workerRoot: "under"),
            Fixture.session("under", createdAt: 1, workerParent: "top"),
        ])
        let tree = try #require(await store.host("host-1")?.tree)
        let top = SessionID(rawValue: "top")

        #expect(tree.rootBySession[top] == top)
        #expect(tree.rootBySession[SessionID(rawValue: "under")] == top)
        #expect(
            await store.diagnostics(for: "host-1")
                .contains(
                    HydrangeaProjectionDiagnostic(
                        session: top, kind: .rootBelowNode(advertised: SessionID(rawValue: "under")))))
    }

    @Test("The dependency tree is derived from its own field and never merged with the worker tree")
    func dependencyTreeIsIndependent() async throws {
        let (store, _) = await store([
            Fixture.session("a", createdAt: 0),
            Fixture.session("b", createdAt: 1),
            Fixture.session(
                "c", createdAt: 2, workerParent: "a", workerRoot: "a", dependencyParent: "b"),
        ])
        let host = try #require(await store.host("host-1"))
        let a = SessionID(rawValue: "a")
        let b = SessionID(rawValue: "b")
        let c = SessionID(rawValue: "c")

        #expect(host.tree.parentBySession[c] == a)
        #expect(host.dependencyTree.parentBySession[c] == b)
        #expect(host.dependencyTree.parentBySession[a] == nil)
        #expect(host.dependencyTree.childrenBySession[b]?.map(\.rawValue) == ["c"])
        #expect(host.dependencyTree.childrenBySession[a] == nil)
        #expect(host.tree.childrenBySession[b] == nil)
    }

    @Test("A dependency cycle is repaired without touching worker lineage")
    func dependencyCycleRepair() async throws {
        let (store, _) = await store([
            Fixture.session("dep-a", createdAt: 0, workerParent: "dep-b", dependencyParent: "dep-b"),
            Fixture.session("dep-b", createdAt: 1, dependencyParent: "dep-a"),
        ])
        let host = try #require(await store.host("host-1"))
        let a = SessionID(rawValue: "dep-a")
        let b = SessionID(rawValue: "dep-b")

        #expect(host.dependencyTree.parentBySession[a] == nil)
        #expect(host.dependencyTree.parentBySession[b] == a)
        #expect(host.tree.parentBySession[a] == b)
    }
}

@Suite("Approval subscription buckets")
struct HydrangeaProjectionApprovalTests {
    private func openedStore() async -> (HydrangeaProjectionStore, HydrangeaProjectionConnectionID) {
        let store = HydrangeaProjectionStore()
        let connection = await store.connect(
            hostID: "host-1",
            hostLabel: "Studio",
            capabilities: Fixture.capabilities(unifiedProjection: true),
            connectivity: .connected(transport: .lan))
        await store.replaceSessions(
            [
                Fixture.session("root", createdAt: 0),
                Fixture.session("mid", createdAt: 1, workerParent: "root", workerRoot: "root"),
                Fixture.session("leaf", createdAt: 2, workerParent: "mid", workerRoot: "root"),
            ],
            for: "host-1", connection: connection)
        return (store, connection)
    }

    @Test("A live request folds into the exact, parent-chain and root buckets alike")
    func liveRequestFoldsIntoEveryOpenBucket() async throws {
        let (store, connection) = await openedStore()
        let request = Fixture.approval("ap-1", session: "leaf")

        for subscription in ["leaf", "mid", "root"] {
            await store.upsertApproval(
                request, for: SessionID(rawValue: subscription), hostID: "host-1",
                connection: connection)
        }

        let buckets = try #require(await store.host("host-1")?.approvalsBySubscription)
        #expect(buckets.count == 3)
        for subscription in ["leaf", "mid", "root"] {
            #expect(buckets[SessionID(rawValue: subscription)]?.map(\.id.rawValue) == ["ap-1"])
        }
    }

    @Test("Resolution retires the id from every bucket that held it")
    func resolutionRemovesFromEveryBucket() async throws {
        let (store, connection) = await openedStore()
        let shared = Fixture.approval("ap-1", session: "leaf", createdAt: 0)
        let other = Fixture.approval("ap-2", session: "mid", createdAt: 1)

        for subscription in ["leaf", "mid", "root"] {
            await store.upsertApproval(
                shared, for: SessionID(rawValue: subscription), hostID: "host-1",
                connection: connection)
        }
        await store.upsertApproval(
            other, for: SessionID(rawValue: "root"), hostID: "host-1", connection: connection)

        await store.resolveApproval(
            ApprovalID(rawValue: "ap-1"), for: "host-1", connection: connection)

        let buckets = try #require(await store.host("host-1")?.approvalsBySubscription)
        // The two buckets that held nothing else are gone; the root bucket keeps its survivor.
        #expect(buckets[SessionID(rawValue: "leaf")] == nil)
        #expect(buckets[SessionID(rawValue: "mid")] == nil)
        #expect(buckets[SessionID(rawValue: "root")]?.map(\.id.rawValue) == ["ap-2"])
    }

    @Test("A bucket is replacement state, sorted oldest first with an id tie-break")
    func bucketIsReplacementStateAndSorted() async throws {
        let (store, connection) = await openedStore()
        let subscription = SessionID(rawValue: "root")

        await store.replaceApprovals(
            [
                Fixture.approval("ap-c", session: "leaf", createdAt: 5),
                Fixture.approval("ap-b", session: "mid", createdAt: 1),
                Fixture.approval("ap-a", session: "root", createdAt: 1),
            ],
            for: subscription, hostID: "host-1", connection: connection)

        var buckets = try #require(await store.host("host-1")?.approvalsBySubscription)
        #expect(buckets[subscription]?.map(\.id.rawValue) == ["ap-a", "ap-b", "ap-c"])

        // Replacement, not a merge: what the new state omits is gone.
        await store.replaceApprovals(
            [Fixture.approval("ap-c", session: "leaf", createdAt: 5)],
            for: subscription, hostID: "host-1", connection: connection)
        buckets = try #require(await store.host("host-1")?.approvalsBySubscription)
        #expect(buckets[subscription]?.map(\.id.rawValue) == ["ap-c"])

        // An empty replacement state retires the bucket outright.
        await store.replaceApprovals(
            [], for: subscription, hostID: "host-1", connection: connection)
        #expect(await store.host("host-1")?.approvalsBySubscription.isEmpty == true)
    }

    @Test("A closed pane's bucket is dropped without touching its siblings")
    func clearingOneBucketLeavesOthers() async throws {
        let (store, connection) = await openedStore()
        let request = Fixture.approval("ap-1", session: "leaf")
        await store.upsertApproval(
            request, for: SessionID(rawValue: "leaf"), hostID: "host-1", connection: connection)
        await store.upsertApproval(
            request, for: SessionID(rawValue: "root"), hostID: "host-1", connection: connection)

        await store.clearApprovals(
            for: SessionID(rawValue: "leaf"), hostID: "host-1", connection: connection)

        let buckets = try #require(await store.host("host-1")?.approvalsBySubscription)
        #expect(buckets[SessionID(rawValue: "leaf")] == nil)
        #expect(buckets[SessionID(rawValue: "root")]?.map(\.id.rawValue) == ["ap-1"])
    }
}
