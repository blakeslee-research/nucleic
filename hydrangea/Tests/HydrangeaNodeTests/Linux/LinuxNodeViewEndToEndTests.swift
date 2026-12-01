import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore

@testable import HydrangeaNode

#if os(Linux)
/// Tenancy T4, part V-B (plan §7.2.8, "Linux end-to-end, two nodes"): the node view layer on a real guest (and a real
/// member) node viewing a real Mac-like node over loopback TCP, built from the `GuestTrustEndpoint` fixture and
/// `beginJoin` of `LinuxGuestTrustEndToEndTests.swift`. The Mac serves sessions, a dashboard, transcripts and a diff
/// through `ViewServingObservation`; the guest's view reads only what the Mac sent it.
///
/// Every guest here holds `mesh.view` for all projects. A node-built Mac serves guests through
/// `HydrangeaHostDelegateBridge`, which answers no `guestProjectKeys()`, so the project-scoped cases of §7.2.8 (a
/// guest's `repoKey`, a grant revised from project A to B, a key change ending a follow) are covered at the mesh level
/// by part V-A and are not driven here.
@Suite("Linux node view over loopback TCP", .serialized)
struct LinuxNodeViewEndToEndTests {
    private static let viewTerms = GuestGrantTerms(grants: [.meshView], projects: [GuestGrant.allProjects])
    private static let holder = HydrangeaNodeViewHolder("control/c-e2e-reader")

