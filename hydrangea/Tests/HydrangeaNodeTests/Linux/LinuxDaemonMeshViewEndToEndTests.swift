import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore
import HydrangeadControl

@testable import HydrangeaNode
@testable import HydrangeadCore

#if !canImport(Network)
/// Node tenancy T4, part V-D, over real loopback TCP: a `hydrangead` (built by `HydrangeadDaemon`
/// in a temporary state directory, its own real node) paired as a guest to a Mac-like node that
/// serves sessions; a control client of the daemon reads `meshSessions`, follows `meshTranscript`
/// with `waitSeconds`, is capped per client, and learns of a revocation as `ended: "disconnected"`.
/// Only Linux compiles it, as `LinuxGuestTrustEndToEndTests` (no Bonjour here; the pairing code
/// carries the loopback address).
@Suite("hydrangead mesh view over loopback TCP", .serialized)
struct LinuxDaemonMeshViewEndToEndTests {
    private static let terms = GuestGrantTerms(
        grants: [.meshView], projects: [GuestGrant.allProjects])

    /// `body`'s result, or nil when it throws or has not finished after `seconds`.
    private static func within<T: Sendable>(
        _ seconds: Double, _ body: @escaping @Sendable () async throws -> T
    ) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { try? await body() }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private static func error(
        _ client: HydrangeadControlClient, _ request: ControlRequest
    ) async throws -> ControlError? {
        if case .error(let error) = try await client.send(request) { return error }
        return nil
    }

    @Test("a hydrangead paired as a guest serves the mesh view to a client holding mesh.view")
    func daemonServesTheMeshView() async throws {
        let mac = DaemonViewMacFixture()
        let macNode = mac.makeNode()
        let root = "/tmp/hyd-mv-\(UUID().uuidString.prefix(8).lowercased())"
        defer { try? FileManager.default.removeItem(atPath: root) }
        var configuration = HydrangeadConfiguration(
            hostName: "e2e-daemon", stateDirectory: root + "/state", runtimeDirectory: root + "/run",
            naming: .init(prefix: "hydmv"))
        // The daemon's default is no transport at all (`"transports": []`), which leaves its mesh
        // client off ("no connection methods are enabled"); a guest that dials needs the LAN one.
        configuration.node.transports = [.lan]
        let daemon = HydrangeadDaemon(configuration: configuration, plugins: HydrangeadPluginRegistry())

        try await withRunning([macNode]) {
            try await daemon.start()
            do {
                try await Self.exercise(daemon, configuration, macNode: macNode, mac: mac)
            } catch {
                await daemon.stop()
                throw error
            }
            await daemon.stop()
        }
    }

