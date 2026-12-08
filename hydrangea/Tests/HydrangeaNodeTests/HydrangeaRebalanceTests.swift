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

    private static func peer(_ id: String) -> PeerClient.PeerPresence {
        PeerClient.PeerPresence(
            deviceID: id,
            label: id,
            connected: true,
            canReceiveSessionTransfer: true,
            canAcknowledgeDispatch: true)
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
