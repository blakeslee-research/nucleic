import Foundation
import HydrangeaProtocol

public enum TransferSourceEligibility: String, Codable, Sendable, Equatable {
    case eligible, rejected, unavailable
}

public struct TransferSourceLeaseRequest: Codable, Sendable, Equatable {
    public let transferID: String
    public let sessionID: SessionID
    public let destinationDeviceID: String
    public let requestedAt: Date
    /// The move is a step-boundary handoff (B2): the host fills
    /// `TransferSourceEligibilityFacts.stepHandoffRequested` from it, so a mid-turn session whose
    /// backend supports step boundaries is leased instead of rejected as not quiescent. Encoded
    /// only when true.
    public let stepHandoff: Bool
    private enum CodingKeys: String, CodingKey {
        case transferID, sessionID, destinationDeviceID, requestedAt, stepHandoff
    }
    public init(
        transferID: String, sessionID: SessionID, destinationDeviceID: String, requestedAt: Date,
        stepHandoff: Bool = false
    ) {
        self.transferID = transferID; self.sessionID = sessionID
        self.destinationDeviceID = destinationDeviceID; self.requestedAt = requestedAt
        self.stepHandoff = stepHandoff
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            transferID: try c.decode(String.self, forKey: .transferID),
            sessionID: try c.decode(SessionID.self, forKey: .sessionID),
            destinationDeviceID: try c.decode(String.self, forKey: .destinationDeviceID),
            requestedAt: try c.decode(Date.self, forKey: .requestedAt),
            stepHandoff: try c.decodeIfPresent(Bool.self, forKey: .stepHandoff) ?? false)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(transferID, forKey: .transferID)
        try c.encode(sessionID, forKey: .sessionID)
        try c.encode(destinationDeviceID, forKey: .destinationDeviceID)
        try c.encode(requestedAt, forKey: .requestedAt)
        if stepHandoff { try c.encode(true, forKey: .stepHandoff) }
    }
}

public struct TransferSourceWorktreeFacts: Codable, Sendable, Equatable {
    public let projectRoot: URL
    public let worktree: URL
    public let branch: String
    public let baseSHA: String
    public let branchTipSHA: String
    public let availableBaseSHAs: [String]
    private enum CodingKeys: String, CodingKey {
        case projectRoot, worktree, branch, baseSHA, branchTipSHA, availableBaseSHAs
    }
    public init(
        projectRoot: URL, worktree: URL, branch: String, baseSHA: String,
        branchTipSHA: String, availableBaseSHAs: [String]
    ) {
        self.projectRoot = projectRoot; self.worktree = worktree; self.branch = branch
        self.baseSHA = baseSHA; self.branchTipSHA = branchTipSHA
        self.availableBaseSHAs = Array(Set(availableBaseSHAs.filter { !$0.isEmpty })).sorted()
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            projectRoot: try c.decode(URL.self, forKey: .projectRoot),
            worktree: try c.decode(URL.self, forKey: .worktree),
            branch: try c.decode(String.self, forKey: .branch),
            baseSHA: try c.decode(String.self, forKey: .baseSHA),
            branchTipSHA: try c.decode(String.self, forKey: .branchTipSHA),
            availableBaseSHAs: try c.decode([String].self, forKey: .availableBaseSHAs))
    }
}

public struct TransferTranscriptSource: Codable, Sendable, Equatable {
    public let sourceURL: URL
    public let headerVersion: Int
    private enum CodingKeys: String, CodingKey { case sourceURL, headerVersion }
    public init(sourceURL: URL, headerVersion: Int) {
        self.sourceURL = sourceURL; self.headerVersion = headerVersion
    }
}

public struct TransferBackendPayloadSource: Codable, Sendable, Equatable {
    public static let claudeNativeTranscriptItemID = "claude-native-transcript"
    /// A step handoff's Codex rollout (B2), cut to the checkpoint's `byteLength`. Its metadata is
    /// the checkpoint's `relativePath` under `CODEX_HOME`; only a step-handoff host places it.
    public static let codexStepRolloutItemID = "codex-step-rollout"
    public let itemID: String
    public let backendID: BackendID
    public let payloadVersion: Int
    public let metadata: Data
    public let restoresBackendSession: Bool
    public let sourceURL: URL
    private enum CodingKeys: String, CodingKey {
        case itemID, backendID, payloadVersion, metadata, restoresBackendSession, sourceURL
    }
    public init(
        itemID: String, backendID: BackendID, payloadVersion: Int, metadata: Data,
        restoresBackendSession: Bool, sourceURL: URL
    ) {
        self.itemID = itemID; self.backendID = backendID; self.payloadVersion = payloadVersion
        self.metadata = metadata; self.restoresBackendSession = restoresBackendSession
        self.sourceURL = sourceURL
    }
}

