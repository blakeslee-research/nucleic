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

    // MARK: Long-polls, cursors and clamps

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

    // MARK: What the view's refusals answer

}
