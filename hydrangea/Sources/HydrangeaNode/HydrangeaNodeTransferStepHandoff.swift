import Foundation
import HydrangeaProtocol
import HydrangeaTransfer

// Live moves v1: the step-boundary handoff (hydrangea/docs/HYDRANGEA_PLATFORM_PLAN.md B2).
//
// A move asked for as a step handoff (`TransferRequest.stepHandoff`; every evacuation by default)
// runs through the ordinary 2PC with three additions:
//
// 1. **Lease.** The engine takes the project writer and the session claim, then asks the host for
//    the source lease with `stepHandoff` set. A host whose backend supports step boundaries
//    reports it in `TransferSourceEligibilityFacts`, so `TransferClassifier` leases a mid-turn
//    session instead of rejecting it as `notQuiescent`. The lease detaches the session, so
//    nothing else can drive it from here on.
// 2. **Pause.** The engine's step-handoff hook runs next, with the lease held: the node asks the
//    host to pause the turn at its next durable step (`pauseForHandoff`). The host waits for the
//    agent to park there with its process gone, commits the worktree the pause left, and answers
//    the checkpoint, the approvals still pending, and any backend file the position needs beyond
//    the lease's inventory (a Codex rollout cut to `byteLength`).
// 3. **Offer, payload, activation.** The checkpoint rides on the offer and the extra files ride as
//    opaque backend payloads, so the copy reads the transcripts and branch the pause left. On the
//    destination the node places the extra files where its host says, and once the importer has
//    activated the arrival it hands the checkpoint to the host (`continueAfterHandoff(.arrived)`),
//    which continues the same turn with `resume(at:)`.
//
// Exactly one host runs the turn: the source's agent is gone before the offer is built, and the
// destination continues only after a durable activation from a live commit. A move that fails
// before the source's tombstone restores the session there, and the node then continues the turn
// on the source (`.restored`). An arrival the user activates by hand after its source went quiet
// is never continued (`.heldForUser`): that source may have restored and resumed it already.

/// The host's step-boundary port (platform plan B2). Implemented by the host that owns agent
/// backends; the node never touches a backend itself.
public protocol HydrangeaStepHandoffDelegate: Sendable {
    /// Pause the session's running turn at its next durable step boundary and return once the
    /// agent is parked there with its process gone (`AgentBackend.pauseAtNextStep`). Called with
    /// the source lease held. Answer `.quiescent` when no turn is running or it ended before
    /// reaching a boundary; the host then commits what the turn left, as the lease's quiesce did.
    /// Throw only when the turn is still running, or after continuing it again yourself: the move
    /// then ends before its offer and the session is restored.
    func pauseForHandoff(
        _ request: HydrangeaStepHandoffPauseRequest
    ) async throws -> HydrangeaStepHandoffPause

    /// Continue a paused turn on this host, or tell the user it was not continued.
    func continueAfterHandoff(_ continuation: HydrangeaStepHandoffContinuation) async

    /// Where a step handoff's extra backend payload lands here, or nil to skip it.
    func stepHandoffPayloadDestination(
        _ request: HydrangeaStepHandoffPayloadRequest
    ) async -> URL?
}

public struct HydrangeaStepHandoffPauseRequest: Codable, Sendable, Equatable {
    public let transferID: String
    public let sessionID: SessionID
    /// The lease the engine holds: the host's handle on the session it detached.
    public let leaseID: UUID
    public let destinationDeviceID: String
    public let worktree: URL
    public let branch: String

    public init(
        transferID: String, sessionID: SessionID, leaseID: UUID, destinationDeviceID: String,
        worktree: URL, branch: String
    ) {
        self.transferID = transferID
        self.sessionID = sessionID
        self.leaseID = leaseID
        self.destinationDeviceID = destinationDeviceID
        self.worktree = worktree
        self.branch = branch
    }

    public init(lease: TransferSourceLease, destinationDeviceID: String) {
        self.init(
            transferID: lease.transferID, sessionID: lease.record.sessionID,
            leaseID: lease.leaseID, destinationDeviceID: destinationDeviceID,
            worktree: lease.worktree.worktree, branch: lease.worktree.branch)
    }
}

public enum HydrangeaStepHandoffPause: Codable, Sendable, Equatable {
    /// Parked at a step boundary: the offer carries this.
    case paused(TransferStepHandoff)
    /// Nothing to pause: the move goes ahead as a quiescent one.
    case quiescent

    private enum CodingKeys: String, CodingKey { case kind, handoff }
    private enum Kind: String, Codable { case paused, quiescent }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .paused: self = .paused(try c.decode(TransferStepHandoff.self, forKey: .handoff))
        case .quiescent: self = .quiescent
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .paused(let handoff):
            try c.encode(Kind.paused, forKey: .kind)
            try c.encode(handoff, forKey: .handoff)
        case .quiescent:
            try c.encode(Kind.quiescent, forKey: .kind)
        }
    }
}

