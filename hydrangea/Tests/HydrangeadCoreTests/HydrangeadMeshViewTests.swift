import Foundation
import HydrangeaProtocol
import HydrangeadControl
import Testing

@testable import HydrangeaNode
@testable import HydrangeadCore

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Strings recorded from a callback, read from the test.
final class MeshTestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ item: String) { lock.withLock { items.append(item) } }
    var values: [String] { lock.withLock { items } }
}

/// A second control endpoint on the daemon's node and view, with its own registry (so a test can
/// read the long-poll count and the running requests, and set the caps), on its own socket.
final class MeshRig: @unchecked Sendable {
    let daemon: HydrangeadDaemon
    let configuration: HydrangeadConfiguration
    let root: String
    let peers: SwitchablePeerCredentials
    let endpoint: HydrangeadControlEndpoint
    let clients: HydrangeadClientRegistry
    let path: String

    init(limits: HydrangeadClientLimits) async throws {
        let peers = SwitchablePeerCredentials(HydrangeadMultiClientTests.me)
        let (daemon, configuration, root) = HydrangeadMultiClientTests.daemon(peers)
        self.peers = peers
        self.daemon = daemon
        self.configuration = configuration
        self.root = root
        try await daemon.start()
        let authorizer = try HydrangeadControlAuthorizer.system(allowedGroups: [String(getegid())])
        let clients = HydrangeadClientRegistry(
            path: nil, daemonUID: authorizer.daemonUID, limits: limits)
        let endpoint = HydrangeadControlEndpoint(daemon: daemon)
        let path = root + "/run/mesh-rig.sock"
        try endpoint.start(
            path: path, authorizer: authorizer, credentials: peers, group: nil, clients: clients)
        self.clients = clients
        self.endpoint = endpoint
        self.path = path
    }

    func connect(as peer: HydrangeadPeerCredentials, name: String) async throws -> HydrangeadControlClient {
        peers.next = peer
        return try await HydrangeadControlClient.connect(path: path, client: name, clientVersion: "test-1")
    }

    /// The daemon's mesh view.
    var view: HydrangeaNodeView { daemon.meshView! }

    func finish() async {
        endpoint.stop()
        // `stop()` drops the view, so a daemon a test already stopped is not stopped twice.
        if daemon.meshView != nil { await daemon.stop() }
        try? FileManager.default.removeItem(atPath: root)
    }
}

/// A flag a test sets from another task.
final class MeshTestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.withLock { flag = true } }
    var isSet: Bool { lock.withLock { flag } }
}

/// Node tenancy T4, part V-D: the `mesh*` control verbs over a real control socket (the harness of
/// `HydrangeadMultiClientTests`): the `mesh.view` right on every verb, the default approved rights
/// (owner decision ae), the long-poll caps, the clamps, and what the view layer's refusals answer.
/// The daemon here has no paired peer, so every view answer is the empty one; the answers over real
/// hosts are `LinuxDaemonMeshViewEndToEndTests`'.
@Suite(.serialized) struct HydrangeadMeshViewTests {
    typealias Harness = HydrangeadMultiClientTests

    static let session = SessionID(rawValue: "S-mesh")

    /// One request per verb and per form, as a client may send it.
    static let requests: [ControlRequest] = [
        .meshPeers,
        .meshPeersQuery(ControlMeshQuery(hosts: ["host-a"])),
        .meshSessions,
        .meshSessionsQuery(ControlMeshQuery(project: "p", limit: 5)),
        .meshTranscript(ControlMeshTranscriptRequest(host: "host-a", sessionID: session)),
        .meshPresence,
        .meshPresenceQuery(ControlMeshQuery(hosts: ["host-a"])),
        .meshDiff(ControlMeshDiffRequest(host: "host-a", sessionID: session)),
    ]

    /// The error code of an `error` reply, or nil for any other reply.
    static func refusal(_ client: HydrangeadControlClient, _ request: ControlRequest) async throws
        -> ControlError?
    {
        if case .error(let error) = try await client.send(request) { return error }
        return nil
    }

    /// Every verb refused with `clientNotApproved`, naming the `mesh.view` right.
    static func expectRefusedEverywhere(_ client: HydrangeadControlClient, _ label: String) async throws {
        for request in requests {
            let error = try await refusal(client, request)
            #expect(error?.code == .clientNotApproved, "\(label): \(request.tag)")
            #expect(error?.message.contains("mesh.view") == true, "\(label): \(request.tag)")
        }
    }

    /// Every verb answered with data or with a view refusal, never `clientNotApproved`.
    static func expectNotRefusedByRights(_ client: HydrangeadControlClient, _ label: String) async throws {
        for request in requests {
            let error = try await refusal(client, request)
            #expect(error?.code != .clientNotApproved, "\(label): \(request.tag)")
        }
    }

