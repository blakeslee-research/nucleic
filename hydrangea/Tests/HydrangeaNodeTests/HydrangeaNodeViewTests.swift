import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
@testable import HydrangeaNode

// Tenancy T4, part V-B (plan §7.2.5): the node view layer driven through a node whose client runtime is
// `NodeTestPeerClientRuntime`, through real presence emissions (`receivePeerPresence` -> `publishPeerSnapshot`).
// Every wait is bounded.

// MARK: - Shared fixtures (also used by HydrangeaNodeViewFollowTests and HydrangeaNodeViewDiffTests)

let viewTestDate = Date(timeIntervalSince1970: 1_704_164_645)

func viewTestSummary(_ id: String, project: String, lastSeq: UInt64 = 1, title: String = "t") -> SessionSummary {
    SessionSummary(
        sessionID: SessionID(rawValue: id), projectID: project, projectName: project, backend: .claudeCode,
        status: .awaitingInput, title: title, branch: "main", lastSeq: lastSeq, diffStat: nil,
        updatedAt: viewTestDate)
}

func viewTestProject(_ id: String, repoKey: String? = nil) -> WireProject {
    WireProject(
        id: ProjectID(rawValue: id), name: id, defaultBranch: "main", sessionCount: 0, activeCount: 0,
        repoKey: repoKey)
}

func viewTestDashboard(_ projects: [WireProject]) -> DashboardSnapshot {
    DashboardSnapshot(
        counts: DashboardCounts(projects: projects.count, chats: 0, activeChats: 0, messages: 0, activeDays: 0),
        activity: [], projects: projects, todos: [])
}

func viewTestPresence(
    _ id: String, kind: PeerKind = .mac, connected: Bool = true, listReceived: Bool = true,
    dashboardReceived: Bool = true, transcripts: Bool = true, sessions: [SessionSummary] = [],
    projects: [WireProject]? = nil
) -> PeerClient.PeerPresence {
    var presence = PeerClient.PeerPresence(
        deviceID: id, label: "Host \(id)", kind: kind, connected: connected, grantedScope: .view,
        sessions: sessions, dashboard: projects.map(viewTestDashboard), sessionListReceived: listReceived)
    presence.dashboardReceived = dashboardReceived
    presence.canSyncTranscripts = transcripts
    return presence
}

func viewTestEvent(_ session: String, seq: UInt64, text: String = "x") -> AgentEvent {
    AgentEvent(
        sessionID: SessionID(rawValue: session), seq: seq, at: viewTestDate, backend: .claudeCode, nativeType: nil,
        kind: .assistantText(TextChunk(messageID: "m\(seq)", text: text, isPartial: false)))
}