public struct TransferPayloadInventory: Codable, Sendable, Equatable {
    public let transcript: TransferTranscriptSource
    public let backendPayloads: [TransferBackendPayloadSource]
    private enum CodingKeys: String, CodingKey { case transcript, backendPayloads }
    public init(transcript: TransferTranscriptSource, backendPayloads: [TransferBackendPayloadSource]) {
        self.transcript = transcript
        self.backendPayloads = backendPayloads.sorted { $0.itemID < $1.itemID }
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            transcript: try c.decode(TransferTranscriptSource.self, forKey: .transcript),
            backendPayloads: try c.decode([TransferBackendPayloadSource].self, forKey: .backendPayloads))
    }
}

public enum TransferQuiesceDisposition: String, Codable, Sendable, Equatable {
    case committedWithoutMerge
}

public struct TransferSourceQuiesceProof: Codable, Sendable, Equatable {
    public let leaseID: UUID
    public let sessionID: SessionID
    public let reservedAt: Date
    public let detachedAt: Date
    public let committedAt: Date
    public let committedHeadSHA: String
    public let disposition: TransferQuiesceDisposition
    private enum CodingKeys: String, CodingKey {
        case leaseID, sessionID, reservedAt, detachedAt, committedAt, committedHeadSHA, disposition
    }
    public init(
        leaseID: UUID, sessionID: SessionID, reservedAt: Date, detachedAt: Date,
        committedAt: Date, committedHeadSHA: String, disposition: TransferQuiesceDisposition
    ) {
        self.leaseID = leaseID; self.sessionID = sessionID; self.reservedAt = reservedAt
        self.detachedAt = detachedAt; self.committedAt = committedAt
        self.committedHeadSHA = committedHeadSHA; self.disposition = disposition
    }
}

public struct TransferSourceLease: Codable, Sendable, Equatable {
    public let formatVersion: Int
    public let leaseID: UUID
    public let transferID: String
    public let record: SessionTransferRecord
    public let project: ProjectDescriptor
    public let worktree: TransferSourceWorktreeFacts
    public let payloads: TransferPayloadInventory
    public let stagingRoot: URL
    public let quiesce: TransferSourceQuiesceProof
    private enum CodingKeys: String, CodingKey {
        case formatVersion, leaseID, transferID, record, project, worktree, payloads, stagingRoot, quiesce
    }
    public init(
        formatVersion: Int = 1, leaseID: UUID, transferID: String,
        record: SessionTransferRecord, project: ProjectDescriptor,
        worktree: TransferSourceWorktreeFacts, payloads: TransferPayloadInventory,
        stagingRoot: URL, quiesce: TransferSourceQuiesceProof
    ) {
        self.formatVersion = formatVersion; self.leaseID = leaseID; self.transferID = transferID
        self.record = record; self.project = project; self.worktree = worktree
        self.payloads = payloads; self.stagingRoot = stagingRoot; self.quiesce = quiesce
    }
}

public struct TransferSourceLeaseAcquisition: Codable, Sendable, Equatable {
    public let eligibility: TransferSourceEligibility
    public let rejectionReason: TransferRejectReason?
    public let message: String?
    public let lease: TransferSourceLease?
    private enum CodingKeys: String, CodingKey { case eligibility, rejectionReason, message, lease }
    public init(
        eligibility: TransferSourceEligibility, rejectionReason: TransferRejectReason? = nil,
        message: String? = nil, lease: TransferSourceLease? = nil
    ) {
        if eligibility == .eligible, let lease {
            self.eligibility = .eligible; self.rejectionReason = nil
            self.message = nil; self.lease = lease
        } else {
            self.eligibility = eligibility == .eligible ? .unavailable : eligibility
            self.rejectionReason = rejectionReason; self.message = message; self.lease = nil
        }
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            eligibility: try c.decode(TransferSourceEligibility.self, forKey: .eligibility),
            rejectionReason: try c.decodeIfPresent(TransferRejectReason.self, forKey: .rejectionReason),
            message: try c.decodeIfPresent(String.self, forKey: .message),
            lease: try c.decodeIfPresent(TransferSourceLease.self, forKey: .lease))
    }
}