    /// The view's cursor once it has settled (the node's start publishes a snapshot or two).
    static func settledCursor(_ client: HydrangeadControlClient) async throws -> ControlMeshCursor {
        var cursor = try await client.meshSessions().cursor
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(150))
            let again = try await client.meshSessions().cursor
            if again == cursor { return cursor }
            cursor = again
        }
        return cursor
    }

    /// `body`'s result, or nil if it has not finished after `seconds`.
    static func bounded<T: Sendable>(
        _ seconds: Double, _ body: @escaping @Sendable () async -> T
    ) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await body() }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// Wakes the view's parked callers (its own wake feed) until `task` finishes or `seconds`
    /// pass: one bump can land before a read has parked, so it is repeated. The result, or nil.
    static func wake<T: Sendable>(
        _ view: HydrangeaNodeView, until task: Task<T, any Error>, within seconds: Double
    ) async -> Result<T, any Error>? {
        let done = MeshTestFlag()
        let observer = Task { () -> Result<T, any Error> in
            let result = await task.result
            done.set()
            return result
        }
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !done.isSet, ContinuousClock.now < deadline {
            view.wake.bump()
            try? await Task.sleep(for: .milliseconds(50))
        }
        return done.isSet ? await observer.value : nil
    }

    // MARK: Rights

    @Test("a pending client is refused every mesh verb, in both forms")
    func pendingRefused() async throws {
        let peers = SwitchablePeerCredentials(Harness.me)
        let (daemon, configuration, root) = Harness.daemon(peers)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }

        let operatorClient = try await Harness.connect(
            configuration, peers, as: Harness.me, name: "org.example.operator")
        defer { operatorClient.close() }
        let pending = try await Harness.connect(
            configuration, peers, as: Harness.guest, name: "com.example.pending")
        defer { pending.close() }
        #expect(pending.welcome.client?.state == .pending)
        try await Self.expectRefusedEverywhere(pending, "pending")
        // What a pending client could always do is unchanged.
        try await pending.ping()
    }

    @Test("an approved client without mesh.view is refused, and the right applies to its open connection at once")
    func approvedWithoutMeshView() async throws {
        let peers = SwitchablePeerCredentials(Harness.me)
        let (daemon, configuration, root) = Harness.daemon(peers)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }

        let operatorClient = try await Harness.connect(
            configuration, peers, as: Harness.me, name: "org.example.operator")
        defer { operatorClient.close() }
        let program = try await Harness.connect(
            configuration, peers, as: Harness.guest, name: "com.example.program")
        defer { program.close() }
        let id = try #require(program.welcome.client?.clientID)

        _ = try await operatorClient.approveClient(id, rights: [.sessionsOwn, .sessionsAll, .meshDispatch])
        try await Self.expectRefusedEverywhere(program, "approved without mesh.view")

        _ = try await operatorClient.approveClient(id, rights: [.sessionsOwn, .meshView])
        try await Self.expectNotRefusedByRights(program, "approved with mesh.view")
        #expect(try await program.meshPeers().hosts.isEmpty)
        #expect(try await program.meshSessions().hosts.isEmpty)
        #expect(try await program.meshPresence().cards.isEmpty)

        _ = try await operatorClient.approveClient(id, rights: [.sessionsOwn])
        try await Self.expectRefusedEverywhere(program, "mesh.view taken back")
        // A revoked client is not admitted at all.
        _ = try await operatorClient.revokeClient(id)
        await #expect(throws: HydrangeadControlClient.Failure.closed) { try await program.ping() }
    }

    @Test("Q5 (decision ae): a program approved without named rights does not hold mesh.view; the operator and a legacy client do")
    func defaultApprovedRightsOmitMeshView() async throws {
        #expect(!HydrangeadClientRegistry.defaultApprovedRights.contains(.meshView))
        #expect(HydrangeadClientRegistry.defaultApprovedRights == [.sessionsOwn, .meshDispatch])
        #expect(HydrangeadClientRegistry.operatorRights.contains(.meshView))

        let peers = SwitchablePeerCredentials(Harness.me)
        let (daemon, configuration, root) = Harness.daemon(peers)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }

        let operatorClient = try await Harness.connect(
            configuration, peers, as: Harness.me, name: "org.example.operator")
        defer { operatorClient.close() }
        let script = try await Harness.connect(
            configuration, peers, as: Harness.me, name: "hydrangead control")
        defer { script.close() }
        let program = try await Harness.connect(
            configuration, peers, as: Harness.guest, name: "com.example.program")
        defer { program.close() }
        let id = try #require(program.welcome.client?.clientID)

        // No rights named: the default set, which has no mesh.view.
        let approved = try await operatorClient.approveClient(id)
        #expect(approved.rights == [.sessionsOwn, .meshDispatch])
        try await Self.expectRefusedEverywhere(program, "approved by default")

        // The operator holds it through `operator`, and a legacy client of the daemon's uid
        // through the operator rights it is admitted with.
        #expect(operatorClient.welcome.client?.rights.contains(.meshView) == true)
        try await Self.expectNotRefusedByRights(operatorClient, "operator")
        #expect(script.welcome.client?.name == "legacy.hydrangead-control")
        try await Self.expectNotRefusedByRights(script, "legacy")
        let view = try await script.meshPeers()
        #expect(view.hosts.isEmpty)
        #expect(view.truncated == nil)
    }

    // MARK: Long-polls, cursors and clamps

    @Test("parked meshSessions reads count against the per-connection cap: the 17th answers busy, another connection still parks")
    func parkedReadsAreCapped() async throws {
        let rig = try await MeshRig(limits: .standard)
        defer { Task { await rig.finish() } }
        let client = try await rig.connect(as: Harness.me, name: "org.example.reader")
        defer { client.close() }
        let cursor = try await Self.settledCursor(client)

        let cap = HydrangeadClientLimits.standard.maxLongPollsPerConnection
        #expect(cap == 16)
        let parked = (0..<cap).map { _ in
            Task {
                try await client.meshSessions(ControlMeshQuery(after: cursor, waitSeconds: 4))
            }
        }
        // Every read has taken its slot (the count, not a pause, says they have parked).
        let allParked = await HydrangeadDaemonTests.eventually { rig.clients.openLongPolls == cap }
        #expect(allParked)
        let over = try await Self.refusal(
            client, .meshSessionsQuery(ControlMeshQuery(after: cursor, waitSeconds: 4)))
        #expect(over?.code == .busy)
        // A read that does not wait is no long-poll, and neither are peers and presence.
        _ = try await client.meshSessions(ControlMeshQuery(after: cursor))
        _ = try await client.meshPeers(ControlMeshQuery(waitSeconds: 4))
        // A parked transcript read takes a slot too, so it is refused as well.
        let transcript = try await Self.refusal(
            client,
            .meshTranscript(
                ControlMeshTranscriptRequest(host: "host-a", sessionID: Self.session, waitSeconds: 4)))
        #expect(transcript?.code == .busy)
        // The cap is the connection's: the same client on another connection still parks.
        let other = try await rig.connect(as: Harness.me, name: "org.example.reader")
        defer { other.close() }
        let quick = try await other.meshSessions(ControlMeshQuery(after: cursor, waitSeconds: 0.2))
        #expect(quick.hosts.isEmpty)

        // The wait runs out with the view unchanged; every parked read answers the same cursor,
        // and the slots are free again.
        for task in parked {
            let answer = try await task.value
            #expect(answer.cursor.epoch == cursor.epoch)
        }
        let again = try await client.meshSessions(ControlMeshQuery(after: cursor, waitSeconds: 0.2))
        #expect(again.hosts.isEmpty)
    }

    @Test("a cursor from another epoch is answered at once with the current state, never parked")
    func foreignEpochAnswersAtOnce() async throws {
        let peers = SwitchablePeerCredentials(Harness.me)
        let (daemon, configuration, root) = Harness.daemon(peers)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }
        let client = try await Harness.connect(
            configuration, peers, as: Harness.me, name: "org.example.reader")
        defer { client.close() }
        let cursor = try await Self.settledCursor(client)

        let foreign = ControlMeshCursor(
            epoch: cursor.epoch &+ 1, generation: cursor.generation, sequence: cursor.sequence)
        let clock = ContinuousClock()
        let start = clock.now
        let answer = try await client.meshSessions(ControlMeshQuery(after: foreign, waitSeconds: 20))
        // Answered at once, far inside the 20 s it asked to wait, with the current epoch's cursor.
        #expect(clock.now - start < .seconds(5))
        #expect(answer.cursor.epoch == cursor.epoch)
        #expect(answer.cursor.epoch != foreign.epoch)
        // Nothing here asserts a lower bound on a parked read's duration: any snapshot change
        // ends a park early, so such a bound would fail on noise, and what a current cursor does
        // is `parkedReadsAreCapped`'s and `parkedReadOutlivingItsRight`'s (they park, by count).
    }

    @Test("a limit, maxBytes or wait over the cap is clamped; a non-positive or negative one is refused; a reply stays below the frame")
    func requestSizesAreClamped() async throws {
        let peers = SwitchablePeerCredentials(Harness.me)
        let (daemon, configuration, root) = Harness.daemon(peers)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }
        let client = try await Harness.connect(
            configuration, peers, as: Harness.me, name: "org.example.reader")
        defer { client.close() }

        // Absurdly large values are accepted and clamped (the answer is the empty view's).
        _ = try await client.meshSessions(ControlMeshQuery(limit: Int.max, maxBytes: Int.max))
        _ = try await client.meshPeers(ControlMeshQuery(maxBytes: Int.max))
        _ = try await client.meshPresence(ControlMeshQuery(maxBytes: Int.max))
        // Zero, negative and non-finite sizes are refused as invalid requests.
        for query in [
            ControlMeshQuery(limit: 0), ControlMeshQuery(limit: -1), ControlMeshQuery(maxBytes: 0),
            ControlMeshQuery(maxBytes: -1), ControlMeshQuery(waitSeconds: -1),
        ] {
            let error = try await Self.refusal(client, .meshSessionsQuery(query))
            #expect(error?.code == .invalidRequest, "\(query)")
        }
        let bad = try await Self.refusal(
            client,
            .meshTranscript(
                ControlMeshTranscriptRequest(host: "h", sessionID: Self.session, limit: 0)))
        #expect(bad?.code == .invalidRequest)

        // The clamps, directly.
        let limits = HydrangeaNodeViewLimits.standard
        #expect(try HydrangeadControlEndpoint.meshCap(nil, limit: 10, field: "x") == nil)
        #expect(try HydrangeadControlEndpoint.meshCap(5, limit: 10, field: "x") == 5)
        #expect(try HydrangeadControlEndpoint.meshCap(Int.max, limit: 10, field: "x") == 10)
        #expect(try HydrangeadControlEndpoint.meshWait(nil) == nil)
        #expect(try HydrangeadControlEndpoint.meshWait(0) == nil)
        #expect(try HydrangeadControlEndpoint.meshWait(1.5) == .seconds(1.5))
        #expect(try HydrangeadControlEndpoint.meshWait(3_600) == .seconds(60))
        #expect(throws: ControlError.self) { try HydrangeadControlEndpoint.meshWait(-0.5) }
        #expect(throws: ControlError.self) { try HydrangeadControlEndpoint.meshWait(.infinity) }
        #expect(throws: ControlError.self) { try HydrangeadControlEndpoint.meshWait(.nan) }
        // Every byte cap is a quarter of the control frame or less, so a reply of entries at the
        // cap plus its envelope fits one frame.
        #expect(limits.maxPageBytes <= HydrangeadControlAPI.maxFrameSize / 4)
        #expect(HydrangeadControlEndpoint.meshDefaultBytes <= limits.maxPageBytes)
    }

    @Test("the view's stop() wakes a parked read: it answers on its still-open connection, long before its wait")
    func viewStopWakesParkedReads() async throws {
        let rig = try await MeshRig(limits: .standard)
        defer { Task { await rig.finish() } }
        let client = try await rig.connect(as: Harness.me, name: "org.example.reader")
        defer { client.close() }
        let cursor = try await Self.settledCursor(client)

        let parked = Task {
            try await client.meshSessions(ControlMeshQuery(after: cursor, waitSeconds: 30))
        }
        let isParked = await HydrangeadDaemonTests.eventually { rig.clients.openLongPolls == 1 }
        #expect(isParked)
        // Only the view stops: the socket and the connection stay up, so an answer to the parked
        // read can come only from the view having woken it. (Closing the socket would end the
        // client's read with an error and prove nothing about the view.) The slot is taken just
        // before the view parks the read; a stop landing in between is answered at once by the
        // view (it never parks once stopped), so either order ends the read.
        await rig.view.stop()
        let finished = await Self.bounded(5) { await parked.result }
        let result = try #require(finished, "the parked read did not end within 5 s of the view's stop")
        let answer = try result.get()
        #expect(answer.cursor.epoch == cursor.epoch)
        try await client.ping()
        #expect(await HydrangeadDaemonTests.eventually { rig.clients.openLongPolls == 0 })
    }

    @Test("a read parked when the daemon stops ends within 5 s, and the view is gone")
    func daemonStopEndsParkedReads() async throws {
        let rig = try await MeshRig(limits: .standard)
        defer { Task { await rig.finish() } }
        let client = try await rig.connect(as: Harness.me, name: "org.example.reader")
        defer { client.close() }
        let cursor = try await Self.settledCursor(client)

        let parked = Task { try? await client.meshSessions(ControlMeshQuery(after: cursor, waitSeconds: 30)) }
        let isParked = await HydrangeadDaemonTests.eventually { rig.clients.openLongPolls == 1 }
        #expect(isParked)
        await rig.daemon.stop()
        let finished = await Self.bounded(5) { _ = await parked.value; return true }
        #expect(finished == true)
        #expect(rig.daemon.meshView == nil)
    }

    @Test("meshDiff and meshTranscript hold a long-poll slot, as a parked read does; a meshSessions wait without a cursor holds none")
    func slotsFollowWhatCanPark() async throws {
        let rig = try await MeshRig(limits: HydrangeadClientLimits(maxLongPollsPerConnection: 1))
        defer { Task { await rig.finish() } }
        let client = try await rig.connect(as: Harness.me, name: "org.example.reader")
        defer { client.close() }
        let cursor = try await Self.settledCursor(client)

        // The connection's one slot is taken by a read parked on the current cursor.
        let parked = Task { try await client.meshSessions(ControlMeshQuery(after: cursor, waitSeconds: 30)) }
        let isParked = await HydrangeadDaemonTests.eventually { rig.clients.openLongPolls == 1 }
        #expect(isParked)

        // A diff would take a slot too (the host may take 15 s, and a Mac runs a diff), so it is refused.
        let diff = try await Self.refusal(
            client, .meshDiff(ControlMeshDiffRequest(host: "host-a", sessionID: Self.session)))
        #expect(diff?.code == .busy)
        // So would a transcript read, which may park for a new follow's first snapshot even with no wait.
        let transcript = try await Self.refusal(
            client, .meshTranscript(ControlMeshTranscriptRequest(host: "host-a", sessionID: Self.session)))
        #expect(transcript?.code == .busy)
        // A wait with no cursor never parks in the view, so it holds no slot and is answered at once.
        let answered = await Self.bounded(5) {
            try? await client.meshSessions(ControlMeshQuery(waitSeconds: 30))
        }
        let answer = try #require(answered ?? nil, "a wait without a cursor must be answered at once")
        #expect(answer.cursor.epoch == cursor.epoch)
        #expect(rig.clients.openLongPolls == 1)

        // With the slot free again the same diff is refused by the view (no such host), not by the cap.
        let woken = await Self.wake(rig.view, until: parked, within: 10)
        #expect(woken != nil)
        let freed = await HydrangeadDaemonTests.eventually { rig.clients.openLongPolls == 0 }
        #expect(freed)
        let diffAgain = try await Self.refusal(
            client, .meshDiff(ControlMeshDiffRequest(host: "host-a", sessionID: Self.session)))
        #expect(diffAgain?.code == .unknownSession)
        #expect(rig.clients.openLongPolls == 0, "a diff's slot is released when it answers")
    }

    @Test("a read parked when its right is narrowed by a re-approval is refused when it would return; with the right kept it returns")
    func parkedReadOutlivingItsRight() async throws {
        let rig = try await MeshRig(limits: .standard)
        defer { Task { await rig.finish() } }
        let operatorClient = try await rig.connect(as: Harness.me, name: "org.example.operator")
        defer { operatorClient.close() }
        let program = try await rig.connect(as: Harness.guest, name: "com.example.program")
        defer { program.close() }
        let id = try #require(program.welcome.client?.clientID)
        _ = try await operatorClient.approveClient(id, rights: [.sessionsOwn, .meshView])
        let cursor = try await Self.settledCursor(program)

        // Control: the right is kept, so the woken read answers.
        let kept = Task { try await program.meshSessions(ControlMeshQuery(after: cursor, waitSeconds: 30)) }
        let keptParked = await HydrangeadDaemonTests.eventually { rig.clients.openLongPolls == 1 }
        #expect(keptParked)
        let keptResult = await Self.wake(rig.view, until: kept, within: 10)
        let keptAnswer = try #require(keptResult, "the parked read did not end").get()
        #expect(keptAnswer.cursor.epoch == cursor.epoch)
        let keptFreed = await HydrangeadDaemonTests.eventually { rig.clients.openLongPolls == 0 }
        #expect(keptFreed)

        // The same read, with the right taken back while it is parked: no connection closes, and
        // the answer is refused when it would return.
        let narrowed = Task { try await program.meshSessions(ControlMeshQuery(after: cursor, waitSeconds: 30)) }
        let narrowedParked = await HydrangeadDaemonTests.eventually { rig.clients.openLongPolls == 1 }
        #expect(narrowedParked)
        _ = try await operatorClient.approveClient(id, rights: [.sessionsOwn])
        let result = await Self.wake(rig.view, until: narrowed, within: 10)
        switch try #require(result, "the parked read did not end") {
        case .success: Issue.record("the parked answer was delivered after mesh.view was taken back")
        case .failure(let error):
            let control = error as? ControlError
            #expect(control?.code == .clientNotApproved)
            #expect(control?.message.contains("mesh.view") == true)
        }
        try await program.ping()
    }

    @Test("a client that disconnects with reads parked frees its slots and ends the reads; its view holder is released with its last connection")
    func disconnectEndsParkedReadsAndReleasesTheHolder() async throws {
        let rig = try await MeshRig(limits: .standard)
        defer { Task { await rig.finish() } }
        let released = MeshTestRecorder()
        rig.endpoint.holderReleased = { released.add($0.id) }
        let first = try await rig.connect(as: Harness.me, name: "org.example.reader")
        let second = try await rig.connect(as: Harness.me, name: "org.example.reader")
        defer { second.close() }
        let id = try #require(first.welcome.client?.clientID)
        let cursor = try await Self.settledCursor(first)

        let parked = (0..<3).map { _ in
            Task { try? await first.meshSessions(ControlMeshQuery(after: cursor, waitSeconds: 30)) }
        }
        let allParked = await HydrangeadDaemonTests.eventually {
            rig.clients.openLongPolls == 3 && rig.endpoint.runningRequests == 3
        }
        #expect(allParked)

        // The first connection leaves: its reads are uncounted at once and its tasks end (the
        // view's waits honour cancellation, so none stays parked for its 30 s), though the client
        // has another connection, so its holder is not released.
        first.close()
        let slotsFreed = await HydrangeadDaemonTests.eventually { rig.clients.openLongPolls == 0 }
        #expect(slotsFreed)
        let tasksEnded = await HydrangeadDaemonTests.eventually { rig.endpoint.runningRequests == 0 }
        #expect(tasksEnded, "cancelled requests must end, not stay parked for their wait")
        for task in parked { _ = await Self.bounded(5) { await task.value } }
        let oneLeft = await HydrangeadDaemonTests.eventually {
            rig.clients.list().first { $0.clientID == id }?.connections == 1
        }
        #expect(oneLeft)
        #expect(released.values.isEmpty, "the client still has a connection")

        // The last connection leaves: the holder is released, once.
        second.close()
        let releasedHolder = await HydrangeadDaemonTests.eventually { released.values.count >= 1 }
        #expect(releasedHolder)
        let none = await HydrangeadDaemonTests.eventually {
            rig.clients.list().first { $0.clientID == id }?.connections == 0
        }
        #expect(none)
        #expect(released.values == ["control/\(id)"])
    }

    @Test("every legacy client shares one view holder; a named client keeps its own; the shared one is released with the last legacy connection")
    func legacyClientsShareOneHolder() async throws {
        let rig = try await MeshRig(limits: .standard)
        defer { Task { await rig.finish() } }
        let released = MeshTestRecorder()
        rig.endpoint.holderReleased = { released.add($0.id) }
        let named = try await rig.connect(as: Harness.me, name: "org.example.operator")
        // Two names that do not conform: two legacy clients, each approved for the daemon's own user.
        let one = try await rig.connect(as: Harness.me, name: "tool one")
        let two = try await rig.connect(as: Harness.me, name: "tool two")
        let oneID = try #require(one.welcome.client?.clientID)
        let twoID = try #require(two.welcome.client?.clientID)
        let namedID = try #require(named.welcome.client?.clientID)
        #expect(oneID != twoID)

        let oneContext = try #require(rig.clients.context(of: oneID))
        let twoContext = try #require(rig.clients.context(of: twoID))
        let namedContext = try #require(rig.clients.context(of: namedID))
        #expect(oneContext.legacy && twoContext.legacy && !namedContext.legacy)
        #expect(HydrangeadControlEndpoint.meshHolder(oneContext) == HydrangeadControlEndpoint.meshHolder(twoContext))
        #expect(HydrangeadControlEndpoint.meshHolder(oneContext).id == "control/legacy")
        #expect(HydrangeadControlEndpoint.meshHolder(namedContext).id == "control/\(namedID)")
        #expect(
            HydrangeadControlEndpoint.meshHolder(legacy: false, id: "c-a")
                != HydrangeadControlEndpoint.meshHolder(legacy: false, id: "c-b"))

        // Leaving one legacy client releases nothing while the other is connected; leaving the
        // last releases the shared holder. A named client's leaving releases its own.
        one.close()
        let oneGone = await HydrangeadDaemonTests.eventually {
            rig.clients.list().first { $0.clientID == oneID }?.connections == 0
        }
        #expect(oneGone)
        two.close()
        let shared = await HydrangeadDaemonTests.eventually { released.values.contains("control/legacy") }
        #expect(shared)
        named.close()
        let own = await HydrangeadDaemonTests.eventually { released.values.contains("control/\(namedID)") }
        #expect(own)
        #expect(released.values.filter { $0 == "control/legacy" }.count == 1)
    }

    @Test("the reads of a connection are cancelled when it closes, and only its own; any other request runs to completion")
    func connectionRequestsAreCancelledOnClose() async throws {
        let requests = HydrangeadConnectionRequests()
        let a = HydrangeadControlConnection(
            socket: ControlStreamSocket(fd: -1), peer: Harness.me, grant: .sameUser)
        let b = HydrangeadControlConnection(
            socket: ControlStreamSocket(fd: -1), peer: Harness.me, grant: .sameUser)
        let cancelled = MeshTestRecorder()
        let finished = MeshTestRecorder()
        let release = MeshTestFlag()
        for (name, connection) in [("a1", a), ("a2", a), ("b1", b)] {
            requests.run(on: connection, cancelsOnClose: true) {
                // Parks until cancelled, bounded so a failure ends the test instead of hanging it.
                for _ in 0..<500 where !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
                if Task.isCancelled { cancelled.add(name) }
            }
        }
        // A request that changes something: it waits for the test, then finishes, whatever happened
        // to its connection meanwhile.
        requests.run(on: a, cancelsOnClose: false) {
            for _ in 0..<500 where !release.isSet && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(10))
            }
            finished.add(Task.isCancelled ? "kept cancelled" : "kept")
        }
        requests.run(on: b, cancelsOnClose: true) { finished.add("quick") }
        let quickDone = await HydrangeadDaemonTests.eventually { finished.values == ["quick"] && requests.running == 4 }
        #expect(quickDone, "a finished request leaves the table")
        #expect(!requests.isClosed(a))

        requests.connectionClosed(a)
        let aEnded = await HydrangeadDaemonTests.eventually { Set(cancelled.values) == ["a1", "a2"] }
        #expect(aEnded)
        #expect(requests.isClosed(a), "the kept request is told nobody is left to answer")
        #expect(!requests.isClosed(b))
        let twoLeft = await HydrangeadDaemonTests.eventually { requests.running == 2 }
        #expect(twoLeft, "the kept request and b1 still run")
        #expect(!cancelled.values.contains("b1"))
        #expect(!finished.values.contains("kept"))
        release.set()
        let keptDone = await HydrangeadDaemonTests.eventually { finished.values.contains("kept") }
        #expect(keptDone)
        #expect(!finished.values.contains("kept cancelled"))
        let aForgotten = await HydrangeadDaemonTests.eventually { requests.running == 1 }
        #expect(aForgotten)
        #expect(!requests.isClosed(a), "a closed connection is forgotten with its last request")
        requests.connectionClosed(b)
        let bEnded = await HydrangeadDaemonTests.eventually { Set(cancelled.values) == ["a1", "a2", "b1"] }
        #expect(bEnded)
        #expect(await HydrangeadDaemonTests.eventually { requests.running == 0 })
    }

    @Test("only the mesh view reads cancel when their connection closes")
    func onlyMeshReadsCancelOnClose() {
        for request in Self.requests {
            #expect(HydrangeadControlEndpoint.cancelsOnClose(request), "\(request.tag)")
        }
        let kept: [ControlRequest] = [
            .ping, .status, .sessions, .clients,
            .clientApprove(ControlClientApprove(clientID: "c-x")),
            .clientRevoke(ControlClientRevoke(clientID: "c-x")),
        ]
        for request in kept {
            #expect(!HydrangeadControlEndpoint.cancelsOnClose(request), "\(request.tag)")
        }
    }

    @Test("a mutating request whose client disconnects mid-flight still runs to completion")
    func mutatingRequestOutlivesItsConnection() async throws {
        let rig = try await MeshRig(limits: .standard)
        defer { Task { await rig.finish() } }
        let program = try await rig.connect(as: Harness.guest, name: "com.example.program")
        defer { program.close() }
        let programID = try #require(program.welcome.client?.clientID)
        #expect(rig.clients.context(of: programID)?.has(.meshView) == false)
        let operatorClient = try await rig.connect(as: Harness.me, name: "org.example.operator")
        let operatorID = try #require(operatorClient.welcome.client?.clientID)

        // `clientApprove` is held in flight, after the handshake and before it is routed, until the
        // test lets it go; a cancellation that reached it would be recorded and end the hold.
        let entered = MeshTestFlag()
        let release = MeshTestFlag()
        let sawCancel = MeshTestFlag()
        rig.endpoint.requestGate = { request in
            guard case .clientApprove = request else { return }
            entered.set()
            for _ in 0..<2_000 where !release.isSet {
                if Task.isCancelled {
                    sawCancel.set()
                    return
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        let approving = Task {
            try? await operatorClient.approveClient(programID, rights: [.sessionsOwn, .meshView])
        }
        let held = await HydrangeadDaemonTests.eventually { entered.isSet }
        #expect(held)

        // The operator's connection goes, and the registry has uncounted it, while the request waits.
        operatorClient.close()
        let gone = await HydrangeadDaemonTests.eventually {
            rig.clients.list().first { $0.clientID == operatorID }?.connections == 0
        }
        #expect(gone)
        #expect(rig.clients.context(of: programID)?.has(.meshView) == false)
        release.set()

        // The approval lands, nothing cancelled it, and its task leaves the table.
        let approved = await HydrangeadDaemonTests.eventually {
            rig.clients.context(of: programID)?.has(.meshView) == true
        }
        #expect(approved, "a request that changes something must run to completion after its client left")
        #expect(!sawCancel.isSet)
        let ended = await HydrangeadDaemonTests.eventually { rig.endpoint.runningRequests == 0 }
        #expect(ended)
        _ = await Self.bounded(5) { await approving.value }
    }

    // MARK: What the view's refusals answer

    @Test("a session or host the node does not know is refused with a code, never data")
    func unknownHostAndSession() async throws {
        let peers = SwitchablePeerCredentials(Harness.me)
        let (daemon, configuration, root) = Harness.daemon(peers)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }
        let client = try await Harness.connect(
            configuration, peers, as: Harness.me, name: "org.example.reader")
        defer { client.close() }
        #expect(daemon.meshView != nil)

        // The node dials no host, so a named one is not listed: the view layer's `outOfScope`
        // (it cannot tell an unknown host from a session it does not hold), which is
        // `unknownSession`. `nodeUnavailable` would mean a listed host that is not connected,
        // which needs a paired peer (`viewErrorMapping` pins that mapping).
        let transcript = try await Self.refusal(
            client,
            .meshTranscript(ControlMeshTranscriptRequest(host: "nobody", sessionID: Self.session)))
        #expect(transcript?.code == .unknownSession)
        #expect(transcript?.sessionID == Self.session)
        let diff = try await Self.refusal(
            client, .meshDiff(ControlMeshDiffRequest(host: "nobody", sessionID: Self.session)))
        #expect(diff?.code == .unknownSession)
        #expect(diff?.sessionID == Self.session)
        // Naming a host narrows; it never widens.
        let narrowed = try await client.meshSessions(ControlMeshQuery(hosts: ["nobody"]))
        #expect(narrowed.hosts.isEmpty)
        let peersView = try await client.meshPeers(ControlMeshQuery(hosts: ["nobody"]))
        #expect(peersView.hosts.isEmpty)
        let cards = try await client.meshPresence(ControlMeshQuery(hosts: ["nobody"]))
        #expect(cards.cards.isEmpty)
    }

    @Test("the layer's errors map onto control codes without disclosing existence")
    func viewErrorMapping() {
        let session = Self.session
        let notConnected = HydrangeadControlEndpoint.controlError(
            for: HydrangeaNodeViewError.hostNotConnected("host-a"), session: session)
        #expect(notConnected.code == .nodeUnavailable)
        #expect(notConnected.message.contains("host-a"))
        #expect(notConnected.sessionID == session)

        // Out of scope, not listed, unknown and refused by the host are one answer.
        let outOfScope = HydrangeadControlEndpoint.controlError(
            for: HydrangeaNodeViewError.outOfScope, session: session)
        #expect(outOfScope.code == .unknownSession)
        #expect(outOfScope.message == "no such session on that host")
        #expect(outOfScope.sessionID == session)

        let unsupported = HydrangeadControlEndpoint.controlError(
            for: HydrangeaNodeViewError.unsupported("no canSyncTranscripts"))
        #expect(unsupported.code == .failed)
        #expect(unsupported.message.contains("no canSyncTranscripts"))
        #expect(unsupported.message.contains("does not serve"))
        let busy = HydrangeadControlEndpoint.controlError(for: HydrangeaNodeViewError.busy, session: session)
        #expect(busy.code == .busy)
        #expect(busy.sessionID == session)
        // `unsupported` and `timedOut` are both `failed`, told apart by the message alone.
        let timedOut = HydrangeadControlEndpoint.controlError(
            for: HydrangeaNodeViewError.timedOut, session: session)
        #expect(timedOut.code == .failed)
        #expect(timedOut.message.contains("did not answer in time"))
        #expect(!timedOut.message.contains("does not serve"))
        #expect(!unsupported.message.contains("did not answer in time"))
        #expect(timedOut.sessionID == session)
        // Every view error maps to one of exactly these four codes: no code is added.
        let allowed: Set<ControlErrorCode> = [.nodeUnavailable, .unknownSession, .failed, .busy]
        for error in [
            HydrangeaNodeViewError.hostNotConnected("h"), .outOfScope, .unsupported("x"), .busy, .timedOut,
        ] {
            #expect(allowed.contains(HydrangeadControlEndpoint.controlError(for: error).code), "\(error)")
        }
        // Anything else is `failed`; a control error passes through untouched.
        struct Other: Error {}
        #expect(HydrangeadControlEndpoint.controlError(for: Other()).code == .failed)
        let passed = ControlError(code: .invalidRequest, message: "x")
        #expect(HydrangeadControlEndpoint.controlError(for: passed) == passed)
    }

    @Test("the daemon lists the mesh verbs in welcome.verbs and builds and drops the view with the node")
    func daemonWiring() async throws {
        let peers = SwitchablePeerCredentials(Harness.me)
        let (daemon, configuration, root) = Harness.daemon(peers)
        defer { try? FileManager.default.removeItem(atPath: root) }
        #expect(daemon.meshView == nil)
        #expect(throws: ControlError.self) { try daemon.requireMeshView() }
        try await daemon.start()
        let client = try await Harness.connect(
            configuration, peers, as: Harness.me, name: "org.example.reader")
        defer { client.close() }
        for verb in ["meshPeers", "meshSessions", "meshTranscript", "meshPresence", "meshDiff"] {
            #expect(client.welcome.verbs.contains(verb), "\(verb)")
        }
        #expect(!client.welcome.verbs.contains("meshValues"))
        #expect(!client.welcome.verbs.contains("meshProjectSettings"))
        #expect(daemon.meshView != nil)
        #expect(try daemon.requireMeshView() === daemon.meshView)
        await daemon.stop()
        #expect(daemon.meshView == nil)
    }

    @Test("the first use and the first refusal of each verb are logged once per connection")
    func usageIsLoggedOncePerConnectionAndVerb() async throws {
        let usage = HydrangeadMeshViewUsage()
        let a = HydrangeadControlConnection(
            socket: ControlStreamSocket(fd: -1), peer: Harness.me, grant: .sameUser)
        let b = HydrangeadControlConnection(
            socket: ControlStreamSocket(fd: -1), peer: Harness.me, grant: .sameUser)
        #expect(usage.first("uses meshPeers", on: a))
        #expect(!usage.first("uses meshPeers", on: a))
        #expect(usage.first("uses meshSessions", on: a))
        #expect(usage.first("refused meshPeers", on: a))
        #expect(!usage.first("refused meshPeers", on: a))
        // Another connection starts again.
        #expect(usage.first("uses meshPeers", on: b))
        #expect(!usage.first("uses meshPeers", on: b))
        #expect(!usage.first("uses meshPeers", on: a))
    }
}
