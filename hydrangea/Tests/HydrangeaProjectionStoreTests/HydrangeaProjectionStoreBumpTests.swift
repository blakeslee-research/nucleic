import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaProjectionStore

/// Canary 1034 sample: `bump` built and sorted the whole projection twice per upsert (once to ask
/// "does it differ?", once to stamp the new revision). It now derives once and assembles at each
/// revision. These tests pin that nothing a consumer can observe moved: the published rows, their
/// order, the tree, the pools, the diagnostics and the revision sequence equal what a reference
/// that derives from scratch (the old two-build path, written out here) produces, across a long
/// fixture of mixed upserts, removals, re-deliveries and project replacements.
@Suite("Projection store bump")
struct HydrangeaProjectionStoreBumpTests {
    private let hostID: HydrangeaProjectionHostID = "host-1"

    /// The reference: exactly what `build` did before the split, from the test's own mirror of the
    /// host's state.
    private struct Model {
        var projects: [WireProject] = []
        var sessions: [SessionID: SessionSummary] = [:]

        func projection(
            hostID: HydrangeaProjectionHostID, revision: UInt64
        ) -> (HydrangeaHostProjection, [HydrangeaProjectionDiagnostic]) {
            let ordered = sessions.values.sorted(by: hydrangeaProjectionOrderPrecedes)
            let ids = ordered.map(\.sessionID)
            var diagnostics: [HydrangeaProjectionDiagnostic] = []
            var tree = HydrangeaProjectionTree.empty
            var dependencies = HydrangeaDependencyTree.empty
            var pools: [ProjectID: [SessionSummary]] = [:]
            if !ordered.isEmpty {
                let worker = HydrangeaProjectionDerivation.workerTree(
                    sessions: ordered, orderedIDs: ids, summaryByID: sessions)
                tree = worker.tree
                diagnostics = worker.diagnostics
                let dependency = HydrangeaProjectionDerivation.dependencyTree(
                    sessions: ordered, orderedIDs: ids)
                dependencies = dependency.tree
                diagnostics.append(contentsOf: dependency.diagnostics)
                for session in ordered {
                    pools[ProjectID(rawValue: session.projectID), default: []].append(session)
                }
            }
            let projection = HydrangeaHostProjection(
                id: hostID, hostLabel: "Studio",
                capabilities: Fixture.capabilities(unifiedProjection: true),
                projects: projects, sessions: ordered, dashboard: nil,
                approvalsBySubscription: [:], peerFacets: nil,
                connectivity: .connected(transport: .lan), availability: .ready,
                revision: revision, tree: tree, dependencyTree: dependencies,
                sessionsByProject: pools)
            return (projection, diagnostics)
        }
    }

    /// A deterministic mixed row for step `n`: several projects, worker and dependency edges that
    /// sometimes dangle, point at themselves or close a cycle, and timestamps that reorder rows.
    private func row(_ n: Int) -> SessionSummary {
        let id = "s\(n % 14)"
        let parent = "s\((n * 7 + 3) % 16)"  // s14 and s15 never exist: a missing parent
        let dependency = "s\((n * 5 + 1) % 14)"
        return Fixture.session(
            id,
            project: "proj-\(n % 3)",
            title: "title \(n)",
            createdAt: n % 5 == 0 ? nil : TimeInterval((n * 13) % 40),
            updatedAt: TimeInterval((n * 17) % 50),
            workerParent: n % 3 == 0 ? nil : parent,
            workerRoot: n % 4 == 0 ? "s\(n % 14)" : nil,
            dependencyParent: n % 2 == 0 ? dependency : nil,
            lastSeq: UInt64(n))
    }

