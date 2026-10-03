import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaTransfer
import HydrangeaContinuity

@testable import HydrangeaNode

private actor StageGTransferProbe {
    enum Outcome { case success, committedButUnconfirmed }

    private let outcome: Outcome
    private var requests: [TransferRequest] = []

    init(_ outcome: Outcome) { self.outcome = outcome }

    func run(_ request: TransferRequest) throws {
        requests.append(request)
        if outcome == .committedButUnconfirmed {
            throw HydrangeaTransfer.SessionTransferError.committedButUnconfirmed
        }
    }

    func snapshot() -> [TransferRequest] { requests }
}

@Suite("HydrangeaNode Stage G scheduling")
struct HydrangeaRebalanceTests {
    @Test("Presence publication is node-debounced and preserves the exact delegate card")
    func nodePublishesExactPresenceCardOnce() async {
        let clock = NodeTestClockProbe()
        let port = NodeTestCastMigrationPort()
        let card = Self.presence(hostID: "self", active: 3, max: nil)
        let delegate = FakeDispatchDelegate(card: card)
        let runtime = NodeTestRuntime(
            timeoutClock: clock,
            castMigrationPort: port,
            dispatchDelegate: delegate)
        let node = runtime.makeNode(enabled: [])
        runtime.ownerDeviceIDProvider.install("self-device")

        await node.schedulePresencePublication()
        await clock.waitUntilSleeping(1)
        await node.schedulePresencePublication()
        await clock.waitUntilCancelled(1)
        await clock.waitUntilSleeping(2)
        await clock.releaseOne(duration: .seconds(2))
        while await port.published().isEmpty { await Task.yield() }

        #expect(await port.published() == [card])
        #expect(card.maxConcurrent == nil)
        #expect(card.backends.isEmpty)
        #expect(await clock.snapshot().cancelled == 1)
    }

    @Test("Durable seed, live ingress, and reset own the candidate join")
    func presenceIngressOwnsScoringState() async {
        let seeded = Self.presence(hostID: "peer-b", active: 4)
        let live = Self.presence(hostID: "peer-b", active: 1)
        let port = NodeTestCastMigrationPort(seededPresence: ["peer-b": seeded])
        let delegate = FakeDispatchDelegate()
        let runtime = NodeTestRuntime(
            castMigrationPort: port,
            dispatchDelegate: delegate)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        runtime.client(generation: 1).emitPresence([Self.peer("peer-b")])
        while await node.diagnostics.clientSnapshot().peerCount != 1 { await Task.yield() }
        #expect(await node.dispatchCandidates().map(\.presence) == [seeded])

        let liveCast = Self.cast(live, hostID: "peer-b", sequence: 1)
        await runtime.client(generation: 1).emitCast(
            .live([liveCast]),
            from: "peer-b")
        #expect(await node.dispatchCandidates().map(\.presence) == [live])
        #expect(await port.ingestCount() == 1)

        // A replayed state cast is scheduler-inert at the node cursor, but the migration event is
        // still forwarded unchanged so the app remains a complete rendering projection.
        #expect(await node.ingestRunnerPresence(.live([liveCast])) == false)
        await runtime.client(generation: 1).emitCast(.live([liveCast]), from: "peer-b")
        #expect(await node.dispatchCandidates().map(\.presence) == [live])
        #expect(await port.ingestCount() == 2)

        await runtime.client(generation: 1).emitCast(
            .catchUp(CastCatchUp(
                originHostID: "peer-b",
                channel: MeshCastChannel.runnerPresence,
                mode: .state,
                batchIndex: 0,
                casts: [],
                complete: true,
                tipSeq: 1,
                reset: true)),
            from: "peer-b")
        #expect(await node.dispatchCandidates().isEmpty)
        #expect(await port.ingestCount() == 3)
        await node.stop()
    }