    @Test("A guest sees the Mac's sessions and projects, follows new events, and gets the diff; an unlisted session is outOfScope")
    func guestSeesSessionsFollowsAndReadsDiff() async throws {
        let mac = GuestTrustEndpoint(name: "Serving Mac", kind: .mac)
        let served = ViewServingObservation.twoProjects(base: mac.control)
        let macNode = makeViewServingNode(mac, observation: served)
        let guest = GuestTrustEndpoint(name: "Guest Daemon", kind: .headless)
        let guestNode = guest.makeNode()
        let macID = mac.identity.hostID

        try await withRunning([macNode, guestNode]) {
            _ = try await pairGuest(
                guestNode, guestEndpoint: guest, host: macNode, hostEndpoint: mac, terms: Self.viewTerms)
            let view = HydrangeaNodeView(node: guestNode)

            #expect(await nodeTestEventually(timeout: .seconds(30)) {
                let answer = await view.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())
                return answer.hosts.flatMap(\.sessions).map(\.sessionID.rawValue)
                    == ViewServingObservation.allSessionIDs
                    && answer.hosts.flatMap(\.projects).count == 2
            })
            let hosts = await view.hosts(scope: .everything, maxBytes: nil)
            #expect(hosts.hosts.map(\.deviceID) == [macID])
            #expect(hosts.hosts.allSatisfy { $0.connected && $0.sessionListReceived })

            // Follow a session: the tail, then events the Mac emits while a reader is parked.
            let a1 = SessionID(rawValue: "a-1")
            let first = try await view.transcript(
                a1, on: macID, after: nil, limit: 50, maxBytes: 1 << 20, wait: nil, holder: Self.holder,
                scope: .everything)
            #expect(first.events.map(\.seq) == [1, 2, 3])
            let parked = Task {
                try await view.transcript(
                    a1, on: macID, after: 3, limit: 50, maxBytes: 1 << 20, wait: .seconds(20), holder: Self.holder,
                    scope: .everything)
            }
            try await Task.sleep(for: .milliseconds(300))
            await served.append([viewTestEvent("a-1", seq: 4), viewTestEvent("a-1", seq: 5)], to: a1)
            let page = try await parked.value
            expectEqual(page.events.map(\.seq).first, 4)
            #expect(page.ended == nil)

            // A session the Mac never listed: outOfScope, nothing opened.
            let unlisted = await viewTestError {
                try await view.transcript(
                    SessionID(rawValue: "not-listed"), on: macID, after: nil, limit: 10, maxBytes: 1 << 20, wait: nil,
                    holder: Self.holder, scope: .everything)
            }
            expectEqual(unlisted, .outOfScope)
            let unlistedDiff = await viewTestError {
                try await view.diff(SessionID(rawValue: "not-listed"), on: macID, maxBytes: nil, scope: .everything)
            }
            expectEqual(unlistedDiff, .outOfScope)

            // The diff, through the correlated fetch, cut at maxBytes.
            await served.setDiff(WireSessionDiff(
                sessionID: a1, stat: DiffStat(filesChanged: 1, added: 40, removed: 0), files: [],
                patch: String(repeating: "+line\n", count: 40)))
            let diff = try await view.diff(a1, on: macID, maxBytes: 12, scope: .everything)
            #expect(diff.sessionID == a1)
            #expect(diff.truncated)
            #expect(diff.patch.utf8.count <= 12)
            await view.stop()
        }
    }

    @Test("Revoking the guest: within 5 s the host shows disconnected, its sessions leave, the follow ends disconnected, nothing held over returns")
    func revocationEndsEverything() async throws {
        let mac = GuestTrustEndpoint(name: "Serving Mac", kind: .mac)
        let served = ViewServingObservation.twoProjects(base: mac.control)
        let macNode = makeViewServingNode(mac, observation: served)
        let guest = GuestTrustEndpoint(name: "Guest Daemon", kind: .headless)
        let guestNode = guest.makeNode()
        let macID = mac.identity.hostID
        let guestID = guest.identity.hostID

        try await withRunning([macNode, guestNode]) {
            _ = try await pairGuest(
                guestNode, guestEndpoint: guest, host: macNode, hostEndpoint: mac, terms: Self.viewTerms)
            let view = HydrangeaNodeView(node: guestNode)
            #expect(await nodeTestEventually(timeout: .seconds(30)) {
                await !view.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())
                    .hosts.flatMap(\.sessions).isEmpty
            })
            let a1 = SessionID(rawValue: "a-1")
            _ = try await view.transcript(
                a1, on: macID, after: nil, limit: 50, maxBytes: 1 << 20, wait: nil, holder: Self.holder,
                scope: .everything)
            let parked = Task {
                try await view.transcript(
                    a1, on: macID, after: 3, limit: 50, maxBytes: 1 << 20, wait: .seconds(20), holder: Self.holder,
                    scope: .everything)
            }
            try await Task.sleep(for: .milliseconds(300))

            #expect(await macNode.revokePairedDevice(id: guestID))
            let (page, elapsed) = await viewTestTimed { try? await parked.value }
            #expect(elapsed < .seconds(6))
            expectEqual(page?.ended, .disconnected)
            #expect(await nodeTestEventually(timeout: .seconds(5)) {
                await view.hosts(scope: .everything, maxBytes: nil).hosts.allSatisfy { !$0.connected }
            })
            // No held-over session appears while the guest's redials fail.
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while ContinuousClock.now < deadline {
                let answer = await view.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())
                #expect(answer.hosts.flatMap(\.sessions).isEmpty)
                #expect(answer.hosts.flatMap(\.projects).isEmpty)
                try await Task.sleep(for: .milliseconds(50))
            }
            let error = await viewTestError {
                try await view.transcript(
                    a1, on: macID, after: nil, limit: 10, maxBytes: 1 << 20, wait: nil, holder: Self.holder,
                    scope: .everything)
            }
            expectEqual(error, .hostNotConnected(macID))
            await view.stop()
        }
    }

    @Test("A grant revision closes the connection: no session or project is served for the host before its new list arrives")
    func revisionServesNothingBeforeTheNewList() async throws {
        let mac = GuestTrustEndpoint(name: "Serving Mac", kind: .mac)
        let served = ViewServingObservation.twoProjects(base: mac.control)
        let macNode = makeViewServingNode(mac, observation: served)
        let guest = GuestTrustEndpoint(name: "Guest Daemon", kind: .headless)
        let guestNode = guest.makeNode()
        let macID = mac.identity.hostID
        let guestID = guest.identity.hostID

        try await withRunning([macNode, guestNode]) {
            _ = try await pairGuest(
                guestNode, guestEndpoint: guest, host: macNode, hostEndpoint: mac, terms: Self.viewTerms)
            let view = HydrangeaNodeView(node: guestNode)
            #expect(await nodeTestEventually(timeout: .seconds(30)) {
                await view.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())
                    .hosts.flatMap(\.projects).count == 2
            })
            let a1 = SessionID(rawValue: "a-1")
            _ = try await view.transcript(
                a1, on: macID, after: nil, limit: 50, maxBytes: 1 << 20, wait: nil, holder: Self.holder,
                scope: .everything)

            _ = try await macNode.updateGuestGrant(
                deviceID: guestID,
                terms: GuestGrantTerms(grants: [.meshView, .meshDispatch], projects: [GuestGrant.allProjects]))

            // Sample until the guest is back with its new list; every answer on the way keeps the rule.
            var sawDrop = false
            var back = false
            let deadline = ContinuousClock.now.advanced(by: .seconds(40))
            while ContinuousClock.now < deadline, !(sawDrop && back) {
                let answer = await view.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())
                for entry in answer.hosts {
                    if !entry.host.sessionListReceived {
                        sawDrop = true
                        #expect(entry.sessions.isEmpty)
                        #expect(entry.projects.isEmpty)
                    }
                    if !entry.projects.isEmpty { #expect(entry.host.sessionListReceived) }
                    if sawDrop, entry.host.sessionListReceived, !entry.sessions.isEmpty { back = true }
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(sawDrop || guestTrustLoggedClose(guestID, reason: "grant revised r1 to r2"))
            #expect(back)
            // The follow opened under the old connection ended; a new read opens a new one.
            let fresh = try await view.transcript(
                a1, on: macID, after: nil, limit: 50, maxBytes: 1 << 20, wait: nil, holder: Self.holder,
                scope: .everything)
            #expect(fresh.events.map(\.seq) == [1, 2, 3])
            await view.stop()
        }
    }

    @Test("A session the Mac drops from its list ends the open follow refused and leaves the view without a reconnect")
    func droppedSessionEndsFollowRefused() async throws {
        let mac = GuestTrustEndpoint(name: "Serving Mac", kind: .mac)
        let served = ViewServingObservation.twoProjects(base: mac.control)
        let macNode = makeViewServingNode(mac, observation: served)
        let guest = GuestTrustEndpoint(name: "Guest Daemon", kind: .headless)
        let guestNode = guest.makeNode()
        let macID = mac.identity.hostID

        try await withRunning([macNode, guestNode]) {
            _ = try await pairGuest(
                guestNode, guestEndpoint: guest, host: macNode, hostEndpoint: mac, terms: Self.viewTerms)
            let view = HydrangeaNodeView(node: guestNode)
            #expect(await nodeTestEventually(timeout: .seconds(30)) {
                await view.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())
                    .hosts.flatMap(\.sessions).count == 4
            })
            let a2 = SessionID(rawValue: "a-2")
            _ = try await view.transcript(
                a2, on: macID, after: nil, limit: 50, maxBytes: 1 << 20, wait: nil, holder: Self.holder,
                scope: .everything)
            let parked = Task {
                try await view.transcript(
                    a2, on: macID, after: 3, limit: 50, maxBytes: 1 << 20, wait: .seconds(20), holder: Self.holder,
                    scope: .everything)
            }
            try await Task.sleep(for: .milliseconds(300))
            await served.setSessions(ViewServingObservation.fixtureSessions.filter { $0.sessionID != a2 })

            let page = try await parked.value
            expectEqual(page.ended, .refused)
            #expect(await nodeTestEventually(timeout: .seconds(10)) {
                await !view.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())
                    .hosts.flatMap(\.sessions).contains { $0.sessionID == a2 }
            })
            let peer = await guestNode.viewPeerSnapshot()?.peers.first { $0.deviceID == macID }
            expectEqual(peer?.sessions.contains { $0.sessionID == a2 }, false)
            expectEqual(peer?.connected, true)
            let error = await viewTestError {
                try await view.transcript(
                    a2, on: macID, after: nil, limit: 10, maxBytes: 1 << 20, wait: nil, holder: Self.holder,
                    scope: .everything)
            }
            expectEqual(error, .outOfScope)
            await view.stop()
        }
    }

    @Test("A member headless node sees both projects, narrowed by hosts only; projectKeys leaves a member nothing")
    func memberSeesEverythingNarrowedByHosts() async throws {
        let mac = GuestTrustEndpoint(name: "Serving Mac", kind: .mac)
        let served = ViewServingObservation.twoProjects(base: mac.control)
        let macNode = makeViewServingNode(mac, observation: served)
        let member = GuestTrustEndpoint(name: "Member Daemon", kind: .headless)
        let memberNode = member.makeNode()
        let macID = mac.identity.hostID

        try await withRunning([macNode, memberNode]) {
            try await pairMember(memberNode, host: macNode, hostEndpoint: mac)
            let view = HydrangeaNodeView(node: memberNode)
            #expect(await nodeTestEventually(timeout: .seconds(30)) {
                let answer = await view.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())
                return answer.hosts.flatMap(\.sessions).count == 4 && answer.hosts.flatMap(\.projects).count == 2
            })
            let mine = await view.sessions(
                scope: HydrangeaNodeViewScope(hosts: [macID]), project: nil, after: nil, wait: nil, page: .init())
            #expect(mine.hosts.flatMap(\.sessions).count == 4)
            let other = await view.sessions(
                scope: HydrangeaNodeViewScope(hosts: ["someone-else"]), project: nil, after: nil, wait: nil,
                page: .init())
            #expect(other.hosts.isEmpty)
            // No repoKey on a member's dashboard (Q2 (A)): a key scope leaves nothing.
            let keyed = await view.sessions(
                scope: HydrangeaNodeViewScope(projectKeys: ["project.any"]), project: nil, after: nil, wait: nil,
                page: .init())
            #expect(keyed.hosts.flatMap(\.sessions).isEmpty)
            #expect(keyed.hosts.flatMap(\.projects).isEmpty)
            #expect(mine.hosts.flatMap(\.projects).allSatisfy { $0.repoKey == nil })
            await view.stop()
        }
    }
}