    @Test("The published projection equals a from-scratch reference across 80 mixed mutations")
    func publishedProjectionMatchesAReferenceRebuild() async {
        let store = HydrangeaProjectionStore()
        let connection = await store.connect(
            hostID: hostID, hostLabel: "Studio",
            capabilities: Fixture.capabilities(unifiedProjection: true),
            connectivity: .connected(transport: .lan))
        var model = Model()
        var revision = await store.host(hostID)?.revision ?? 0
        var global = await store.snapshot().revision
        var published = await store.host(hostID)
        var changes = 0
        var noOps = 0
        var removals = 0

        for n in 0..<80 {
            switch n {
            case _ where n % 13 == 12:
                let projects = [Fixture.project("proj-\(n % 3)", name: "P\(n)")]
                model.projects = projects.sorted { $0.id.rawValue < $1.id.rawValue }
                await store.replaceProjects(projects, for: hostID, connection: connection)
            case _ where n % 7 == 6:
                // Removal: a wholesale replace with a strict subset of what is held.
                let kept = model.sessions.values
                    .sorted { $0.sessionID.rawValue < $1.sessionID.rawValue }
                    .enumerated().filter { $0.offset % 2 == 0 }.map(\.element)
                model.sessions = Dictionary(uniqueKeysWithValues: kept.map { ($0.sessionID, $0) })
                removals += 1
                await store.replaceSessions(kept, for: hostID, connection: connection)
            case _ where n % 11 == 10:
                // A re-delivered identical row: an Equatable no-op that must change nothing.
                let existing = model.sessions.values.sorted {
                    $0.sessionID.rawValue < $1.sessionID.rawValue
                }.first
                if let existing {
                    await store.upsertSession(existing, for: hostID, connection: connection)
                } else {
                    let session = row(n)
                    model.sessions[session.sessionID] = session
                    await store.upsertSession(session, for: hostID, connection: connection)
                }
            default:
                let session = row(n)
                model.sessions[session.sessionID] = session
                await store.upsertSession(session, for: hostID, connection: connection)
            }

            // The reference at the previous revision decides whether a bump was due...
            let (atPrevious, _) = model.projection(hostID: hostID, revision: revision)
            let due = published != atPrevious
            if due {
                revision &+= 1
                global &+= 1
                changes += 1
            } else {
                noOps += 1
            }
            // ...and the published row must be exactly the reference stamped with that revision.
            let (expected, expectedDiagnostics) = model.projection(
                hostID: hostID, revision: revision)
            let actual = await store.host(hostID)
            #expect(actual == expected, "step \(n)")
            #expect(actual?.revision == revision, "step \(n)")
            #expect(await store.snapshot().revision == global, "step \(n)")
            #expect(await store.snapshot().hosts == [expected], "step \(n)")
            #expect(await store.diagnostics(for: hostID) == expectedDiagnostics, "step \(n)")
            published = actual
        }
        // The fixture exercised what it claims to: real changes, real no-ops, real removals.
        #expect(changes >= 50)
        #expect(noOps >= 1)
        #expect(removals >= 10)
    }

    @Test("A re-delivered identical row leaves both revisions alone and publishes nothing")
    func identicalRedeliveryIsANoOp() async {
        let store = HydrangeaProjectionStore()
        let connection = await store.connect(
            hostID: hostID, hostLabel: "Studio",
            capabilities: Fixture.capabilities(unifiedProjection: true),
            connectivity: .connected(transport: .lan))
        let session = Fixture.session("a", workerParent: "missing")
        await store.upsertSession(session, for: hostID, connection: connection)
        let before = await store.host(hostID)
        let globalBefore = await store.snapshot().revision
        let diagnosticsBefore = await store.diagnostics(for: hostID)
        #expect(!diagnosticsBefore.isEmpty)

        await store.upsertSession(session, for: hostID, connection: connection)

        #expect(await store.host(hostID) == before)
        #expect(await store.snapshot().revision == globalBefore)
        #expect(await store.diagnostics(for: hostID) == diagnosticsBefore)
    }

    @Test("Every change advances the host revision and the global revision by exactly one")
    func eachChangeAdvancesRevisionsByOne() async {
        let store = HydrangeaProjectionStore()
        let connection = await store.connect(
            hostID: hostID, hostLabel: "Studio",
            capabilities: Fixture.capabilities(unifiedProjection: true),
            connectivity: .connected(transport: .lan))
        var host = await store.host(hostID)?.revision ?? 0
        var global = await store.snapshot().revision
        for n in 0..<10 {
            await store.upsertSession(
                Fixture.session("s\(n)", updatedAt: TimeInterval(n)), for: hostID,
                connection: connection)
            host += 1
            global += 1
            #expect(await store.host(hostID)?.revision == host)
            #expect(await store.snapshot().revision == global)
        }
    }
}
