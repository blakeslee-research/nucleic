import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// B5 M1 on a real host connection: `laneFollow` and `laneAck` reach the bridge with the peer the
/// connection proved, frames come back through the client's lane sink in send order, and the
/// §4.1 gates hold (relay carries nothing; a session lane needs control scope).
@Suite struct LaneRoutingSyncTests {
    static let subject = LaneSubject.session(sessionID: SessionID(rawValue: "lane-s1"))

    /// A host that serves one scripted lane: each follow is answered with `frameCount` frames,
    /// and every follow, ack and sink result is recorded.
    actor LaneServingBridge: SyncHostBridge {
        nonisolated let hostInfo = HostInfo(hostID: "lane-host", hostName: "Lane Mac")
        nonisolated let capabilities = WireCapabilities(
            canModifyToolInput: false, allowAlwaysScopes: [], canFollowLanes: true)
        nonisolated let modelCatalog = WireModelCatalog.empty
        let frameCount: Int
        private(set) var follows: [(LaneFollowRequest, SyncLanePeer)] = []
        private(set) var acks: [(LaneAck, SyncLanePeer)] = []
        private(set) var sinkResults: [Bool] = []
        private var sink: (@Sendable (LaneFrame) async -> Bool)?

        init(frameCount: Int) { self.frameCount = frameCount }

        func laneFollow(
            _ request: LaneFollowRequest, from peer: SyncLanePeer,
            sink: @escaping @Sendable (LaneFrame) async -> Bool
        ) async {
            follows.append((request, peer))
            self.sink = sink
            for seq in 1...UInt64(frameCount) {
                sinkResults.append(await sink(LaneFrame(
                    subject: request.subject, epoch: 9, frameSeq: seq,
                    opSeqRange: seq...seq)))
            }
        }

        func laneAck(_ ack: LaneAck, from peer: SyncLanePeer) async {
            acks.append((ack, peer))
        }

        /// Pushes one more frame through the last sink, as a lane server does after a capture.
        func push(_ frame: LaneFrame) async -> Bool {
            guard let sink else { return false }
            return await sink(frame)
        }

        func sessionSummaries() async -> [WireSessionSummary] { [] }
        func snapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? { nil }
        func respondToApproval(_ id: ApprovalID, _ decision: Decision, by responder: String) async throws {}
        func resolveOwnedApproval(_ id: ApprovalID, _ decision: Decision, by responder: String) async throws {}
        func sendInput(_ id: SessionID, _ input: AgentInput) async throws {}
        func interrupt(_ id: SessionID, reason: String?) async throws {}
        func cancelQueuedMessage(_ id: SessionID, _ messageID: UUID) async throws {}
        func dashboardSnapshot() async -> DashboardSnapshot { await FakeSyncBridge().dashboardSnapshot() }
        func startChat(_ request: StartChatRequest) async throws {}
        func captureTodo(_ request: CaptureTodoRequest) async throws {}
        func dispatchTodo(_ id: TodoID, in projectID: ProjectID) async throws {}
        func remoteSetTodoStatus(_ id: TodoID, _ status: TodoStatus) async throws {}
        func remoteDeleteTodo(_ id: TodoID) async throws {}
        func renameSession(_ id: SessionID, to title: String) async throws {}
        func setFavorite(_ id: SessionID, _ favorite: Bool) async throws {}
        func setArchived(_ id: SessionID, _ archived: Bool) async throws {}
        func deleteSessionRemote(_ id: SessionID) async throws {}
        func integrate(_ id: SessionID, _ mode: IntegrationMode) async throws {}
        func discard(_ id: SessionID) async throws {}
        func setSessionModel(_ id: SessionID, _ model: String?) async throws {}
        func setSessionEffort(_ id: SessionID, _ effort: String?) async throws {}
        func setSessionAuto(_ id: SessionID, _ auto: Bool) async throws {}
        func setSessionAutoShip(_ id: SessionID, _ value: Bool) async throws {}
        func setSessionShipBranch(_ id: SessionID, _ branch: String?) async throws {}
        func hydrangeaHeads(projectUUID: UUID?) async -> [HydrangeaHead] { [] }
        func hydrangeaManifestBlob(id: String, projectUUID: UUID) async -> Data? { nil }
        func hydrangeaShardBlob(id: String, projectUUID: UUID) async -> Data? { nil }
        func hydrangeaLockWouldBlock(_ request: HydrangeaLockRequest, from deviceID: String) async -> Bool { false }
        func hydrangeaLockAcquire(_ request: HydrangeaLockRequest, from deviceID: String) async
            -> HydrangeaLockDecisionMsg.Outcome { .cancelled }
        func hydrangeaLockRelease(_ request: HydrangeaLockRequest, from deviceID: String) async -> Bool { false }
        func broadcasts() async -> AsyncStream<HostBroadcast> { AsyncStream { _ in } }
        func credentialTombstones() async -> [CredentialTombstone]? { [] }
    }