    @Test("Committed-but-unconfirmed is MOVED and cooldown is stamped before transfer")
    func committedButUnconfirmedIsMovedWithoutImmediateRetry() async {
        let delegate = FakeDispatchDelegate(
            card: Self.presence(hostID: "self", active: 6, projectID: Self.projectID),
            candidates: [Self.rebalanceCandidate(origin: "origin-device")])
        let (node, runtime) = await Self.runningNode(delegate: delegate, peerID: "peer-b")
        let probe = StageGTransferProbe(.committedButUnconfirmed)

        await HydrangeaNode.$rebalanceTransferOperation.withValue({ _, request in
            try await probe.run(request)
        }) {
            await node.sweepRebalance()
            await node.sweepRebalance()
        }

        #expect(await probe.snapshot().map(\.destinationDeviceID) == ["peer-b"])
        let calls = await delegate.recordedRebalanceCalls()
        #expect(calls.count == 1)
        #expect(calls.first?.0 == Self.sessionID)
        #expect(calls.first?.1 == "peer-b")
        #expect(calls.first?.2 == true)

        // The viewer's three rebalance fields at their source. The stamp that suppressed the
        // second sweep is exactly what the diagnostics read reports, the in-flight guard is
        // already released by the time the sweep returns, and the debounce the peer-presence
        // change armed is still the node's to hold.
        let diagnostics = await node.rebalanceDiagnostics()
        #expect(diagnostics.sweepArmed)
        let status = diagnostics.sessions[Self.sessionID]
        #expect(status != nil)
        #expect(status?.isRebalancing == false)
        #expect(status?.lastAttempt != nil)
        #expect((status?.cooldownRemaining ?? 0) > 0)
        #expect((status?.cooldownRemaining ?? .infinity) <= HydrangeaNode.rebalanceCooldown)
        await node.stop()
        _ = runtime
    }

    @Test("Rebalance excludes both the cast owner and original dispatch device")
    func noPingPongExclusions() async {
        let delegate = FakeDispatchDelegate(
            card: Self.presence(hostID: "self", active: 6, projectID: Self.projectID),
            candidates: [Self.rebalanceCandidate(origin: "origin-device")])
        let runtime = NodeTestRuntime(
            dispatchDelegate: delegate)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        let selfID = runtime.ownerDeviceIDProvider.value()!
        runtime.client(generation: 1).emitPresence([
            Self.peer(selfID), Self.peer("origin-device"),
        ])
        while await node.diagnostics.clientSnapshot().peerCount != 2 { await Task.yield() }
        await node.seedRunnerPresence([
            selfID: Self.presence(hostID: selfID, active: 0),
            "origin-device": Self.presence(hostID: "origin-device", active: 0),
        ])
        let probe = StageGTransferProbe(.success)
        await HydrangeaNode.$rebalanceTransferOperation.withValue({ _, request in
            try await probe.run(request)
        }) {
            await node.sweepRebalance()
        }
        #expect(await probe.snapshot().isEmpty)
        #expect(await delegate.recordedRebalanceCalls().isEmpty)
        await node.stop()
    }

    @Test("Rebalance never moves a session back to the device it arrived from")
    func noBounceBackToTheTransferSource() async {
        let delegate = FakeDispatchDelegate(
            card: Self.presence(hostID: "self", active: 6, projectID: Self.projectID),
            candidates: [Self.rebalanceCandidate(
                origin: "origin-device", arrivedFrom: "peer-b",
                arrivedAt: Self.now.addingTimeInterval(-2 * HydrangeaNode.rebalanceArrivalHold))])
        let (node, runtime) = await Self.runningNode(delegate: delegate, peerID: "peer-b")
        let probe = StageGTransferProbe(.success)

        await HydrangeaNode.$rebalanceTransferOperation.withValue({ _, request in
            try await probe.run(request)
        }) {
            await node.sweepRebalance()
        }

        #expect(await probe.snapshot().isEmpty)
        #expect(await delegate.recordedRebalanceCalls().isEmpty)
        await node.stop()
        _ = runtime
    }