public struct TransferSourceRestore: Codable, Sendable, Equatable {
    public let failureCode: String
    public let message: String
    private enum CodingKeys: String, CodingKey { case failureCode, message }
    public init(failureCode: String, message: String) {
        self.failureCode = failureCode; self.message = message
    }
}

public struct TransferSourceFinalize: Codable, Sendable, Equatable {
    public let destinationDeviceID: String
    public let tombstonedAt: Date
    public let confirmedAt: Date
    private enum CodingKeys: String, CodingKey { case destinationDeviceID, tombstonedAt, confirmedAt }
    public init(destinationDeviceID: String, tombstonedAt: Date, confirmedAt: Date) {
        self.destinationDeviceID = destinationDeviceID; self.tombstonedAt = tombstonedAt
        self.confirmedAt = confirmedAt
    }
}

public struct TransferSourceCommittedButUnconfirmed: Codable, Sendable, Equatable {
    public let destinationDeviceID: String
    public let tombstonedAt: Date
    public let lastFailure: String
    private enum CodingKeys: String, CodingKey { case destinationDeviceID, tombstonedAt, lastFailure }
    public init(destinationDeviceID: String, tombstonedAt: Date, lastFailure: String) {
        self.destinationDeviceID = destinationDeviceID; self.tombstonedAt = tombstonedAt
        self.lastFailure = lastFailure
    }
}

public enum TransferSourceReleaseOutcome: Codable, Sendable, Equatable {
    case restore(TransferSourceRestore)
    case finalize(TransferSourceFinalize)
    case committedButUnconfirmed(TransferSourceCommittedButUnconfirmed)

    private enum CodingKeys: String, CodingKey { case kind, restore, finalize, committedButUnconfirmed }
    private enum Kind: String, Codable { case restore, finalize, committedButUnconfirmed }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .restore: self = .restore(try c.decode(TransferSourceRestore.self, forKey: .restore))
        case .finalize: self = .finalize(try c.decode(TransferSourceFinalize.self, forKey: .finalize))
        case .committedButUnconfirmed:
            self = .committedButUnconfirmed(try c.decode(
                TransferSourceCommittedButUnconfirmed.self, forKey: .committedButUnconfirmed))
        }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .restore(let value):
            try c.encode(Kind.restore, forKey: .kind); try c.encode(value, forKey: .restore)
        case .finalize(let value):
            try c.encode(Kind.finalize, forKey: .kind); try c.encode(value, forKey: .finalize)
        case .committedButUnconfirmed(let value):
            try c.encode(Kind.committedButUnconfirmed, forKey: .kind)
            try c.encode(value, forKey: .committedButUnconfirmed)
        }
    }
}

public struct TransferSourceLeaseRelease: Codable, Sendable, Equatable {
    public let leaseID: UUID
    public let transferID: String
    public let sessionID: SessionID
    public let outcome: TransferSourceReleaseOutcome
    private enum CodingKeys: String, CodingKey { case leaseID, transferID, sessionID, outcome }
    public init(leaseID: UUID, transferID: String, sessionID: SessionID, outcome: TransferSourceReleaseOutcome) {
        self.leaseID = leaseID; self.transferID = transferID; self.sessionID = sessionID; self.outcome = outcome
    }
}

public struct TransferDestinationProject: Codable, Sendable, Equatable {
    public let projectID: ProjectID
    public let root: URL
    public let defaultBranch: String
    public let worktreeBase: URL
    public let transcriptsRoot: URL
    private enum CodingKeys: String, CodingKey {
        case projectID, root, defaultBranch, worktreeBase, transcriptsRoot
    }
    public init(
        projectID: ProjectID, root: URL, defaultBranch: String,
        worktreeBase: URL, transcriptsRoot: URL
    ) {
        self.projectID = projectID; self.root = root; self.defaultBranch = defaultBranch
        self.worktreeBase = worktreeBase; self.transcriptsRoot = transcriptsRoot
    }
}

