import Foundation
import HydrangeaProtocol
import HydrangeaTransfer

@testable import HydrangeaNode

// Shared by the evacuation tests and the drill runner's `.evacuate` step: a node with only what
// evacuation reads, a scripted delegate, and the fake 2PC the drills run moves through.

/// A node with an evacuation delegate, an identity, a clock and a durability root, and nothing
/// started: evacuation plans from the refuges it is handed and moves through the transfer seam.
func makeEvacuationTestNode(
    hostID: String, hostName: String, delegate: any HydrangeaEvacuationDelegate,
    clock: HydrangeaNodeClock, root: URL,
    transferPersistence: (any HydrangeaTransferPersistence)? = nil
) -> HydrangeaNode {
    var delegates = HydrangeaNode.Delegates(
        host: NodeTestHostDelegate(), durability: NodeTestEmptyDurabilityDataSource(),
        dispatch: nil)
    delegates.evacuation = delegate
    var dependencies = HydrangeaNodeServerDependencies.live(
        hostObservation: delegates.hostObservation, hostControl: delegates.hostControl)
    dependencies.clock = clock
    dependencies.ownerDeviceIDProvider = HydrangeaOwnerDeviceIDProvider()
    dependencies.ownerDeviceIDProvider.install(hostID)
    if let transferPersistence { dependencies.transferPersistence = transferPersistence }
    return HydrangeaNode(
        uncheckedForTesting: HydrangeaNode.Configuration(
            hostName: hostName, selfKind: .mac,
            transports: TransportSelection(enabled: [], directPathEnabled: false),
            inboundPairingPolicy: .requireApproval, durabilityStoreRoot: root, profile: .headless),
        delegates: delegates, serverDependencies: dependencies)
}

extension HydrangeaEvacuationCandidate {
    /// A drill or test session of `kind` (R19.4's workload vocabulary) in `project`.
    static func workload(
        _ id: SessionID, kind: HydrangeaDrillScenario.WorkloadSession.Kind,
        project: ProjectDescriptor
    ) -> HydrangeaEvacuationCandidate {
        HydrangeaEvacuationCandidate(
            sessionID: id, projectDescriptor: project, backend: .claudeCode,
            eligibility: TransferSourceEligibilityFacts(
                hasTurnInFlight: kind == .midTurn, nvrsionActive: false, hasWorktree: true,
                hasBranch: true, hasBaseSHA: true, isNested: kind == .nested,
                isParentOfLiveChild: false),
            repoShapeReject: kind == .lfsRepo ? .lfsRepo : nil,
            hasUnshippedWork: kind == .dirty,
            estimatedPayloadBytes: kind == .large ? 4 << 30 : 8 << 20,
            startedLocally: kind == .startedHere,
            postTurnPipelineBusy: kind == .pipelineBusy)
    }
}

/// Hands the node a fixed candidate list. A `postTurnPipelineBusy` candidate reads busy until
/// `pipelineFreeAt` on the given clock, then idle.
final class ScriptedEvacuationDelegate: HydrangeaEvacuationDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let now: @Sendable () -> Date
    private var candidates: [HydrangeaEvacuationCandidate]
    private var pipelineFreeAt: Date
    private var finishedRuns: [HydrangeaEvacuationRun] = []
    private var bridgePort: (any HydrangeaPowerAssertionPort)?

    /// What holds the Mac awake under the R10 bridge. A drill hands in a simulated lease (R19.2).
    var sleepAssertionPort: (any HydrangeaPowerAssertionPort)? {
        get { lock.withLock { bridgePort } }
        set { lock.withLock { bridgePort = newValue } }
    }

    init(
        _ candidates: [HydrangeaEvacuationCandidate] = [], pipelineFreeAt: Date = .distantFuture,
        now: @escaping @Sendable () -> Date
    ) {
        self.candidates = candidates
        self.pipelineFreeAt = pipelineFreeAt
        self.now = now
    }

    func prepare(_ candidates: [HydrangeaEvacuationCandidate], pipelineFreeAt: Date) {
        lock.withLock {
            self.candidates = candidates
            self.pipelineFreeAt = pipelineFreeAt
        }
    }

    var finished: [HydrangeaEvacuationRun] { lock.withLock { finishedRuns } }

    func evacuationCandidates(
        scope: HydrangeaEvacuationScope
    ) async -> [HydrangeaEvacuationCandidate] {
        let instant = now()
        return lock.withLock {
            candidates.filter { scope.contains($0.sessionID) }.map {
                var candidate = $0
                if instant >= pipelineFreeAt { candidate.postTurnPipelineBusy = false }
                return candidate
            }
        }
    }

    func evacuationDidFinish(_ run: HydrangeaEvacuationRun) async {
        lock.withLock { finishedRuns.append(run) }
    }
}