    @Test("A session that just arrived by transfer stays where it landed")
    func freshArrivalIsHeldWithoutStampingTheCooldown() async {
        let delegate = FakeDispatchDelegate(
            card: Self.presence(hostID: "self", active: 6, projectID: Self.projectID),
            candidates: [Self.rebalanceCandidate(
                origin: "origin-device", arrivedFrom: "elsewhere",
                arrivedAt: Self.now.addingTimeInterval(-60))])
        let (node, runtime) = await Self.runningNode(delegate: delegate, peerID: "peer-b")
        let probe = StageGTransferProbe(.success)

        await HydrangeaNode.$rebalanceTransferOperation.withValue({ _, request in
            try await probe.run(request)
        }) {
            await node.sweepRebalance()
        }

        #expect(await probe.snapshot().isEmpty)
        // Held, not attempted: no cooldown is stamped, so the hold alone decides when it may move.
        #expect(await node.rebalanceDiagnostics().sessions[Self.sessionID] == nil)
        await node.stop()
        _ = runtime
    }

    @Test("Once the arrival hold lapses, the session rebalances to a third device")
    func lapsedArrivalRebalancesAwayFromItsSource() async {
        let delegate = FakeDispatchDelegate(
            card: Self.presence(hostID: "self", active: 6, projectID: Self.projectID),
            candidates: [Self.rebalanceCandidate(
                origin: "origin-device", arrivedFrom: "elsewhere",
                arrivedAt: Self.now.addingTimeInterval(-HydrangeaNode.rebalanceArrivalHold - 60))])
        let (node, runtime) = await Self.runningNode(delegate: delegate, peerID: "peer-b")
        let probe = StageGTransferProbe(.success)

        await HydrangeaNode.$rebalanceTransferOperation.withValue({ _, request in
            try await probe.run(request)
        }) {
            await node.sweepRebalance()
        }

        #expect(await probe.snapshot().map(\.destinationDeviceID) == ["peer-b"])
        await node.stop()
        _ = runtime
    }

    @Test("A session waiting on a full VM pool moves to a peer with a free slot")
    func environmentDemandMovesTowardAFreeSlot() async {
        // Equal session load, so only the VM pool separates the two hosts.
        let delegate = FakeDispatchDelegate(
            card: Self.presence(
                hostID: "self", active: 1, projectID: Self.projectID,
                profile: Self.vmProfile(inUse: 2, queued: 1)),
            candidates: [Self.rebalanceCandidate(
                origin: "origin-device", demand: [.macVM])])
        let (node, runtime) = await Self.runningNode(
            delegate: delegate, peerID: "peer-b",
            peerPresence: Self.presence(
                hostID: "peer-b", active: 1, profile: Self.vmProfile(inUse: 0)))
        let probe = StageGTransferProbe(.success)

        await HydrangeaNode.$rebalanceTransferOperation.withValue({ _, request in
            try await probe.run(request)
        }) {
            await node.sweepRebalance()
        }

        #expect(await probe.snapshot().map(\.destinationDeviceID) == ["peer-b"])
        await node.stop()
        _ = runtime
    }

    @Test("A session holding VM state never moves just to even out load")
    func heldEnvironmentStateStaysPut() async {
        // Six sessions here against an idle peer would move an ordinary session.
        let delegate = FakeDispatchDelegate(
            card: Self.presence(
                hostID: "self", active: 6, projectID: Self.projectID,
                profile: Self.vmProfile(inUse: 1)),
            candidates: [Self.rebalanceCandidate(
                origin: "origin-device", holdsEnvironmentState: true)])
        let (node, runtime) = await Self.runningNode(
            delegate: delegate, peerID: "peer-b",
            peerPresence: Self.presence(
                hostID: "peer-b", active: 0, profile: Self.vmProfile(inUse: 0)))
        let probe = StageGTransferProbe(.success)

        await HydrangeaNode.$rebalanceTransferOperation.withValue({ _, request in
            try await probe.run(request)
        }) {
            await node.sweepRebalance()
        }

        #expect(await probe.snapshot().isEmpty)
        await node.stop()
        _ = runtime
    }