    /// Frames a client's lane sink received, in order.
    actor FrameBox {
        private(set) var frames: [LaneFrame] = []
        func append(_ frame: LaneFrame) { frames.append(frame) }
        func wait(for count: Int, timeout: Duration = .seconds(5)) async -> [LaneFrame] {
            let deadline = ContinuousClock.now + timeout
            while frames.count < count, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            return frames
        }
    }

    private func connect(
        _ bridge: any SyncHostBridge, transport: SyncTransportHint? = nil,
        scope: DeviceScope = .control
    ) async throws -> (SyncHost, SyncClient, FrameBox) {
        let host = SyncHost(identity: DeviceIdentity(), bridge: bridge)
        let (channel, server) = MemoryChannel.pair(transport: transport)
        try await host.start(listener: OneShotListener(server))
        let pairing = await host.beginPairing()
        let client = SyncClient(
            channel: channel, identity: DeviceIdentity(), hostStaticKey: pairing.hostStaticKey,
            mode: .pair(secret: pairing.pairingSecret), deviceID: "standby-mac",
            deviceLabel: "Standby", scopeClaim: scope,
            clientCaps: WireClientCapabilities(mesh: 1, canReceiveStepEvents: true))
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        let box = FrameBox()
        await client.setLaneFrameSink { frame in await box.append(frame) }
        return (host, client, box)
    }

    @Test func aFollowReachesTheBridgeAndItsFramesArriveInSendOrder() async throws {
        let bridge = LaneServingBridge(frameCount: 50)
        let (host, client, box) = try await connect(bridge)
        await client.send(.laneFollow(LaneFollowRequest(
            subject: Self.subject, role: .standby, ownerGeneration: 3, wantsCheckpoints: true)))
        let frames = await box.wait(for: 50)
        #expect(frames.map(\.frameSeq) == Array(1...50))
        #expect(frames.allSatisfy { $0.subject == Self.subject && $0.epoch == 9 })
        let follows = await bridge.follows
        #expect(follows.count == 1)
        #expect(follows.first?.0.ownerGeneration == 3)
        #expect(follows.first?.1 == SyncLanePeer(deviceID: "standby-mac", grantedScope: .control))
        #expect(await bridge.sinkResults == Array(repeating: true, count: 50))

        // The ack reaches the bridge with the same peer.
        await client.send(.laneAck(LaneAck(
            subject: Self.subject, epoch: 9, frameSeq: 50, appliedOpSeq: 50, missingChunks: ["c"])))
        var acks: [(LaneAck, SyncLanePeer)] = []
        for _ in 0..<500 where acks.isEmpty {
            acks = await bridge.acks
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(acks.first?.0.missingChunks == ["c"])
        #expect(acks.first?.1.deviceID == "standby-mac")

        // Once the connection is gone, the sink says so and the lane server must stop.
        await client.disconnect()
        await host.stop()
        var result = true
        for _ in 0..<500 where result {
            result = await bridge.push(LaneFrame(subject: Self.subject, epoch: 9, frameSeq: 51))
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(result == false)
    }

    @Test func aHostWithoutALaneServerEndsTheFollowNotDesignated() async throws {
        let (host, client, box) = try await connect(FakeSyncBridge())
        await client.send(.laneFollow(LaneFollowRequest(subject: Self.subject, role: .standby)))
        let frames = await box.wait(for: 1)
        #expect(frames.first?.end?.reason == .notDesignated)
        await host.stop()
    }

    @Test func aSessionLaneNeedsControlScopeAndNeverReachesTheBridgeWithout() async throws {
        let bridge = LaneServingBridge(frameCount: 1)
        let (host, client, box) = try await connect(bridge, scope: .approve)
        await client.send(.laneFollow(LaneFollowRequest(subject: Self.subject, role: .standby)))
        let frames = await box.wait(for: 1)
        #expect(frames.first?.end?.reason == .notDesignated)
        #expect(await bridge.follows.isEmpty)
        await host.stop()
    }

    @Test func aRelayConnectionCarriesNoLaneVerbs() async throws {
        let bridge = LaneServingBridge(frameCount: 3)
        let (host, client, box) = try await connect(bridge, transport: .relay)
        await client.send(.laneFollow(LaneFollowRequest(subject: Self.subject, role: .standby)))
        await client.send(.laneAck(LaneAck(subject: Self.subject, epoch: 1, frameSeq: 1, appliedOpSeq: 1)))
        // A ping round trip proves both verbs were handled before we look.
        await client.send(.listPeers)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(await box.frames.isEmpty)
        #expect(await bridge.follows.isEmpty)
        #expect(await bridge.acks.isEmpty)
        await host.stop()
    }
}
