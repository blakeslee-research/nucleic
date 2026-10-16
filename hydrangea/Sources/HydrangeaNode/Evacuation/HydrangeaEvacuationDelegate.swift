import Foundation
import HydrangeaProtocol
import HydrangeaTransfer

/// One session the host could evacuate, reduced to the facts the planner needs (R1, R5). The app's
/// adapter maps its own concepts onto these generic names.
public struct HydrangeaEvacuationCandidate: Sendable, Codable, Equatable {
    public var sessionID: SessionID
    public var projectDescriptor: ProjectDescriptor
    public var backend: BackendID?
    /// The transfer engine's own eligibility facts, reused.
    public var eligibility: TransferSourceEligibilityFacts
    /// The git probe's verdict on the repository's shape, run when the plan is made (R13).
    public var repoShapeReject: TransferRejectReason?
    /// The session has work that exists nowhere else yet. Such sessions move first.
    public var hasUnshippedWork: Bool
    /// Roughly how many bytes the move carries. Smaller moves go first within a class.
    public var estimatedPayloadBytes: Int64
    /// The session started on this host. Unlike rebalance, evacuation moves it anyway (R5).
    public var startedLocally: Bool
    /// The host's post-turn pipeline is still running for the session.
    public var postTurnPipelineBusy: Bool
    /// A follow-up message is being typed.
    public var composerDraftActive: Bool
    /// How much of the session's content each peer already holds.
    public var shardResidencyByHost: [String: MeshDispatchScorer.ShardResidency]

    public init(
        sessionID: SessionID, projectDescriptor: ProjectDescriptor, backend: BackendID?,
        eligibility: TransferSourceEligibilityFacts, repoShapeReject: TransferRejectReason? = nil,
        hasUnshippedWork: Bool = false, estimatedPayloadBytes: Int64 = 0,
        startedLocally: Bool = false, postTurnPipelineBusy: Bool = false,
        composerDraftActive: Bool = false,
        shardResidencyByHost: [String: MeshDispatchScorer.ShardResidency] = [:]
    ) {
        self.sessionID = sessionID
        self.projectDescriptor = projectDescriptor
        self.backend = backend
        self.eligibility = eligibility
        self.repoShapeReject = repoShapeReject
        self.hasUnshippedWork = hasUnshippedWork
        self.estimatedPayloadBytes = estimatedPayloadBytes
        self.startedLocally = startedLocally
        self.postTurnPipelineBusy = postTurnPipelineBusy
        self.composerDraftActive = composerDraftActive
        self.shardResidencyByHost = shardResidencyByHost
    }
}

/// The host's side of evacuation (AGENT_EVACUATION R1). Without one, the node runs no evacuation
/// and every plan is empty.
public protocol HydrangeaEvacuationDelegate: Sendable {
    /// The sessions in `scope` this host owns, with fresh facts.
    func evacuationCandidates(
        scope: HydrangeaEvacuationScope
    ) async -> [HydrangeaEvacuationCandidate]
    /// Called once per run, with the totals, so the host shows one summary (R16).
    func evacuationDidFinish(_ run: HydrangeaEvacuationRun) async
    /// What holds the Mac awake while a run goes on behalf of a closed lid or an announced sleep
    /// (R10). Nil, the default, means the host has no bridge: the run is best effort inside the
    /// OS's sleep window and what is left is stranded by sleep. A running drill never uses it
    /// (R19.2); it takes a simulated lease.
    var sleepAssertionPort: (any HydrangeaPowerAssertionPort)? { get }
}

public extension HydrangeaEvacuationDelegate {
    var sleepAssertionPort: (any HydrangeaPowerAssertionPort)? { nil }
}