    @Test("Concurrent rebalance triggers never run two live sweeps")
    func sweepIsSingleFlight() async {
        let gate = NodeTestSuspensionGate()
        let delegate = FakeDispatchDelegate(rebalanceGate: gate)
        let node = NodeTestRuntime(dispatchDelegate: delegate).makeNode(enabled: [])

        let first = Task { await node.sweepRebalance() }
        await gate.waitUntilReached()
        async let second: Void = node.sweepRebalance()
        async let third: Void = node.sweepRebalance()
        _ = await (second, third)
        #expect(await delegate.recordedRebalanceCandidateReads() == 1)
        await gate.release()
        await first.value
        #expect(await delegate.recordedRebalanceCandidateReads() == 1)
    }

    private static let projectID = ProjectID(rawValue: "project-local")
    private static let peerProjectID = ProjectID(rawValue: "project-peer")
    private static let sessionID = SessionID(rawValue: "session-managed")
    /// `NodeTestRuntime`'s fixed clock.
    private static let now = Date(timeIntervalSince1970: 1_704_164_645)

    private static func descriptor(_ id: ProjectID = projectID) -> ProjectDescriptor {
        ProjectDescriptor(
            projectID: id,
            name: "Demo",
            rootCommitSHA: "root-sha",
            normalizedRemote: "example.test/repo",
            defaultBranch: "main")
    }

    private static func presence(
        hostID: String,
        active: Int,
        max: Int? = 8,
        projectID: ProjectID = peerProjectID,
        profile: EnvironmentProfile? = nil
    ) -> RunnerPresence {
        RunnerPresence(
            hostName: hostID,
            kind: .mac,
            canRunAgents: true,
            acceptsMeshDispatch: true,
            activeSessionCount: active,
            maxConcurrent: max,
            backends: [],
            projects: [descriptor(projectID)],
            canCreateProjects: true,
            updatedAt: Date(timeIntervalSince1970: 1_704_164_645),
            environmentProfile: profile)
    }

    /// A two-slot macOS VM pool.
    private static func vmProfile(inUse: Int, queued: Int = 0) -> EnvironmentProfile {
        EnvironmentProfile(classes: [EnvironmentClassCapacity(
            environmentClass: .macVM, nativeArches: ["arm64"], capacity: 2, inUse: inUse,
            queued: queued)])
    }

    private static func peer(_ id: String) -> PeerClient.PeerPresence {
        PeerClient.PeerPresence(
            deviceID: id,
            label: id,
            connected: true,
            canReceiveSessionTransfer: true,
            canAcknowledgeDispatch: true)
    }

    private static func cast(
        _ presence: RunnerPresence,
        hostID: String,
        sequence: UInt64
    ) -> WireCast {
        WireCast(
            originHostID: hostID,
            channel: MeshCastChannel.runnerPresence,
            castSeq: sequence,
            mode: .state,
            key: hostID,
            typeID: RunnerPresence.typeID,
            payload: presence.encodedCastPayload()!,
            sentAt: Date(timeIntervalSince1970: 1_704_164_645))
    }

    private static func rebalanceCandidate(
        origin: String, arrivedFrom: String? = nil, arrivedAt: Date? = nil,
        demand: Set<EnvironmentClass> = [], holdsEnvironmentState: Bool = false
    ) -> HydrangeaRebalanceCandidate {
        HydrangeaRebalanceCandidate(
            sessionID: sessionID,
            title: "Managed",
            projectID: projectID,
            backend: nil,
            originDeviceID: origin,
            arrivedFromDeviceID: arrivedFrom,
            arrivedAt: arrivedAt,
            environmentDemand: demand,
            holdsEnvironmentState: holdsEnvironmentState)
    }

    private static func runningNode(
        delegate: FakeDispatchDelegate,
        peerID: String,
        peerPresence: RunnerPresence? = nil
    ) async -> (HydrangeaNode, NodeTestRuntime) {
        let runtime = NodeTestRuntime(
            dispatchDelegate: delegate)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        runtime.client(generation: 1).emitPresence([peer(peerID)])
        while await node.diagnostics.clientSnapshot().peerCount != 1 { await Task.yield() }
        await node.seedRunnerPresence([
            peerID: peerPresence ?? presence(hostID: peerID, active: 0),
        ])
        return (node, runtime)
    }
}