    private static func exercise(
        _ daemon: HydrangeadDaemon, _ configuration: HydrangeadConfiguration,
        macNode: HydrangeaNode, mac: DaemonViewMacFixture
    ) async throws {
        let macID = mac.identity.hostID
        let path = configuration.controlSocketPath

        // The first named client of the daemon's user is the operator (it may pair and read the
        // view); the next named one is pending; a legacy name holds the operator rights.
        let operatorClient = try await HydrangeadControlClient.connect(
            path: path, client: "org.example.operator")
        defer { operatorClient.close() }
        let pending = try await HydrangeadControlClient.connect(
            path: path, client: "org.example.pending")
        defer { pending.close() }
        let script = try await HydrangeadControlClient.connect(path: path, client: "hydrangead control")
        defer { script.close() }
        #expect(operatorClient.welcome.client?.state == .approved)
        #expect(pending.welcome.client?.state == .pending)

        // Pair the daemon to the Mac as a guest holding mesh.view, through the control socket.
        let window = try await macNode.openPairingWindow()
        let join = Task {
            try await operatorClient.send(
                .pairingJoin(ControlPairingJoin(code: window.qrString, requestedGrants: [.meshView])))
        }
        let asked = await nodeTestEventually(timeout: .seconds(20)) {
            await mac.control.requests().count > 0
        }
        guard asked else {
            let early = await Self.within(1) { try await join.value }
            Issue.record("the Mac saw no pairing request; the join answered \(String(describing: early))")
            join.cancel()
            if let node = daemon.startedNode {
                let server = await node.diagnostics.serverSnapshot()
                let lines = await node.diagnostics.logSnapshot().suffix(20).map(\.message)
                Issue.record("daemon node: \(server) log: \(lines)")
            }
            return
        }
        let request = try #require(await mac.control.requests().last)
        #expect(request.kind == .headless)
        await macNode.respondToInboundPairing(
            HydrangeaInboundPairingResponse(
                requestID: request.requestID, approved: true, trust: .guest, guestTerms: terms))
        let joined = try #require(await Self.within(20) { try await join.value })
        guard case .pairingJoined(let peer) = joined else {
            Issue.record("expected pairingJoined, got \(joined.tag)")
            return
        }
        #expect(peer.peer.deviceID == macID)

        // A pending client is refused every mesh verb, whatever the Mac grants the daemon.
        for request in Self.requests(macID) {
            let refused = try await Self.error(pending, request)
            #expect(refused?.code == .clientNotApproved, "\(request.tag)")
        }

        // The Mac's host, projects and sessions arrive in the view (session list, then dashboard).
        let sessionIDs = DaemonViewMacHost.sessionIDs
        let arrived = await nodeTestEventually(timeout: .seconds(30), every: .milliseconds(100)) {
            guard let answer = try? await operatorClient.meshSessions(),
                let host = answer.hosts.first(where: { $0.deviceID == macID })
            else { return false }
            return host.sessions.count == sessionIDs.count && host.projects.count == 2
        }
        #expect(arrived)
        let peers = try await operatorClient.meshPeers()
        let host = try #require(peers.hosts.first { $0.deviceID == macID })
        #expect(host.connected && host.sessionListReceived && host.servesTranscripts)
        #expect(host.kind == .mac)
        #expect(host.grantedScope == .view)
        #expect(peers.truncated == nil)
        let hosts = try await operatorClient.meshPeers(ControlMeshQuery(hosts: [macID]))
        #expect(hosts.hosts.map(\.deviceID) == [macID])
        #expect(try await operatorClient.meshPeers(ControlMeshQuery(hosts: ["nobody"])).hosts.isEmpty)

        // meshSessions pages: a page holds `limit` sessions, truncated, and the token resumes it.
        var seen: [SessionID] = []
        var token: String?
        var pages = 0
        repeat {
            let page = try await operatorClient.meshSessions(ControlMeshQuery(limit: 4, page: token))
            let sessions = page.hosts.flatMap(\.sessions)
            #expect(sessions.count <= 4)
            seen += sessions.map(\.sessionID)
            token = page.nextPage
            if token != nil { #expect(page.truncated == true) }
            pages += 1
        } while token != nil && pages < 10
        #expect(token == nil)
        #expect(Set(seen) == Set(sessionIDs) && seen.count == sessionIDs.count)
        // A project narrows by its host-local ID.
        let narrowed = try await operatorClient.meshSessions(ControlMeshQuery(project: "P-B"))
        #expect(narrowed.hosts.flatMap(\.sessions).map(\.sessionID) == [DaemonViewMacHost.otherSession])

        // meshTranscript reads the tail, then parks for the next event and wakes on it.
        let first = DaemonViewMacHost.sessionIDs[0]
        let tail = try await operatorClient.meshTranscript(
            ControlMeshTranscriptRequest(host: macID, sessionID: first, limit: 100))
        #expect(tail.events.map(\.seq) == [1, 2])
        #expect(tail.next == 2 && tail.ended == nil && tail.missed == nil)
        let parked = Task {
            try await operatorClient.meshTranscript(
                ControlMeshTranscriptRequest(
                    host: macID, sessionID: first, after: tail.next, waitSeconds: 20))
        }
        try await Task.sleep(for: .milliseconds(600))
        await mac.host.emit(first, text: "live")
        let live = try #require(await Self.within(20) { try await parked.value })
        #expect(live.events.map(\.seq) == [3])
        #expect(live.next == 3 && live.ended == nil)

        // meshDiff, and the presence cards (none published by this Mac).
        let diff = try await operatorClient.meshDiff(
            ControlMeshDiffRequest(host: macID, sessionID: first, maxBytes: 4_096))
        #expect(diff.host == macID && diff.diff.sessionID == first)
        #expect((try await operatorClient.meshPresence()).cards.isEmpty)
        // A session the host never listed is one answer, and sends nothing.
        let unknown = try await Self.error(
            operatorClient,
            .meshTranscript(
                ControlMeshTranscriptRequest(host: macID, sessionID: SessionID(rawValue: "S-none"))))
        #expect(unknown?.code == .unknownSession)

        // Follows are capped per client (8): the operator holds one already; seven more fit, the
        // ninth is busy, and another client (another holder) still opens one.
        for id in sessionIDs[1..<8] {
            let page = try await operatorClient.meshTranscript(
                ControlMeshTranscriptRequest(host: macID, sessionID: id, waitSeconds: 0.3))
            #expect(page.ended == nil)
        }
        let ninth = sessionIDs[8]
        let busy = try await Self.error(
            operatorClient,
            .meshTranscript(ControlMeshTranscriptRequest(host: macID, sessionID: ninth, waitSeconds: 0.3)))
        #expect(busy?.code == .busy)
        let other = try await script.meshTranscript(
            ControlMeshTranscriptRequest(host: macID, sessionID: ninth, waitSeconds: 0.3))
        #expect(other.ended == nil)

        // Revoking the guest on the Mac: within 5 s the view shows the host disconnected, the
        // parked read ends `disconnected`, and no held-over session is served.
        let ending = Task {
            try await operatorClient.meshTranscript(
                ControlMeshTranscriptRequest(
                    host: macID, sessionID: first, after: live.next, waitSeconds: 30))
        }
        try await Task.sleep(for: .milliseconds(600))
        // The daemon's device identity is its node's, not `hostIdentifier` (the daemon's host id):
        // the Mac's store holds the one headless pin it made.
        let guestID = try #require(await mac.store.all().first { $0.kind == .headless }?.deviceID)
        #expect(await macNode.revokePairedDevice(id: guestID))
        let ended = try #require(await Self.within(5) { try await ending.value })
        #expect(ended.ended == "disconnected")
        let gone = await nodeTestEventually(timeout: .seconds(5), every: .milliseconds(100)) {
            guard let peers = try? await operatorClient.meshPeers(),
                let answer = try? await operatorClient.meshSessions()
            else { return false }
            let host = peers.hosts.first { $0.deviceID == macID }
            return host?.connected != true && answer.hosts.flatMap(\.sessions).isEmpty
        }
        #expect(gone)
        // Later reads of the session no longer reach the host.
        let after = try await Self.error(
            operatorClient,
            .meshTranscript(ControlMeshTranscriptRequest(host: macID, sessionID: first)))
        #expect(after != nil)
    }

    /// One request per verb, naming the Mac.
    private static func requests(_ host: String) -> [ControlRequest] {
        let session = DaemonViewMacHost.sessionIDs[0]
        return [
            .meshPeers, .meshSessions, .meshPresence,
            .meshTranscript(ControlMeshTranscriptRequest(host: host, sessionID: session)),
            .meshDiff(ControlMeshDiffRequest(host: host, sessionID: session)),
        ]
    }
}

// MARK: - A Mac-like node that serves sessions

/// What the serving Mac holds: eleven sessions (ten in project `P-A`, one in `P-B`), each with two
/// events, and a feed the test pushes new events into.
actor DaemonViewMacHost {
    static let sessionIDs: [SessionID] =
        (0..<10).map { SessionID(rawValue: "S-A-\($0)") } + [otherSession]
    static let otherSession = SessionID(rawValue: "S-B-0")
    private static let at = Date(timeIntervalSince1970: 1_700_000_000)

    private var events: [SessionID: [AgentEvent]] = [:]
    let stream: AsyncStream<HydrangeaHostEvent>
    private let continuation: AsyncStream<HydrangeaHostEvent>.Continuation

    init() {
        let (stream, continuation) = AsyncStream<HydrangeaHostEvent>.makeStream()
        self.stream = stream
        self.continuation = continuation
        for id in Self.sessionIDs {
            events[id] = [Self.event(id, seq: 1, text: "hello"), Self.event(id, seq: 2, text: "world")]
        }
    }

    static func event(_ id: SessionID, seq: UInt64, text: String) -> AgentEvent {
        AgentEvent(
            sessionID: id, seq: seq, at: at, backend: .claudeCode, nativeType: nil,
            kind: .assistantText(TextChunk(messageID: "m-\(seq)", text: text, isPartial: false)))
    }

    private func projectID(_ id: SessionID) -> String { id == Self.otherSession ? "P-B" : "P-A" }

    func summary(_ id: SessionID) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: id, projectID: projectID(id), projectName: projectID(id), backend: .claudeCode,
            status: .running, title: id.rawValue, branch: "nucleic/\(id.rawValue)",
            lastSeq: UInt64(events[id]?.count ?? 0), diffStat: nil, updatedAt: Self.at)
    }

    func summaries() -> [WireSessionSummary] { Self.sessionIDs.map { summary($0) } }

    func snapshot(_ id: SessionID) -> SessionSnapshot? {
        guard let held = events[id] else { return nil }
        return SessionSnapshot(
            summary: summary(id), recentEvents: held, pendingApprovals: [],
            cursor: UInt64(held.count))
    }

    func batch(_ id: SessionID, afterSeq: UInt64) -> HydrangeaTranscriptBatch? {
        guard let held = events[id] else { return nil }
        return HydrangeaTranscriptBatch(
            header: nil, revertEpoch: nil, events: held.filter { $0.seq > afterSeq })
    }

    func dashboard() -> DashboardSnapshot {
        DashboardSnapshot(
            counts: .empty, activity: [],
            projects: [
                WireProject(
                    id: ProjectID(rawValue: "P-A"), name: "alpha", defaultBranch: "main",
                    sessionCount: 10, activeCount: 10),
                WireProject(
                    id: ProjectID(rawValue: "P-B"), name: "beta", defaultBranch: "main",
                    sessionCount: 1, activeCount: 1),
            ],
            todos: [])
    }

    func diff(_ id: SessionID) -> WireSessionDiff? {
        guard events[id] != nil else { return nil }
        return WireSessionDiff(
            sessionID: id, stat: DiffStat(filesChanged: 1, added: 1, removed: 0),
            files: [WireFileDiff(path: "a.txt", oldPath: nil, status: "added", added: 1, removed: 0)],
            patch: String(repeating: "+line\n", count: 2_000), truncated: false)
    }

    /// Appends one event to `id`'s transcript and tells every subscriber.
    func emit(_ id: SessionID, text: String) {
        let seq = UInt64(events[id]?.count ?? 0) + 1
        let event = Self.event(id, seq: seq, text: text)
        events[id, default: []].append(event)
        continuation.yield(.events(sessionID: id, events: [event]))
        continuation.yield(.sessionUpdated(summary(id)))
    }
}