/// What a drill move sees when a `cutAt` fault fires before the source's tombstone: the move
/// stops there and the source keeps the session, as the real engine's rollback leaves it.
struct DrillEvacuationCut: Error, Equatable {
    let step: TransferDiagnostic.Status
}

/// The fake 2PC the drill's evacuations run through (B1 plan §4.3). It walks the real engine's
/// steps in order (`offering`, the refuge's admission, `staging`, `streaming`, `awaitingReady`,
/// `ready`, `tombstoned`, `activated`, `committed`) and consults the drill's fault points at
/// each:
/// - `cutAt(step)` before the tombstone fails the move and the source keeps the session;
/// - `refugeRefuses(reason)` refuses the offer with that reason;
/// - `refugeDeparts` drops the refuge mid-stream: the move fails disconnected and the refuge is
///   gone from then on;
/// - `cutAt(activated)` leaves the session tombstoned at the source and staged, not activated, at
///   the refuge (flagged for manual activation, R14), and `cutAt(committed)` loses only the
///   final acknowledgement; both read as committed-but-unconfirmed.
/// Ownership moves at the commit: the source gives the session up before the refuge claims it,
/// so no instant has two owners.
final class DrillEvacuation2PC: @unchecked Sendable {
    struct Side: Sendable {
        let deviceID: String
        let ownership: DrillOwnershipStore
        let drills: HydrangeaDrillController
    }

    private let lock = NSLock()
    private let source: Side
    private let peers: [String: Side]
    private let snapshot: [MeshDispatchScorer.Candidate]
    private let now: @Sendable () -> Date
    private var departed: Set<String> = []
    private var unactivated: [(SessionID, String)] = []

    init(
        source: Side, peers: [Side], refuges: [MeshDispatchScorer.Candidate],
        now: @escaping @Sendable () -> Date
    ) {
        self.source = source
        self.peers = Dictionary(peers.map { ($0.deviceID, $0) }, uniquingKeysWith: { a, _ in a })
        self.snapshot = refuges
        self.now = now
    }

    /// The refuges as the source sees them, without any that departed during the run.
    func refuges() -> [MeshDispatchScorer.Candidate] {
        let gone = lock.withLock { departed }
        return snapshot.filter { !gone.contains($0.hostID) }
    }

    var departures: Set<String> { lock.withLock { departed } }
    /// Sessions tombstoned at the source but never activated at their refuge.
    var awaitingActivation: [(SessionID, String)] { lock.withLock { unactivated } }

    func transfer(_ request: TransferRequest) async throws -> TransferResult {
        guard let refuge = peers[request.destinationDeviceID],
              !lock.withLock({ departed.contains(refuge.deviceID) })
        else { throw SessionTransferError.disconnected("The refuge is gone.") }
        func cut(_ step: TransferDiagnostic.Status) throws {
            if source.drills.consume(.cutAt(step)) || refuge.drills.consume(.cutAt(step)) {
                throw DrillEvacuationCut(step: step)
            }
        }
        try cut(.offering)
        if case .refugeRefuses(let reason)? = refuge.drills.faultPoint(.refugeRefuses),
           refuge.drills.consume(.refugeRefuses(reason: reason))
        {
            throw SessionTransferError.rejected(
                TransferRejectReason(rawValue: reason), message: "The refuge refused (drill).")
        }
        try cut(.staging)
        try cut(.streaming)
        if refuge.drills.consume(.refugeDeparts) {
            lock.withLock { _ = departed.insert(refuge.deviceID) }
            throw SessionTransferError.disconnected("The refuge departed mid-move (drill).")
        }
        try cut(.awaitingReady)
        try cut(.ready)
        try cut(.tombstoned)

        let at = now()
        guard let current = try await source.ownership.sessionOwnership(id: request.sessionID)
        else { throw SessionTransferError.unavailable("No such session.") }
        let claim = SessionOwnership.claim(by: refuge.deviceID, over: current)
        _ = try await source.ownership.claimSession(id: request.sessionID, claim, at: at)
        if (try? cut(.activated)) == nil {
            lock.withLock { unactivated.append((request.sessionID, refuge.deviceID)) }
            throw SessionTransferError.committedButUnconfirmed
        }
        _ = try await refuge.ownership.claimSession(id: request.sessionID, claim, at: at)
        if (try? cut(.committed)) == nil { throw SessionTransferError.committedButUnconfirmed }
        return .committed(TransferCompletion(
            transferID: "drill-\(request.sessionID.rawValue)", sessionID: request.sessionID,
            destinationDeviceID: refuge.deviceID, tombstonedAt: at))
    }
}

/// Set once by the task that runs an evacuation, read by the loop that keeps drill time moving.
actor EvacuationCompletion {
    private(set) var isFinished = false
    func finish() { isFinished = true }
}