public enum TransferDestinationProjectResolution: Codable, Sendable, Equatable {
    case resolved(TransferDestinationProject)
    case projectNotFound

    private enum CodingKeys: String, CodingKey { case kind, project }
    private enum Kind: String, Codable { case resolved, projectNotFound }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .resolved:
            self = .resolved(try c.decode(TransferDestinationProject.self, forKey: .project))
        case .projectNotFound:
            self = .projectNotFound
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .resolved(let project):
            try c.encode(Kind.resolved, forKey: .kind)
            try c.encode(project, forKey: .project)
        case .projectNotFound:
            try c.encode(Kind.projectNotFound, forKey: .kind)
        }
    }
}

public struct TransferDestinationProjectRequest: Codable, Sendable, Equatable {
    public let transferID: String
    public let sourceDeviceID: String
    public let descriptor: ProjectDescriptor
    private enum CodingKeys: String, CodingKey { case transferID, sourceDeviceID, descriptor }
    public init(transferID: String, sourceDeviceID: String, descriptor: ProjectDescriptor) {
        self.transferID = transferID; self.sourceDeviceID = sourceDeviceID; self.descriptor = descriptor
    }
}

public struct TransferPayloadDestinationBatchRequest: Codable, Sendable, Equatable {
    public let transferID: String
    public let sourceDeviceID: String
    public let record: SessionTransferRecord
    public let project: TransferDestinationProject
    public let worktree: URL
    public let items: [TransferBackendPayloadDescriptor]
    private enum CodingKeys: String, CodingKey {
        case transferID, sourceDeviceID, record, project, worktree, items
    }
    public init(
        transferID: String, sourceDeviceID: String, record: SessionTransferRecord,
        project: TransferDestinationProject, worktree: URL,
        items: [TransferBackendPayloadDescriptor]
    ) {
        self.transferID = transferID; self.sourceDeviceID = sourceDeviceID; self.record = record
        self.project = project; self.worktree = worktree
        self.items = items.sorted { $0.itemID < $1.itemID }
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            transferID: try c.decode(String.self, forKey: .transferID),
            sourceDeviceID: try c.decode(String.self, forKey: .sourceDeviceID),
            record: try c.decode(SessionTransferRecord.self, forKey: .record),
            project: try c.decode(TransferDestinationProject.self, forKey: .project),
            worktree: try c.decode(URL.self, forKey: .worktree),
            items: try c.decode([TransferBackendPayloadDescriptor].self, forKey: .items))
    }
}

public enum TransferPayloadDestinationDisposition: String, Codable, Sendable, Equatable {
    case receive, skip
}

public struct TransferPayloadDestinationDecision: Codable, Sendable, Equatable {
    public let itemID: String
    public let disposition: TransferPayloadDestinationDisposition
    public let destinationURL: URL?
    public let message: String?
    private enum CodingKeys: String, CodingKey { case itemID, disposition, destinationURL, message }
    public init(
        itemID: String, disposition: TransferPayloadDestinationDisposition,
        destinationURL: URL? = nil, message: String? = nil
    ) {
        self.itemID = itemID; self.disposition = disposition
        self.destinationURL = destinationURL; self.message = message
    }
}

public struct TransferPayloadDestinationBatchResult: Codable, Sendable, Equatable {
    public let decisions: [TransferPayloadDestinationDecision]
    private enum CodingKeys: String, CodingKey { case decisions }
    public init(decisions: [TransferPayloadDestinationDecision]) {
        let grouped = Dictionary(grouping: decisions, by: \.itemID)
        self.decisions = grouped.keys.sorted().map { itemID in
            let values = grouped[itemID] ?? []
            guard values.count == 1, let value = values.first,
                  value.disposition == .skip || value.destinationURL != nil
            else {
                return TransferPayloadDestinationDecision(
                    itemID: itemID, disposition: .skip,
                    message: "Duplicate or invalid destination decision.")
            }
            return value
        }
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(decisions: try c.decode([TransferPayloadDestinationDecision].self, forKey: .decisions))
    }
}

public struct TransferStagedWorktree: Codable, Sendable, Equatable {
    public let path: URL
    public let branch: String
    public let baseSHA: String
    private enum CodingKeys: String, CodingKey { case path, branch, baseSHA }
    public init(path: URL, branch: String, baseSHA: String) {
        self.path = path; self.branch = branch; self.baseSHA = baseSHA
    }
}