/// `NodeTestHostDelegate`'s identity and capabilities with the sessions of ``DaemonViewMacHost``.
struct DaemonViewMacObservation: HydrangeaHostObservationDelegate {
    let base: NodeTestHostDelegate
    let host: DaemonViewMacHost

    func hostSnapshot() async -> HydrangeaHostSnapshot { await base.hostSnapshot() }
    func sessionSummaries() async -> [WireSessionSummary] { await host.summaries() }
    func sessionSnapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? {
        await host.snapshot(id)
    }
    func dashboardSnapshot() async -> DashboardSnapshot { await host.dashboard() }
    func sessionDiff(_ id: SessionID) async -> WireSessionDiff? { await host.diff(id) }
    func transcriptBatch(_ id: SessionID, afterSeq: UInt64) async -> HydrangeaTranscriptBatch? {
        await host.batch(id, afterSeq: afterSeq)
    }
    func hostEvents() async -> AsyncStream<HydrangeaHostEvent> { host.stream }
}

/// One Mac-like node on real loopback TCP with its own identity and in-memory pin store, built as
/// `GuestTrustEndpoint.makeNode()` builds one but serving ``DaemonViewMacHost``'s sessions and
/// advertising `canFetchDiff` and `canSyncTranscripts`.
final class DaemonViewMacFixture: @unchecked Sendable {
    let identity = DeviceIdentity()
    let store = InMemoryPairedDeviceStore()
    let control = NodeTestHostDelegate(advertisedCapabilities: WireCapabilities(
        canModifyToolInput: true, allowAlwaysScopes: [], canFetchDiff: true, canSyncRoster: true,
        canSyncTranscripts: true))
    let host = DaemonViewMacHost()