public struct HydrangeaStepHandoffContinuation: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// The session arrived here by a live commit: continue the turn.
        case arrived
        /// The move failed before the source's tombstone and the session was restored here:
        /// continue the turn where it paused.
        case restored
        /// The arrival was activated by hand after its source went quiet. Do not continue the
        /// turn; the session waits for the user, who re-prompts.
        case heldForUser
    }

    public let kind: Kind
    public let transferID: String
    public let sessionID: SessionID
    /// The other end of the move: the source for an arrival, the destination for a restore.
    public let peerDeviceID: String
    public let checkpoint: AgentStepCheckpoint
    /// Where this host placed the arrival's native transcript, if it did.
    public let nativeTranscriptPath: String?
    /// Item ID to where each verified backend payload landed here (arrivals only).
    public let payloadLocations: [String: URL]

    public init(
        kind: Kind, transferID: String, sessionID: SessionID, peerDeviceID: String,
        checkpoint: AgentStepCheckpoint, nativeTranscriptPath: String? = nil,
        payloadLocations: [String: URL] = [:]
    ) {
        self.kind = kind
        self.transferID = transferID
        self.sessionID = sessionID
        self.peerDeviceID = peerDeviceID
        self.checkpoint = checkpoint
        self.nativeTranscriptPath = nativeTranscriptPath
        self.payloadLocations = payloadLocations
    }

    /// The continuation for an activated arrival that carried a checkpoint, or nil.
    public init?(activation: TransferDestinationActivation) {
        guard let checkpoint = activation.stepCheckpoint else { return nil }
        let manifest = activation.manifest
        var locations: [String: URL] = [:]
        for payload in manifest.payloads where payload.verified {
            if let url = payload.destinationURL { locations[payload.descriptor.itemID] = url }
        }
        self.init(
            kind: activation.stepCheckpointToResume == nil ? .heldForUser : .arrived,
            transferID: manifest.transferID, sessionID: manifest.record.sessionID,
            peerDeviceID: manifest.sourceDeviceID, checkpoint: checkpoint,
            nativeTranscriptPath: manifest.nativeTranscriptPath, payloadLocations: locations)
    }
}

public struct HydrangeaStepHandoffPayloadRequest: Codable, Sendable, Equatable {
    public let transferID: String
    public let sourceDeviceID: String
    public let record: SessionTransferRecord
    public let project: TransferDestinationProject
    public let worktree: URL
    public let item: TransferBackendPayloadDescriptor

    public init(
        transferID: String, sourceDeviceID: String, record: SessionTransferRecord,
        project: TransferDestinationProject, worktree: URL, item: TransferBackendPayloadDescriptor
    ) {
        self.transferID = transferID
        self.sourceDeviceID = sourceDeviceID
        self.record = record
        self.project = project
        self.worktree = worktree
        self.item = item
    }
}

extension HydrangeaNode.Delegates {
    /// The step-boundary port the node uses: `stepHandoff` when set, else the transfer payload
    /// delegate if it also implements the port. The fallback follows the precedent of
    /// `dispatch as? any HydrangeaSessionDiagnosticsProviding`: one host object usually serves
    /// both, and it spares every construction site a second argument.
    var effectiveStepHandoff: (any HydrangeaStepHandoffDelegate)? {
        stepHandoff ?? (transferPayloads as? any HydrangeaStepHandoffDelegate)
    }
}

extension HydrangeaNode {
    /// `transferSession(_:)`'s body: a step handoff when asked for and the host can pause, else
    /// the plain 2PC.
    func transferSessionWithStepHandoff(_ request: TransferRequest) async throws -> TransferResult {
        try await Self.runStepHandoffMove(request, host: delegates.effectiveStepHandoff) {
            [transferEngine] request, hook in
            try await transferEngine.transfer(request, stepHandoff: hook)
        }
    }

    /// The source side of a step-handoff move around any 2PC (`transfer`), so the drill runner
    /// and the tests can drive it over a fake one. `transfer` must call the hook at most once,
    /// with the source lease held and before the offer, and must have restored the session when
    /// it throws anything but `committedButUnconfirmed`.
    static func runStepHandoffMove(
        _ request: TransferRequest,
        host: (any HydrangeaStepHandoffDelegate)?,
        transfer: @Sendable (TransferRequest, TransferSourceStepHandoffProvider?) async throws
            -> TransferResult
    ) async throws -> TransferResult {
        guard request.stepHandoff, let host else {
            // Nobody here can pause a turn: the move must not ask the host to lease one.
            let plain = request.stepHandoff
                ? TransferRequest(
                    sessionID: request.sessionID, destinationDeviceID: request.destinationDeviceID,
                    evacuation: request.evacuation, stepHandoff: false)
                : request
            return try await transfer(plain, nil)
        }
        let paused = StepHandoffPausedCheckpoint()
        let destination = request.destinationDeviceID
        let hook: TransferSourceStepHandoffProvider = { lease in
            switch try await host.pauseForHandoff(
                HydrangeaStepHandoffPauseRequest(lease: lease, destinationDeviceID: destination))
            {
            case .quiescent:
                return nil
            case .paused(let handoff):
                paused.record(handoff.checkpoint, transferID: lease.transferID)
                return handoff
            }
        }
        do {
            return try await transfer(request, hook)
        } catch SessionTransferError.committedButUnconfirmed {
            // Tombstoned here: the destination owns the turn now, confirmed or not.
            throw SessionTransferError.committedButUnconfirmed
        } catch {
            // Before the tombstone the engine restored the session here; the turn it paused
            // continues where it stopped, here.
            if let taken = paused.taken {
                await host.continueAfterHandoff(HydrangeaStepHandoffContinuation(
                    kind: .restored, transferID: taken.transferID, sessionID: request.sessionID,
                    peerDeviceID: destination, checkpoint: taken.checkpoint))
            }
            throw error
        }
    }
}

