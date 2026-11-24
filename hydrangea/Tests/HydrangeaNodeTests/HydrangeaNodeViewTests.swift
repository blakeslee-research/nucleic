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

/// Elapsed time of `body`.
func viewTestTimed<T>(_ body: () async -> T) async -> (T, Duration) {
    let start = ContinuousClock.now
    let value = await body()
    return (value, start.duration(to: .now))
}

/// Waits until a `sessions` call is parked on `view` (a bounded condition, not a fixed sleep).
func viewTestSessionsParked(_ view: HydrangeaNodeView) async -> Bool {
    await viewTestEventually { await !view.parkedSessionMarks().isEmpty }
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

    @Test("projectKeys narrows a guest's view by repoKey; a project without one is outside every non-nil set")
    func scopeByProjectKeys() async {
        let harness = await ViewTestHarness.make()
        let view = HydrangeaNodeView(node: harness.node)
        await harness.publish([
            viewTestPresence(
                "host-a",
                sessions: [
                    viewTestSummary("a-1", project: "local-1"),
                    viewTestSummary("a-2", project: "local-2"),
                    viewTestSummary("a-3", project: "local-3"),
                ],
                projects: [
                    viewTestProject("local-1", repoKey: "repo:one"),
                    viewTestProject("local-2", repoKey: "repo:two"),
                    viewTestProject("local-3"),
                ]),
        ])
        let scope = HydrangeaNodeViewScope(projectKeys: ["repo:one"])
        let answer = await view.sessions(scope: scope, project: nil, after: nil, wait: nil, page: .init())
        #expect(answer.hosts.count == 1)
        #expect(answer.hosts.flatMap(\.projects).map(\.id.rawValue) == ["local-1"])
        #expect(answer.hosts.flatMap(\.sessions).map(\.sessionID.rawValue) == ["a-1"])

        // Naming an excluded project by its host-local ID does not reach it.
        let byLocalID = await view.sessions(scope: scope, project: "local-2", after: nil, wait: nil, page: .init())
        #expect(byLocalID.hosts.flatMap(\.sessions).isEmpty)
        // Naming the kept one by repoKey or by local ID both match.
        let byKey = await view.sessions(scope: .everything, project: "repo:two", after: nil, wait: nil, page: .init())
        #expect(byKey.hosts.flatMap(\.sessions).map(\.sessionID.rawValue) == ["a-2"])
        let byID = await view.sessions(scope: .everything, project: "local-2", after: nil, wait: nil, page: .init())
        #expect(byID.hosts.flatMap(\.sessions).map(\.sessionID.rawValue) == ["a-2"])

        // A session of a project with no repoKey is outOfScope for a single read too.
        let error = await viewTestError { try await view.session(SessionID(rawValue: "a-3"), on: "host-a", scope: scope) }
        expectEqual(error, .outOfScope)

        // A member's view carries no repoKey: a non-nil set leaves nothing.
        await harness.publish([
            viewTestPresence(
                "host-a", sessions: [viewTestSummary("a-1", project: "local-1")], projects: [viewTestProject("local-1")]),
        ])
        let member = await view.sessions(scope: scope, project: nil, after: nil, wait: nil, page: .init())
        #expect(member.hosts.flatMap(\.sessions).isEmpty)
        #expect(member.hosts.flatMap(\.projects).isEmpty)
        await view.stop()
        await harness.node.stop()
    }

    @Test("a peer without its list on the current connection, or not connected, serves nothing it holds")
    func noListNoSessions() async {
        let harness = await ViewTestHarness.make()
        let view = HydrangeaNodeView(node: harness.node)
        let held = [viewTestSummary("a-1", project: "pa")]
        await harness.publish([
            viewTestPresence(
                "host-a", listReceived: false, dashboardReceived: false, sessions: held,
                projects: [viewTestProject("pa")]),
            viewTestPresence("host-b", connected: false, sessions: [viewTestSummary("b-1", project: "pb")],
                projects: [viewTestProject("pb")]),
        ])
        let answer = await view.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())
        #expect(answer.hosts.map(\.host.deviceID) == ["host-a", "host-b"])
        #expect(answer.hosts.allSatisfy { $0.sessions.isEmpty && $0.projects.isEmpty })
        #expect(answer.hosts.allSatisfy { !$0.host.sessionListReceived })
        let error = await viewTestError { try await view.session(SessionID(rawValue: "a-1"), on: "host-a", scope: .everything) }
        expectEqual(error, .outOfScope)
        let offline = await viewTestError {
            try await view.session(SessionID(rawValue: "b-1"), on: "host-b", scope: .everything)
        }
        expectEqual(offline, .hostNotConnected("host-b"))
        await view.stop()
        await harness.node.stop()
    }

    @Test("the hold-over case: a reconnect with the previous list and dashboard still held serves neither until each arrives")
    func holdOverAcrossReconnect() async {
        let harness = await ViewTestHarness.make()
        let view = HydrangeaNodeView(node: harness.node)
        let oldSessions = [viewTestSummary("old-1", project: "p-old")]
        let oldProjects = [viewTestProject("p-old", repoKey: "repo:old")]
        let guestScope = HydrangeaNodeViewScope(projectKeys: ["repo:old", "repo:new"])

        // Reconnected; the previous connection's list and dashboard are still held.
        await harness.publish([
            viewTestPresence(
                "host-a", listReceived: false, dashboardReceived: false, sessions: oldSessions, projects: oldProjects),
        ])
        var answer = await view.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())
        #expect(answer.hosts.flatMap(\.sessions).isEmpty)
        #expect(answer.hosts.flatMap(\.projects).isEmpty)

        // The new list arrived (narrowed), the dashboard has not: sessions without projects; a key-scoped caller gets
        // no session at all (its projects cannot be resolved yet).
        let newSessions = [viewTestSummary("new-1", project: "p-new")]
        await harness.publish([
            viewTestPresence(
                "host-a", listReceived: true, dashboardReceived: false, sessions: newSessions, projects: oldProjects),
        ])
        answer = await view.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())
        #expect(answer.hosts.flatMap(\.sessions).map(\.sessionID.rawValue) == ["new-1"])
        #expect(answer.hosts.flatMap(\.projects).isEmpty)
        let scoped = await view.sessions(scope: guestScope, project: nil, after: nil, wait: nil, page: .init())
        #expect(scoped.hosts.flatMap(\.sessions).isEmpty)

        // The dashboard arrived: projects too.
        await harness.publish([
            viewTestPresence(
                "host-a", sessions: newSessions, projects: [viewTestProject("p-new", repoKey: "repo:new")]),
        ])
        answer = await view.sessions(scope: guestScope, project: nil, after: nil, wait: nil, page: .init())
        #expect(answer.hosts.flatMap(\.sessions).map(\.sessionID.rawValue) == ["new-1"])
        #expect(answer.hosts.flatMap(\.projects).map(\.id.rawValue) == ["p-new"])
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

    @Test("hosts are cut at maxBytes with truncated set, at least one each time")
    func hostsCutAtMaxBytes() async {
        let harness = await ViewTestHarness.make()
        let view = HydrangeaNodeView(node: harness.node)
        await harness.publish((1...4).map { viewTestPresence("host-\($0)") })
        let answer = await view.hosts(scope: .everything, maxBytes: 1)
        #expect(answer.hosts.count == 1)
        #expect(answer.truncated)
        await view.stop()
        await harness.node.stop()
    }

    @Test("a cursor from another epoch is answered at once, never parked")
    func foreignEpochAnsweredAtOnce() async {
        let harness = await ViewTestHarness.make()
        let view = HydrangeaNodeView(node: harness.node)
        await harness.publish([viewTestPresence("host-a", sessions: [viewTestSummary("a-1", project: "pa")])])
        let current = await view.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())
        let foreign = HydrangeaNodeViewCursor(
            epoch: current.cursor.epoch &+ 1, generation: current.cursor.generation, sequence: current.cursor.sequence)
        let (answer, elapsed) = await viewTestTimed {
            await view.sessions(scope: .everything, project: nil, after: foreign, wait: .seconds(30), page: .init())
        }
        #expect(elapsed < .seconds(5))
        #expect(answer.cursor.epoch == current.cursor.epoch)
        #expect(answer.hosts.flatMap(\.sessions).map(\.sessionID.rawValue) == ["a-1"])

        // A second view over the same node has its own epoch.
        let other = HydrangeaNodeView(node: harness.node)
        let otherAnswer = await other.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())
        #expect(otherAnswer.cursor.epoch != current.cursor.epoch)
        await other.stop()
        await view.stop()
        await harness.node.stop()
    }

    @Test("sessions(after:wait:) returns at the next change and at the wait's end")
    func longPollReturnsAtChangeOrDeadline() async {
        let harness = await ViewTestHarness.make()
        let view = HydrangeaNodeView(node: harness.node)
        await harness.publish([viewTestPresence("host-a", sessions: [viewTestSummary("a-1", project: "pa")])])
        let first = await view.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())

        // No change: returns at the wait's end. (A feed bump that changes nothing this caller is served does not end the
        // wait early, so the lower bound holds whatever else bumps the feed; the cursor may still have moved.)
        let (idle, idleElapsed) = await viewTestTimed {
            await view.sessions(
                scope: .everything, project: nil, after: first.cursor, wait: .milliseconds(300), page: .init())
        }
        #expect(idleElapsed >= .milliseconds(250))
        #expect(idleElapsed < .seconds(10))
        #expect(idle.cursor.epoch == first.cursor.epoch)
        #expect(idle.hosts == first.hosts)

        // A change while parked: returns with it, well before the wait.
        let parked = Task {
            await view.sessions(scope: .everything, project: nil, after: idle.cursor, wait: .seconds(30), page: .init())
        }
        #expect(await viewTestSessionsParked(view))
        await harness.publish([
            viewTestPresence(
                "host-a", sessions: [viewTestSummary("a-1", project: "pa"), viewTestSummary("a-2", project: "pa")]),
        ])
        let (changed, changedElapsed) = await viewTestTimed { await parked.value }
        #expect(changedElapsed < .seconds(10))
        #expect(changed.cursor.sequence > first.cursor.sequence)
        #expect(changed.hosts.flatMap(\.sessions).map(\.sessionID.rawValue) == ["a-1", "a-2"])

        // `wait` is capped at maxWait.
        let short = HydrangeaNodeView(node: harness.node, limits: HydrangeaNodeViewLimits(maxWait: .milliseconds(200)))
        let latest = await short.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())
        let (_, cappedElapsed) = await viewTestTimed {
            await short.sessions(scope: .everything, project: nil, after: latest.cursor, wait: .seconds(60), page: .init())
        }
        #expect(cappedElapsed < .seconds(10))
        await short.stop()
        await view.stop()
        await harness.node.stop()
    }

    @Test("the identity reset's bump wakes a parked caller, which then sees no host")
    func identityResetWakesParkedCaller() async throws {
        let fixture = try makeNodeTestPersistenceImportFixture()
        defer { fixture.remove() }
        let runtime = NodeTestRuntime(persistenceRuntime: fixture.runtime)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        let harness = ViewTestHarness(runtime: runtime, node: node)
        await harness.publish([viewTestPresence("host-a", sessions: [viewTestSummary("a-1", project: "pa")])])
        let view = HydrangeaNodeView(node: node)
        let first = await view.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())
        #expect(first.hosts.count == 1)

        let parked = Task {
            await view.sessions(scope: .everything, project: nil, after: first.cursor, wait: .seconds(30), page: .init())
        }
        #expect(await viewTestSessionsParked(view))
        let before = node.viewChanges.current
        try await node.resetIdentityAndPairings()
        #expect(node.viewChanges.current > before)
        let (answer, elapsed) = await viewTestTimed { await parked.value }
        #expect(elapsed < .seconds(10))
        #expect(answer.cursor != first.cursor)
        // Whatever the restarted client publishes next, host-a's old session is not in it.
        #expect(!answer.hosts.flatMap(\.sessions).contains { $0.sessionID.rawValue == "a-1" })
        await view.stop()
        await node.stop()
    }

    @Test("stop() wakes a parked caller")
    func stopWakesParkedCaller() async {
        let harness = await ViewTestHarness.make()
        let view = HydrangeaNodeView(node: harness.node)
        await harness.publish([viewTestPresence("host-a")])
        let first = await view.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())
        let parked = Task {
            await view.sessions(scope: .everything, project: nil, after: first.cursor, wait: .seconds(30), page: .init())
        }
        #expect(await viewTestSessionsParked(view))
        await view.stop()
        let (_, elapsed) = await viewTestTimed { await parked.value }
        #expect(elapsed < .seconds(10))
        await harness.node.stop()
    }

    @Test("100 feed bumps that change nothing for a parked caller do not answer it; a real change does at once")
    func unchangedBumpsKeepCallerParked() async {
        let harness = await ViewTestHarness.make()
        let view = HydrangeaNodeView(node: harness.node)
        await harness.publish([
            viewTestPresence("host-a", sessions: [viewTestSummary("a-1", project: "pa")]),
            viewTestPresence("host-b", sessions: [viewTestSummary("b-1", project: "pb")]),
        ])
        let scope = HydrangeaNodeViewScope(hosts: ["host-a"])
        let first = await view.sessions(scope: scope, project: nil, after: nil, wait: nil, page: .init())
        #expect(first.hosts.flatMap(\.sessions).map(\.sessionID.rawValue) == ["a-1"])
        let parked = Task {
            await view.sessions(scope: scope, project: nil, after: first.cursor, wait: .seconds(30), page: .init())
        }
        #expect(await viewTestSessionsParked(view))

        // 100 bumps of the node's feed with nothing changed, and a real change on a host outside the caller's scope.
        for _ in 0..<100 { harness.node.viewChanges.bump() }
        await harness.publish([
            viewTestPresence("host-a", sessions: [viewTestSummary("a-1", project: "pa")]),
            viewTestPresence(
                "host-b", sessions: [viewTestSummary("b-1", project: "pb"), viewTestSummary("b-2", project: "pb")]),
        ])
        // The caller saw every bump and parked again past the latest one: it is still waiting, not answered.
        let caughtUp = await viewTestEventually {
            await view.parkedSessionMarks().contains(harness.node.viewChanges.current)
        }
        #expect(caughtUp)

        // A change to what the caller is served is answered at the wake that shows it.
        let (changed, elapsed) = await viewTestTimed { () -> HydrangeaNodeViewSessions in
            await harness.publish([
                viewTestPresence(
                    "host-a", sessions: [viewTestSummary("a-1", project: "pa"), viewTestSummary("a-2", project: "pa")]),
                viewTestPresence(
                    "host-b", sessions: [viewTestSummary("b-1", project: "pb"), viewTestSummary("b-2", project: "pb")]),
            ])
            return await parked.value
        }
        #expect(elapsed < .seconds(5))
        #expect(changed.hosts.flatMap(\.sessions).map(\.sessionID.rawValue) == ["a-1", "a-2"])
        #expect(changed.cursor.sequence > first.cursor.sequence)

        // A cursor a few bumps old whose view is unchanged still parks (it is not answered at once).
        for _ in 0..<3 { harness.node.viewChanges.bump() }
        let stale = Task {
            await view.sessions(scope: scope, project: nil, after: changed.cursor, wait: .seconds(30), page: .init())
        }
        #expect(await viewTestSessionsParked(view))
        await view.stop()
        _ = await stale.value
        await harness.node.stop()
    }

    @Test("presence serves runner cards whole, narrowed by scope.hosts only, cut at maxBytes")
    func presenceCards() async {
        let harness = await ViewTestHarness.make()
        let view = HydrangeaNodeView(node: harness.node)
        await harness.publish([viewTestPresence("host-a"), viewTestPresence("host-b")])
        for (index, hostID) in ["host-a", "host-b"].enumerated() {
            let card = RunnerPresence(
                hostName: hostID, kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
                activeSessionCount: 0, backends: [], projects: [], canCreateProjects: true, updatedAt: viewTestDate)
            await harness.client.emitCast(
                .live([WireCast(
                    originHostID: hostID, channel: MeshCastChannel.runnerPresence,
                    castSeq: UInt64(index + 1), mode: .state, key: hostID, typeID: RunnerPresence.typeID,
                    payload: card.encodedCastPayload()!, sentAt: viewTestDate)]),
                from: hostID)
        }
        let both = await viewTestEventually { await view.presence(scope: .everything, maxBytes: nil).cards.count == 2 }
        #expect(both)
        let narrowed = await view.presence(scope: HydrangeaNodeViewScope(hosts: ["host-b"]), maxBytes: nil)
        #expect(Array(narrowed.cards.keys) == ["host-b"])
        #expect(!narrowed.truncated)
        // projectKeys does not narrow cards (decision 3).
        let keyed = await view.presence(scope: HydrangeaNodeViewScope(projectKeys: ["repo:x"]), maxBytes: nil)
        #expect(keyed.cards.count == 2)
        let cut = await view.presence(scope: .everything, maxBytes: 1)
        #expect(cut.cards.count == 1)
        #expect(cut.truncated)
        await view.stop()
        await harness.node.stop()
    }

    @Test("the view never reads the node's event stream: the app's single reader still receives every snapshot")
    func eventsStreamUntouched() async throws {
        // Source: no file of the layer names the stream or its continuation.
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let nodeSources = packageRoot.appendingPathComponent("Sources/HydrangeaNode")
        let viewFiles = try FileManager.default.contentsOfDirectory(
            at: nodeSources.appendingPathComponent("View"), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
            + [nodeSources.appendingPathComponent("HydrangeaNode+View.swift")]
        #expect(viewFiles.count == 5)
        // (`self.events` is not on the list: `HydrangeaNodeViewTranscriptPage` has a field of that name.)
        let forbidden = ["node.events", "node?.events", "eventsContinuation", "HydrangeaNode.Event", ".events.makeAsyncIterator"]
        for file in viewFiles {
            let source = try String(contentsOf: file, encoding: .utf8)
            for needle in forbidden {
                #expect(!source.contains(needle), "\(file.lastPathComponent) mentions \(needle)")
            }
        }

        // Behaviour: with the view busy, the test (standing in for the app, the one reader) still sees the snapshot.
        let harness = await ViewTestHarness.make()
        let view = HydrangeaNodeView(node: harness.node)
        await harness.publish([viewTestPresence("host-a", sessions: [viewTestSummary("a-1", project: "pa")])])
        _ = await view.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())
        _ = await view.hosts(scope: .everything, maxBytes: nil)
        let events = harness.node.events
        let sawSnapshot = Task { () -> Bool in
            for await event in events {
                if case .peersChanged(let snapshot) = event,
                   snapshot.peers.contains(where: { $0.deviceID == "host-a" }) {
                    return true
                }
            }
            return false
        }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(5))
            sawSnapshot.cancel()
        }
        let saw = await sawSnapshot.value
        timeout.cancel()
        #expect(saw)
        await view.stop()
        await harness.node.stop()
    }
}