// MARK: - Harness (shared with LinuxNodeViewThreeNodeTests)

/// A Mac-like host observation that serves a scripted session list, dashboard, transcripts and diffs, and emits host
/// events (new transcript events, list changes) the way an app would.
actor ViewServingObservation: HydrangeaHostObservationDelegate {
    private let base: NodeTestHostDelegate
    private let kind: PeerKind
    private var sessions: [WireSessionSummary]
    private var projects: [WireProject]
    private var transcripts: [SessionID: [AgentEvent]]
    private var diffs: [SessionID: WireSessionDiff] = [:]
    private var listeners: [AsyncStream<HydrangeaHostEvent>.Continuation] = []

    init(
        base: NodeTestHostDelegate, kind: PeerKind = .mac, sessions: [WireSessionSummary], projects: [WireProject],
        transcripts: [SessionID: [AgentEvent]]
    ) {
        self.base = base
        self.kind = kind
        self.sessions = sessions
        self.projects = projects
        self.transcripts = transcripts
    }

    /// Two projects with two sessions each; every session holds events 1 to 3.
    static let fixtureSessions: [WireSessionSummary] = [
        viewTestSummary("a-1", project: "pa", lastSeq: 3), viewTestSummary("a-2", project: "pa", lastSeq: 3),
        viewTestSummary("b-1", project: "pb", lastSeq: 3), viewTestSummary("b-2", project: "pb", lastSeq: 3),
    ]
    static let allSessionIDs = fixtureSessions.map(\.sessionID.rawValue)

    /// The fixture sessions, each ID prefixed with `prefix` (so two Macs serve distinct sessions).
    static func twoProjects(base: NodeTestHostDelegate, prefix: String = "") -> ViewServingObservation {
        let renamed = fixtureSessions.map {
            viewTestSummary(prefix + $0.sessionID.rawValue, project: $0.projectID, lastSeq: 3)
        }
        var transcripts: [SessionID: [AgentEvent]] = [:]
        for summary in renamed {
            transcripts[summary.sessionID] = (1...3).map { viewTestEvent(summary.sessionID.rawValue, seq: $0) }
        }
        return ViewServingObservation(
            base: base, sessions: renamed, projects: [viewTestProject("pa"), viewTestProject("pb")],
            transcripts: transcripts)
    }

    func hostSnapshot() async -> HydrangeaHostSnapshot {
        let snapshot = await base.hostSnapshot()
        return HydrangeaHostSnapshot(
            hostInfo: snapshot.hostInfo, hostKind: kind, capabilities: snapshot.capabilities,
            modelCatalog: snapshot.modelCatalog,
            intelligenceCatalog: snapshot.intelligenceCatalog,
            releaseChannel: snapshot.releaseChannel)
    }

    func sessionSummaries() async -> [WireSessionSummary] { sessions }

    func sessionSnapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? {
        guard let summary = sessions.first(where: { $0.sessionID == id }) else { return nil }
        let all = transcripts[id] ?? []
        let recent = sinceSeq.map { after in all.filter { $0.seq > after } } ?? Array(all.suffix(200))
        return SessionSnapshot(
            summary: summary, recentEvents: recent, pendingApprovals: [], cursor: all.last?.seq ?? 0)
    }

    func dashboardSnapshot() async -> DashboardSnapshot { viewTestDashboard(projects) }

    func sessionDiff(_ id: SessionID) async -> WireSessionDiff? { diffs[id] }

    func transcriptBatch(_ id: SessionID, afterSeq: UInt64) async -> HydrangeaTranscriptBatch? {
        guard let all = transcripts[id] else { return nil }
        return HydrangeaTranscriptBatch(header: nil, revertEpoch: nil, events: all.filter { $0.seq > afterSeq })
    }

    func hostEvents() async -> AsyncStream<HydrangeaHostEvent> {
        let (stream, continuation) = AsyncStream<HydrangeaHostEvent>.makeStream()
        listeners.append(continuation)
        return stream
    }

    // MARK: Test controls

    /// Appends to a session's transcript and emits the events, as a running session would.
    func append(_ events: [AgentEvent], to id: SessionID) {
        transcripts[id, default: []] += events
        emit(.events(sessionID: id, events: events))
    }

    /// Replaces the session list and emits it.
    func setSessions(_ list: [WireSessionSummary]) {
        sessions = list
        emit(.sessionListChanged(list))
    }

    func setDiff(_ diff: WireSessionDiff) { diffs[diff.sessionID] = diff }

    private func emit(_ event: HydrangeaHostEvent) {
        for listener in listeners { listener.yield(event) }
    }
}