public struct TransferStagedPayload: Codable, Sendable, Equatable {
    public let descriptor: TransferBackendPayloadDescriptor
    public let destinationURL: URL?
    public let disposition: TransferPayloadDestinationDisposition
    public let verified: Bool
    private enum CodingKeys: String, CodingKey { case descriptor, destinationURL, disposition, verified }
    public init(
        descriptor: TransferBackendPayloadDescriptor, destinationURL: URL?,
        disposition: TransferPayloadDestinationDisposition, verified: Bool
    ) {
        self.descriptor = descriptor; self.destinationURL = destinationURL
        self.disposition = disposition; self.verified = verified
    }
}

public struct TransferStagedSessionManifest: Codable, Sendable, Equatable {
    public let manifestVersion: Int
    public let transferID: String
    public let sourceDeviceID: String
    public let record: SessionTransferRecord
    public let project: TransferDestinationProject
    public let worktree: TransferStagedWorktree
    public let transcriptURL: URL
    public let payloads: [TransferStagedPayload]
    public let effectiveBackendSessionID: String?
    public let nativeTranscriptPath: String?
    public let revertEpoch: UInt64
    public let stagedAt: Date
    /// The offer's evacuation context, kept with the staged arrival so activation reports it
    /// after a relaunch too. Encoded only when non-nil; a malformed value drops only this field.
    public let evacuation: HydrangeaEvacuationContext?
    /// The offer's step checkpoint (platform plan B2), kept the same way.
    public let stepCheckpoint: AgentStepCheckpoint?
    private enum CodingKeys: String, CodingKey {
        case manifestVersion, transferID, sourceDeviceID, record, project, worktree, transcriptURL
        case payloads, effectiveBackendSessionID, nativeTranscriptPath, revertEpoch, stagedAt
        case evacuation, stepCheckpoint
    }
    public init(
        manifestVersion: Int = 1, transferID: String, sourceDeviceID: String,
        record: SessionTransferRecord, project: TransferDestinationProject,
        worktree: TransferStagedWorktree, transcriptURL: URL,
        payloads: [TransferStagedPayload], effectiveBackendSessionID: String?,
        nativeTranscriptPath: String?, revertEpoch: UInt64, stagedAt: Date,
        evacuation: HydrangeaEvacuationContext? = nil, stepCheckpoint: AgentStepCheckpoint? = nil
    ) {
        self.manifestVersion = manifestVersion; self.transferID = transferID
        self.sourceDeviceID = sourceDeviceID; self.record = record; self.project = project
        self.worktree = worktree; self.transcriptURL = transcriptURL
        self.payloads = payloads.sorted { $0.descriptor.itemID < $1.descriptor.itemID }
        self.effectiveBackendSessionID = effectiveBackendSessionID
        self.nativeTranscriptPath = nativeTranscriptPath; self.revertEpoch = revertEpoch
        self.stagedAt = stagedAt
        self.evacuation = evacuation; self.stepCheckpoint = stepCheckpoint
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            manifestVersion: try c.decode(Int.self, forKey: .manifestVersion),
            transferID: try c.decode(String.self, forKey: .transferID),
            sourceDeviceID: try c.decode(String.self, forKey: .sourceDeviceID),
            record: try c.decode(SessionTransferRecord.self, forKey: .record),
            project: try c.decode(TransferDestinationProject.self, forKey: .project),
            worktree: try c.decode(TransferStagedWorktree.self, forKey: .worktree),
            transcriptURL: try c.decode(URL.self, forKey: .transcriptURL),
            payloads: try c.decode([TransferStagedPayload].self, forKey: .payloads),
            effectiveBackendSessionID: try c.decodeIfPresent(String.self, forKey: .effectiveBackendSessionID),
            nativeTranscriptPath: try c.decodeIfPresent(String.self, forKey: .nativeTranscriptPath),
            revertEpoch: try c.decode(UInt64.self, forKey: .revertEpoch),
            stagedAt: try c.decode(Date.self, forKey: .stagedAt),
            evacuation: (try? c.decodeIfPresent(
                HydrangeaEvacuationContext.self, forKey: .evacuation)) ?? nil,
            stepCheckpoint: (try? c.decodeIfPresent(
                AgentStepCheckpoint.self, forKey: .stepCheckpoint)) ?? nil)
    }
}