/// Polls `condition` every 10 ms until it holds or `timeout` passes.
func viewTestEventually(timeout: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

/// The view error `body` threw, nil when it returned.
func viewTestError<T>(_ body: () async throws -> T) async -> HydrangeaNodeViewError? {
    do {
        _ = try await body()
        return nil
    } catch let error as HydrangeaNodeViewError {
        return error
    } catch {
        Issue.record("unexpected error \(error)")
        return nil
    }
}

/// A started node on the test runtime with its first client committed.
struct ViewTestHarness {
    let runtime: NodeTestRuntime
    let node: HydrangeaNode

    var client: NodeTestPeerClientRuntime { runtime.client(generation: 1) }

    static func make() async -> ViewTestHarness {
        let runtime = NodeTestRuntime(
            timeoutClock: NodeTestClockProbe(), probedSleepDurations: [.seconds(3_600)])
        let node = runtime.makeNode(enabled: [.tailnet])
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        return ViewTestHarness(runtime: runtime, node: node)
    }

    /// Emits `presences` on the committed client and waits until the node published exactly them.
    @discardableResult
    func publish(_ presences: [PeerClient.PeerPresence]) async -> Bool {
        let expected = presences.map(MeshPeer.init).sorted { $0.deviceID < $1.deviceID }
        client.emitPresence(presences)
        let published = await viewTestEventually { await node.viewPeerSnapshot()?.peers == expected }
        #expect(published, "the node never published the emitted presences")
        return published
    }
}

// MARK: - Tests

@Suite("HydrangeaNode view layer: hosts, sessions, scope, paging, cursors")
struct HydrangeaNodeViewTests {
    @Test("hosts and sessions narrow by scope.hosts")
    func scopeByHosts() async {
        let harness = await ViewTestHarness.make()
        let view = HydrangeaNodeView(node: harness.node)
        await harness.publish([
            viewTestPresence("host-a", sessions: [viewTestSummary("a-1", project: "pa")], projects: [viewTestProject("pa")]),
            viewTestPresence("host-b", sessions: [viewTestSummary("b-1", project: "pb")], projects: [viewTestProject("pb")]),
        ])

        let all = await view.hosts(scope: .everything, maxBytes: nil)
        #expect(all.hosts.map(\.deviceID) == ["host-a", "host-b"])
        #expect(!all.truncated)

        let onlyB = HydrangeaNodeViewScope(hosts: ["host-b"])
        let narrowed = await view.hosts(scope: onlyB, maxBytes: nil)
        #expect(narrowed.hosts.map(\.deviceID) == ["host-b"])
        let sessions = await view.sessions(scope: onlyB, project: nil, after: nil, wait: nil, page: .init())
        #expect(sessions.hosts.map(\.host.deviceID) == ["host-b"])
        #expect(sessions.hosts.flatMap(\.sessions).map(\.sessionID.rawValue) == ["b-1"])

        // A host outside the scope is outOfScope for a single-session read, the same answer as an unknown one.
        let error = await viewTestError { try await view.session(SessionID(rawValue: "a-1"), on: "host-a", scope: onlyB) }
        expectEqual(error, .outOfScope)
        let unknown = await viewTestError {
            try await view.session(SessionID(rawValue: "a-1"), on: "host-zz", scope: .everything)
        }
        expectEqual(unknown, .outOfScope)
        let found = try? await view.session(SessionID(rawValue: "a-1"), on: "host-a", scope: .everything)
        expectEqual(found?.sessionID.rawValue, "a-1")
        await view.stop()
        await harness.node.stop()
    }

    @Test("sessions page by limit and by maxBytes, and the token resumes exactly")
    func pagingResumesExactly() async {
        let harness = await ViewTestHarness.make()
        let view = HydrangeaNodeView(node: harness.node)
        let aSessions = (1...5).map { viewTestSummary("a-\($0)", project: "pa") }
        let bSessions = (1...4).map { viewTestSummary("b-\($0)", project: "pb") }
        await harness.publish([
            viewTestPresence("host-a", sessions: aSessions, projects: [viewTestProject("pa")]),
            viewTestPresence("host-b", sessions: bSessions, projects: [viewTestProject("pb")]),
        ])
        let everyID = (aSessions + bSessions).map(\.sessionID.rawValue)

        // By limit.
        var collected: [String] = []
        var token: String?
        var pages = 0
        repeat {
            let answer = await view.sessions(
                scope: .everything, project: nil, after: nil, wait: nil, page: .init(limit: 2, token: token))
            collected += answer.hosts.flatMap(\.sessions).map(\.sessionID.rawValue)
            #expect(answer.hosts.flatMap(\.sessions).count <= 2)
            #expect(answer.truncated == (answer.nextPage != nil))
            token = answer.nextPage
            pages += 1
        } while token != nil && pages < 20
        #expect(collected == everyID)
        #expect(pages == 5)

        // By bytes: a budget of about one summary still advances one session at a time.
        let one = (try? JSONEncoder().encode(aSessions[0]).count) ?? 0
        collected = []
        token = nil
        pages = 0
        repeat {
            let answer = await view.sessions(
                scope: .everything, project: nil, after: nil, wait: nil,
                page: .init(limit: 1_000, maxBytes: one, token: token))
            collected += answer.hosts.flatMap(\.sessions).map(\.sessionID.rawValue)
            token = answer.nextPage
            pages += 1
        } while token != nil && pages < 40
        #expect(collected == everyID)
        #expect(pages >= everyID.count)

        // A malformed token reads the first page.
        let fresh = await view.sessions(
            scope: .everything, project: nil, after: nil, wait: nil, page: .init(limit: 2, token: "not-a-token"))
        #expect(fresh.hosts.flatMap(\.sessions).map(\.sessionID.rawValue) == ["a-1", "a-2"])

        // A limit over the cap is clamped.
        let capped = HydrangeaNodeView(node: harness.node, limits: HydrangeaNodeViewLimits(maxPageSessions: 3))
        let clamped = await capped.sessions(
            scope: .everything, project: nil, after: nil, wait: nil, page: .init(limit: 1_000_000))
        #expect(clamped.hosts.flatMap(\.sessions).count == 3)
        #expect(clamped.truncated)
        await capped.stop()
        await view.stop()
        await harness.node.stop()
    }

}
