import Foundation
import HydrangeaProtocol
import HydrangeaTransfer
@testable import HydrangeaCore
@testable import HydrangeaNode

/// Fake mesh evidence and real reconstruction files. Only the external persistence/shard ports
/// are fake: drills run the production monitor, election, resuscitator and owner fence.
actor DrillResuscitationPorts: HydrangeaTransferPersistence, HydrangeaTransferPayloadDelegate,
    HydrangeaResuscitationActivationPersistence, HydrangeaPathSampleSource,
    HydrangeaResuscitationRedoDelegate {
    let root: URL
    let deviceID: String
    let ownership: DrillOwnershipStore
    var observations: [HydrangeaResuscitationObservation] = []
    private var pathEvidence: [HydrangeaPathEvidence] = []
    var presence: [String: HydrangeaRelayPresenceProbeResult] = [:]
    private(set) var activations: [TransferDestinationActivation] = []

    // B7: the trace the redo decision reads (nil: none here), and what the host did with it. A
    // re-run is the host resuming from the checkpoint (A5 in the app); an ask waits for an answer.
    private var redoTrace: (any HydrangeaRedoTraceSource)?
    private var redoPolicy = HydrangeaRedoPolicy()
    private(set) var redos: [HydrangeaResuscitationRedo] = []
    private(set) var reruns: [(session: SessionID, from: AgentStepCheckpoint)] = []
    private(set) var asks: [(session: SessionID, reasons: [HydrangeaRedoReason])] = []

    func setRedoTrace(_ trace: (any HydrangeaRedoTraceSource)?, policy: HydrangeaRedoPolicy = .init()) {
        redoTrace = trace
        redoPolicy = policy
    }

    func resuscitationRedoEvaluator() async -> HydrangeaRedoEvaluator? {
        redoTrace.map { HydrangeaRedoEvaluator(trace: $0, policy: redoPolicy) }
    }

    func resuscitatedSessionRedo(_ redo: HydrangeaResuscitationRedo) async {
        redos.append(redo)
        switch redo.decision.action {
        case .rerun: reruns.append((redo.sessionID, redo.checkpoint))
        case .ask: asks.append((redo.sessionID, redo.decision.reasons))
        }
    }

    init(root: URL, deviceID: String, ownership: DrillOwnershipStore) {
        self.root = root
        self.deviceID = deviceID
        self.ownership = ownership
    }

    func update(_ observations: [HydrangeaResuscitationObservation],
                presence: [String: HydrangeaRelayPresenceProbeResult]) {
        self.observations = observations
        self.presence = presence
    }
    /// Heartbeat evidence the runner simulated since the monitor last drained.
    func enqueue(_ evidence: [HydrangeaPathEvidence]) { pathEvidence.append(contentsOf: evidence) }
    func drain() -> [HydrangeaPathEvidence] {
        defer { pathEvidence.removeAll() }
        return pathEvidence
    }
    func snapshot() -> [HydrangeaResuscitationObservation] { observations }
    func probe(_ owner: String) -> HydrangeaRelayPresenceProbeResult {
        presence[owner] ?? .unreachable("no room evidence")
    }

    /// The backend session the mirrored header names, and where the transfer destination places
    /// Claude's native file: both nil by default (no native file, fresh context).
    private var mirroredBackendSessionID: String?
    private var nativeDestination: URL?
    func setNative(backendSessionID: String?, destination: URL?) {
        mirroredBackendSessionID = backendSessionID
        nativeDestination = destination
    }

    func mirror(_ id: SessionID) throws -> (url: URL, heldSeq: UInt64)? {
        let file = root.appendingPathComponent("mirrors/\(id.rawValue)/transcript.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let backend = mirroredBackendSessionID.map { ",\"backendSessionID\":\"\($0)\"" } ?? ""
        let header = "{\"version\":1,\"sessionID\":\"\(id.rawValue)\",\"backend\":\"claudeCode\"\(backend),\"worktree\":\"/dead/worktree\",\"createdAt\":\"2026-10-12T00:00:00Z\",\"revertEpoch\":0}\n{\"seq\":1}\n"
        try Data(header.utf8).write(to: file)
        return (file, 1)
    }

    /// `restoreFromLane` and `finishLanePromotion` are B6's `.lane` code source: tried before the
    /// `restoreWorktree` closure, which then stands for the shards alone.
    nonisolated func resuscitator(
        clock: HydrangeaNodeClock,
        onRestore: @escaping @Sendable () async -> Void = {},
        promoteLane: (@Sendable (URL, SessionID, URL) async -> HydrangeaRestoreOutcome?)? = nil,
        restoreFromLane: (@Sendable (HydrangeaLaneRestoreRequest) async -> HydrangeaLaneRestore?)? = nil,
        finishLanePromotion: @escaping @Sendable (SessionID, Bool) async -> Void = { _, _ in },
        stagedLane: (@Sendable (SessionID) async -> URL?)? = nil,
        yieldStagedLane: @escaping @Sendable (URL) async -> Void = { _ in }
    ) -> HydrangeaSessionResuscitator {
        var environment = HydrangeaResuscitationEnvironment(
                confirmOwnerGone: { await self.probe($0) },
                mirroredTranscript: { try? await self.mirror($0) },
                projectUUID: { _ in UUID(uuidString: "11111111-2222-3333-4444-555555555555")! },
                restoreWorktree: { root, _, sessionID, worktree in
                    // The standby's lane first (B5 §3.6), as the app's restore does; shards after.
                    if let promoteLane, let promoted = await promoteLane(root, sessionID, worktree) {
                        await onRestore()
                        return promoted
                    }
                    try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
                    try Data("restored shard contents".utf8).write(to: worktree.appendingPathComponent("dirty.txt"))
                    await onRestore()
                    return .restored(HydrangeaRestore.RestoredSession(
                        branch: "nucleic/drill", branchTipSHA: "tip", baseSHA: "base",
                        worktreePath: worktree.path, indexUnavailable: false))
                },
                restoreFromRemote: { _, _, _ in nil },
                restoreNativeTranscript: { _, _, _ in nil }, now: clock.now)
        environment.restoreFromLane = restoreFromLane
        environment.finishLanePromotion = finishLanePromotion
        environment.stagedLane = stagedLane
        environment.yieldStagedLane = yieldStagedLane
        return HydrangeaSessionResuscitator(
            localDeviceID: deviceID, persistence: self, ownership: ownership, delegate: self,
            environment: environment)
    }

    func activateResuscitation(_ activation: TransferDestinationActivation,
                              expectedOwner: SessionOwnership, claimingOwner: SessionOwnership) async throws -> Bool {
        guard claimingOwner.ownerDeviceID == deviceID,
              await ownership.activate(activation.manifest.record.sessionID,
                                       expected: expectedOwner, claim: claimingOwner) else { return false }
        activations.append(activation)
        return true
    }

    func beginTransfer(_ lock: SessionTransferLock) async throws {}
    func updateTransferState(transferID: String, to state: SessionTransferState, at: Date) async throws {}
    func tombstoneSource(_ request: TransferSourceTombstoneRequest) async throws {}
    func activateDestination(_ activation: TransferDestinationActivation) async throws {
        throw HydrangeaResuscitationError.ownershipChanged // automatic code must use CAS
    }
    func clearTransfer(transferID: String) async throws {}
    func transfer(transferID: String) async throws -> SessionTransferLock? { nil }
    func activeTransfer(sessionID: SessionID) async throws -> SessionTransferLock? { nil }
    func allActiveTransfers() async throws -> [SessionTransferLock] { [] }
    func sourceRecoveryFacts(transferID: String) async throws -> TransferSourceRecoveryFacts? { nil }
    func acquireTransferSourceLease(_ request: TransferSourceLeaseRequest) async -> TransferSourceLeaseAcquisition {
        TransferSourceLeaseAcquisition(eligibility: .rejected)
    }
    func releaseTransferSourceLease(_ release: TransferSourceLeaseRelease) async {}
    func resolveTransferDestinationProject(_ request: TransferDestinationProjectRequest) async -> TransferDestinationProjectResolution {
        .resolved(TransferDestinationProject(
            projectID: request.descriptor.projectID, root: root.appendingPathComponent("repo"),
            defaultBranch: "main", worktreeBase: root.appendingPathComponent("worktrees"),
            transcriptsRoot: root.appendingPathComponent("transcripts")))
    }
    func resolveTransferPayloadDestinations(_ request: TransferPayloadDestinationBatchRequest) async -> TransferPayloadDestinationBatchResult {
        guard let nativeDestination else { return TransferPayloadDestinationBatchResult(decisions: []) }
        return TransferPayloadDestinationBatchResult(decisions: request.items.map {
            TransferPayloadDestinationDecision(
                itemID: $0.itemID, disposition: .receive, destinationURL: nativeDestination)
        })
    }
    func finalizeRecoveredTransfer(_ recovery: TransferSourceRecoveryFinalize) async {}
    func activateTransferredSession(_ activation: TransferDestinationActivation) async {}
    func discardTransferredSession(_ discard: TransferDestinationDiscard) async throws {
        try? FileManager.default.removeItem(at: discard.manifest.worktree.path)
        try? FileManager.default.removeItem(at: discard.manifest.transcriptURL.deletingLastPathComponent())
    }
}