public enum TransferImportedSessionStatus: String, Codable, Sendable, Equatable {
    case idle, awaitingInput
}

/// How an arrival came to be activated (B2). Only a live commit may continue a paused turn: an
/// arrival the user activated by hand after its source went quiet may have a source that restored
/// the session and resumed the turn itself.
public enum TransferActivationOrigin: String, Codable, Sendable, Equatable {
    case commit, recovery
}

public struct TransferDestinationActivation: Codable, Sendable, Equatable {
    public let manifest: TransferStagedSessionManifest
    public let status: TransferImportedSessionStatus
    public let activatedAt: Date
    /// Encoded only when `.recovery`; a missing key decodes as `.commit`.
    public let origin: TransferActivationOrigin
    private enum CodingKeys: String, CodingKey { case manifest, status, activatedAt, origin }
    public init(
        manifest: TransferStagedSessionManifest, status: TransferImportedSessionStatus,
        activatedAt: Date, origin: TransferActivationOrigin = .commit
    ) {
        self.manifest = manifest; self.status = status; self.activatedAt = activatedAt
        self.origin = origin
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            manifest: try c.decode(TransferStagedSessionManifest.self, forKey: .manifest),
            status: try c.decode(TransferImportedSessionStatus.self, forKey: .status),
            activatedAt: try c.decode(Date.self, forKey: .activatedAt),
            origin: ((try? c.decodeIfPresent(
                TransferActivationOrigin.self, forKey: .origin)) ?? nil) ?? .commit)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(manifest, forKey: .manifest)
        try c.encode(status, forKey: .status)
        try c.encode(activatedAt, forKey: .activatedAt)
        if origin != .commit { try c.encode(origin, forKey: .origin) }
    }
    /// The checkpoint the destination should continue from: the step checkpoint of a live
    /// commit, never of a recovered arrival (B2).
    public var stepCheckpointToResume: AgentStepCheckpoint? {
        origin == .commit ? stepCheckpoint : nil
    }
    /// The approvals that were outstanding when the source paused, carried in the checkpoint so
    /// the destination re-registers them instead of asking again (B2).
    public var carriedApprovals: [AgentStepCheckpoint.PendingApproval] {
        stepCheckpoint?.pendingApprovals ?? []
    }
    /// Set when the arrival is part of an evacuation: the app records its reason beside the
    /// arrival's provenance (AGENT_EVACUATION R16).
    public var evacuation: HydrangeaEvacuationContext? { manifest.evacuation }
    /// Where the source's agent run paused, when it moved mid-turn (platform plan B2).
    public var stepCheckpoint: AgentStepCheckpoint? { manifest.stepCheckpoint }
}

public enum TransferDestinationDiscardReason: String, Codable, Sendable, Equatable {
    case sourceCancelled, staleStaging, verificationFailed, userDiscardedRecovery
}

public struct TransferDestinationDiscard: Codable, Sendable, Equatable {
    public let manifest: TransferStagedSessionManifest
    public let reason: TransferDestinationDiscardReason
    public let discardedAt: Date
    private enum CodingKeys: String, CodingKey { case manifest, reason, discardedAt }
    public init(
        manifest: TransferStagedSessionManifest, reason: TransferDestinationDiscardReason,
        discardedAt: Date
    ) {
        self.manifest = manifest; self.reason = reason; self.discardedAt = discardedAt
    }
}

public struct TransferRecoverableInboundTransfer: Codable, Sendable, Equatable {
    public let transferID: String
    public let sessionID: SessionID
    public let title: String
    public let sourceDeviceID: String
    public let projectID: ProjectID
    public let stagedAt: Date
    public let manifest: TransferStagedSessionManifest
    private enum CodingKeys: String, CodingKey {
        case transferID, sessionID, title, sourceDeviceID, projectID, stagedAt, manifest
    }
    public init(manifest: TransferStagedSessionManifest) {
        transferID = manifest.transferID; sessionID = manifest.record.sessionID
        title = manifest.record.title; sourceDeviceID = manifest.sourceDeviceID
        projectID = manifest.project.projectID; stagedAt = manifest.stagedAt; self.manifest = manifest
    }
}