/// What the hook paused, read back once the 2PC has ended. Written once from the engine's task.
private final class StepHandoffPausedCheckpoint: @unchecked Sendable {
    private let lock = NSLock()
    private var value: (checkpoint: AgentStepCheckpoint, transferID: String)?

    func record(_ checkpoint: AgentStepCheckpoint, transferID: String) {
        lock.withLock { value = (checkpoint, transferID) }
    }

    var taken: (checkpoint: AgentStepCheckpoint, transferID: String)? { lock.withLock { value } }
}

/// The node's wrapper around the host's transfer payload delegate for step handoffs (B2). It
/// forwards everything, places a step handoff's extra backend payloads where the step-handoff
/// host says (the host's own payload policy never sees them), and once an arrival is activated
/// hands its checkpoint to the host.
struct HydrangeaNodeStepHandoffPayloads: HydrangeaTransferPayloadDelegate {
    let inner: any HydrangeaTransferPayloadDelegate
    let host: any HydrangeaStepHandoffDelegate

    /// `inner` unchanged without a step-handoff host; nil stays nil.
    static func wrap(
        _ inner: (any HydrangeaTransferPayloadDelegate)?,
        stepHandoff host: (any HydrangeaStepHandoffDelegate)?
    ) -> (any HydrangeaTransferPayloadDelegate)? {
        guard let inner else { return nil }
        guard let host else { return inner }
        return HydrangeaNodeStepHandoffPayloads(inner: inner, host: host)
    }

    /// The extra payload items only a step-handoff host places.
    static let stepHandoffItemIDs: Set<String> = [
        TransferBackendPayloadSource.codexStepRolloutItemID,
    ]

    func acquireTransferSourceLease(
        _ request: TransferSourceLeaseRequest
    ) async -> TransferSourceLeaseAcquisition {
        await inner.acquireTransferSourceLease(request)
    }

    func releaseTransferSourceLease(_ release: TransferSourceLeaseRelease) async {
        await inner.releaseTransferSourceLease(release)
    }

    func resolveTransferDestinationProject(
        _ request: TransferDestinationProjectRequest
    ) async -> TransferDestinationProjectResolution {
        await inner.resolveTransferDestinationProject(request)
    }

    func resolveTransferPayloadDestinations(
        _ request: TransferPayloadDestinationBatchRequest
    ) async -> TransferPayloadDestinationBatchResult {
        let own = request.items.filter { Self.stepHandoffItemIDs.contains($0.itemID) }
        guard !own.isEmpty else { return await inner.resolveTransferPayloadDestinations(request) }
        let rest = request.items.filter { !Self.stepHandoffItemIDs.contains($0.itemID) }
        var decisions = rest.isEmpty ? [] : await inner.resolveTransferPayloadDestinations(
            TransferPayloadDestinationBatchRequest(
                transferID: request.transferID, sourceDeviceID: request.sourceDeviceID,
                record: request.record, project: request.project, worktree: request.worktree,
                items: rest)).decisions
        for item in own {
            let destination = await host.stepHandoffPayloadDestination(
                HydrangeaStepHandoffPayloadRequest(
                    transferID: request.transferID, sourceDeviceID: request.sourceDeviceID,
                    record: request.record, project: request.project,
                    worktree: request.worktree, item: item))
            decisions.append(destination.map {
                TransferPayloadDestinationDecision(
                    itemID: item.itemID, disposition: .receive, destinationURL: $0)
            } ?? TransferPayloadDestinationDecision(
                itemID: item.itemID, disposition: .skip,
                message: "This host cannot continue the paused turn."))
        }
        return TransferPayloadDestinationBatchResult(decisions: decisions)
    }

    func finalizeRecoveredTransfer(_ recovery: TransferSourceRecoveryFinalize) async {
        await inner.finalizeRecoveredTransfer(recovery)
    }

    func activateTransferredSession(_ activation: TransferDestinationActivation) async {
        await inner.activateTransferredSession(activation)
        if let continuation = HydrangeaStepHandoffContinuation(activation: activation) {
            await host.continueAfterHandoff(continuation)
        }
    }

    func discardTransferredSession(_ discard: TransferDestinationDiscard) async throws {
        try await inner.discardTransferredSession(discard)
    }

    func inboundTransferStranded(_ transfer: TransferRecoverableInboundTransfer) async {
        await inner.inboundTransferStranded(transfer)
    }
}