    var observation: DaemonViewMacObservation {
        DaemonViewMacObservation(base: control, host: host)
    }

    func makeNode() -> HydrangeaNode {
        var dependencies = HydrangeaNodeServerDependencies.live(
            hostObservation: observation, hostControl: control)
        dependencies.identityLoader = HydrangeaNodeIdentityLoader(load: { [identity] in identity })
        dependencies.pairedStoreFactory = HydrangeaPairedStoreFactory(
            makeStore: { [store] _ in store },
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
            hostName: "Serving Mac",
            selfKind: .mac,
            transports: TransportSelection(
                enabled: [.lan], directPathEnabled: false,
                lanListener: LANListenerConfiguration(
                    bindHost: "127.0.0.1", port: 0, advertisedHosts: ["127.0.0.1"])),
            inboundPairingPolicy: .requireApproval,
            durabilityStoreRoot: FileManager.default.temporaryDirectory
                .appendingPathComponent("daemon-view-e2e-durability-\(UUID().uuidString)"),
            profile: .headless)
        let delegates = HydrangeaNode.Delegates(
            hostObservation: observation, hostControl: control,
            durability: NodeTestEmptyDurabilityDataSource(), dispatch: nil)
        return HydrangeaNode(
            uncheckedForTesting: configuration,
            delegates: delegates,
            serverDependencies: dependencies)
    }
}
#endif