public struct TransferRequest: Codable, Sendable, Equatable {
    public let sessionID: SessionID
    public let destinationDeviceID: String
    /// Additive: set when the move is part of an evacuation; the engine copies it onto the offer.
    /// Encoded only when non-nil; a malformed value is dropped rather than failing the request.
    public let evacuation: HydrangeaEvacuationContext?
    /// Ask for a step-boundary handoff (B2): a mid-turn session whose backend supports step
    /// boundaries is paused at its next durable step once the source lease holds it, and the
    /// destination continues the same turn. A quiescent session moves as before. Defaults to true
    /// for an evacuation (replacing E3's interrupt-and-prompt) and false otherwise; encoded only
    /// when it differs from that default.
    public let stepHandoff: Bool
    private enum CodingKeys: String, CodingKey {
        case sessionID, destinationDeviceID, evacuation, stepHandoff
    }
    public init(
        sessionID: SessionID, destinationDeviceID: String,
        evacuation: HydrangeaEvacuationContext? = nil, stepHandoff: Bool? = nil
    ) {
        self.sessionID = sessionID; self.destinationDeviceID = destinationDeviceID
        self.evacuation = evacuation
        self.stepHandoff = stepHandoff ?? (evacuation != nil)
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try c.decode(SessionID.self, forKey: .sessionID)
        destinationDeviceID = try c.decode(String.self, forKey: .destinationDeviceID)
        evacuation = (try? c.decodeIfPresent(HydrangeaEvacuationContext.self, forKey: .evacuation)) ?? nil
        stepHandoff = ((try? c.decodeIfPresent(Bool.self, forKey: .stepHandoff)) ?? nil)
            ?? (evacuation != nil)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(sessionID, forKey: .sessionID)
        try c.encode(destinationDeviceID, forKey: .destinationDeviceID)
        try c.encodeIfPresent(evacuation, forKey: .evacuation)
        if stepHandoff != (evacuation != nil) { try c.encode(stepHandoff, forKey: .stepHandoff) }
    }
}

/// What the source's step-handoff hook hands the offer (B2): the checkpoint the destination
/// continues from, plus any backend files that position needs beyond the lease's inventory (a
/// Codex rollout cut to the checkpoint's `byteLength`). The extra payloads follow the versioned
/// opaque backend-payload rule: the destination host decides where each lands, or skips it.
public struct TransferStepHandoff: Codable, Sendable, Equatable {
    public let checkpoint: AgentStepCheckpoint
    public let extraPayloads: [TransferBackendPayloadSource]
    private enum CodingKeys: String, CodingKey { case checkpoint, extraPayloads }
    public init(
        checkpoint: AgentStepCheckpoint, extraPayloads: [TransferBackendPayloadSource] = []
    ) {
        self.checkpoint = checkpoint
        self.extraPayloads = extraPayloads.sorted { $0.itemID < $1.itemID }
    }
}

public struct TransferCompletion: Codable, Sendable, Equatable {
    public let transferID: String
    public let sessionID: SessionID
    public let destinationDeviceID: String
    public let tombstonedAt: Date
    private enum CodingKeys: String, CodingKey {
        case transferID, sessionID, destinationDeviceID, tombstonedAt
    }
    public init(
        transferID: String, sessionID: SessionID, destinationDeviceID: String,
        tombstonedAt: Date
    ) {
        self.transferID = transferID; self.sessionID = sessionID
        self.destinationDeviceID = destinationDeviceID; self.tombstonedAt = tombstonedAt
    }
}

public enum TransferResult: Codable, Sendable, Equatable {
    case committed(TransferCompletion)
    case committedButUnconfirmed(TransferCompletion)

    private enum CodingKeys: String, CodingKey { case kind, completion }
    private enum Kind: String, Codable { case committed, committedButUnconfirmed }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let completion = try c.decode(TransferCompletion.self, forKey: .completion)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .committed: self = .committed(completion)
        case .committedButUnconfirmed: self = .committedButUnconfirmed(completion)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .committed(let completion):
            try c.encode(Kind.committed, forKey: .kind)
            try c.encode(completion, forKey: .completion)
        case .committedButUnconfirmed(let completion):
            try c.encode(Kind.committedButUnconfirmed, forKey: .kind)
            try c.encode(completion, forKey: .completion)
        }
    }
}