/// `GuestTrustEndpoint.makeNode()` with `observation` serving the host's sessions instead of the endpoint's empty
/// delegate. Pairing still goes through the endpoint's `control`, so `beginJoin` sees each request.
func makeViewServingNode(_ endpoint: GuestTrustEndpoint, observation: ViewServingObservation) -> HydrangeaNode {
    var dependencies = HydrangeaNodeServerDependencies.live(
        hostObservation: observation, hostControl: endpoint.control)
    dependencies.identityLoader = HydrangeaNodeIdentityLoader(load: { [identity = endpoint.identity] in identity })
    dependencies.pairedStoreFactory = HydrangeaPairedStoreFactory(
        makeStore: { [store = endpoint.store] _ in store },
        resetStore: { _, store in
            for device in await store.all() { await store.remove(device.deviceID) }
        })
    dependencies.pairedStoreURL = nil
    dependencies.persistenceRuntime = .nodeTest
    dependencies.durabilityRuntimeFactory = .nodeTestInert
    var client = dependencies.clientDependencies
    client.discoveryFactory = HydrangeaLANDiscoveryFactory { _ in nil }
    client.pathMonitorFactory = HydrangeaPathMonitorFactory { _, _ in nil }
    dependencies.clientDependencies = client

    let configuration = HydrangeaNode.Configuration(
        hostName: endpoint.name,
        selfKind: endpoint.kind,
        transports: TransportSelection(
            enabled: [.lan], directPathEnabled: false,
            lanListener: LANListenerConfiguration(
                bindHost: "127.0.0.1", port: 0, advertisedHosts: ["127.0.0.1"])),
        inboundPairingPolicy: .requireApproval,
        durabilityStoreRoot: FileManager.default.temporaryDirectory
            .appendingPathComponent("node-view-e2e-durability-\(UUID().uuidString)"),
        profile: .headless)
    let delegates = HydrangeaNode.Delegates(
        hostObservation: observation, hostControl: endpoint.control,
        durability: NodeTestEmptyDurabilityDataSource(), dispatch: nil)
    return HydrangeaNode(
        uncheckedForTesting: configuration,
        delegates: delegates,
        serverDependencies: dependencies)
}
#endif
