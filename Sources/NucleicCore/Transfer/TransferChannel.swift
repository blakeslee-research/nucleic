import Foundation
import NucleicProtocol

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// SHA-256 hex of some bytes — the transfer manifest's per-item integrity check.
enum TransferHash {
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Stream a file through SHA-256 without loading it whole (transcripts/bundles can be large).
    static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// A reply the source coordinator observes from the destination during a transfer. The
/// production adapter maps `SyncClient.Event` transfer cases (and connection loss) onto these;
/// the loopback test maps the importer's `HostMsg` replies onto them.
public enum TransferReply: Sendable, Equatable {
    case accept(TransferAccept)
    case reject(TransferReject)
    case ready(String)
    case committed(String)
    case chunkAck(TransferChunkAck)
    /// The channel dropped mid-transfer (peer offline / revoked). Carries a human reason.
    case disconnected(String)
}

/// The source's channel to the destination: send transfer verbs (as `ClientMsg`, since the
/// source is a client of the destination) and observe replies. In production this wraps the
/// `SyncClient` `PeerClient` holds for the destination Mac; in tests it's an in-memory loopback
/// to a `SessionTransferImporter`.
public protocol TransferChannel: Sendable {
    func send(_ msg: ClientMsg) async
    func replies() -> AsyncStream<TransferReply>
}


// MARK: - Transfer DTO contract

public enum TransferSourceEligibility: String, Codable, Sendable, Equatable {
    case eligible, rejected, unavailable
}

public struct TransferSourceLeaseRequest: Codable, Sendable, Equatable {
    public let transferID: String
    public let sessionID: SessionID
    public let destinationDeviceID: String
    public let requestedAt: Date
    private enum CodingKeys: String, CodingKey {
        case transferID, sessionID, destinationDeviceID, requestedAt
    }
    public init(transferID: String, sessionID: SessionID, destinationDeviceID: String, requestedAt: Date) {
        self.transferID = transferID; self.sessionID = sessionID
        self.destinationDeviceID = destinationDeviceID; self.requestedAt = requestedAt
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
    private enum CodingKeys: String, CodingKey {
        case manifestVersion, transferID, sourceDeviceID, record, project, worktree, transcriptURL
        case payloads, effectiveBackendSessionID, nativeTranscriptPath, revertEpoch, stagedAt
    }
    public init(
        manifestVersion: Int = 1, transferID: String, sourceDeviceID: String,
        record: SessionTransferRecord, project: TransferDestinationProject,
        worktree: TransferStagedWorktree, transcriptURL: URL,
        payloads: [TransferStagedPayload], effectiveBackendSessionID: String?,
        nativeTranscriptPath: String?, revertEpoch: UInt64, stagedAt: Date
    ) {
        self.manifestVersion = manifestVersion; self.transferID = transferID
        self.sourceDeviceID = sourceDeviceID; self.record = record; self.project = project
        self.worktree = worktree; self.transcriptURL = transcriptURL
        self.payloads = payloads.sorted { $0.descriptor.itemID < $1.descriptor.itemID }
        self.effectiveBackendSessionID = effectiveBackendSessionID
        self.nativeTranscriptPath = nativeTranscriptPath; self.revertEpoch = revertEpoch
        self.stagedAt = stagedAt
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
            stagedAt: try c.decode(Date.self, forKey: .stagedAt))
    }
}

public enum TransferImportedSessionStatus: String, Codable, Sendable, Equatable {
    case idle, awaitingInput
}

public struct TransferDestinationActivation: Codable, Sendable, Equatable {
    public let manifest: TransferStagedSessionManifest
    public let status: TransferImportedSessionStatus
    public let activatedAt: Date
    private enum CodingKeys: String, CodingKey { case manifest, status, activatedAt }
    public init(
        manifest: TransferStagedSessionManifest, status: TransferImportedSessionStatus,
        activatedAt: Date
    ) {
        self.manifest = manifest; self.status = status; self.activatedAt = activatedAt
    }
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

public protocol HydrangeaTransferPayloadDelegate: Sendable {
    func acquireTransferSourceLease(
        _ request: TransferSourceLeaseRequest
    ) async -> TransferSourceLeaseAcquisition
    func releaseTransferSourceLease(_ release: TransferSourceLeaseRelease) async
    func resolveTransferDestinationProject(
        _ request: TransferDestinationProjectRequest
    ) async -> TransferDestinationProjectResolution
    func resolveTransferPayloadDestinations(
        _ request: TransferPayloadDestinationBatchRequest
    ) async -> TransferPayloadDestinationBatchResult
    func activateTransferredSession(_ activation: TransferDestinationActivation) async
    func discardTransferredSession(_ discard: TransferDestinationDiscard) async throws
}

protocol HydrangeaTransferMirrorSource: Sendable {
    func completeMirroredTranscript(
        sessionID: SessionID, from deviceID: String, throughSeq: UInt64
    ) async -> URL?
}

struct ClosureHydrangeaTransferMirrorSource: HydrangeaTransferMirrorSource {
    let resolve: @Sendable (SessionID, String, UInt64) async -> URL?
    func completeMirroredTranscript(
        sessionID: SessionID, from deviceID: String, throughSeq: UInt64
    ) async -> URL? { await resolve(sessionID, deviceID, throughSeq) }
}

struct EmptyHydrangeaTransferMirrorSource: HydrangeaTransferMirrorSource {
    func completeMirroredTranscript(
        sessionID: SessionID, from deviceID: String, throughSeq: UInt64
    ) async -> URL? { nil }
}

public struct TransferRequest: Codable, Sendable, Equatable {
    public let sessionID: SessionID
    public let destinationDeviceID: String
    private enum CodingKeys: String, CodingKey { case sessionID, destinationDeviceID }
    public init(sessionID: SessionID, destinationDeviceID: String) {
        self.sessionID = sessionID; self.destinationDeviceID = destinationDeviceID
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

public protocol HydrangeaTransferPersistence: Sendable {
    func beginTransfer(_ lock: SessionTransferLock) async throws
    func updateTransferState(transferID: String, to state: SessionTransferState, at: Date) async throws
    func tombstoneSource(_ request: TransferSourceTombstoneRequest) async throws
    func activateDestination(_ activation: TransferDestinationActivation) async throws
    func clearTransfer(transferID: String) async throws
    func transfer(transferID: String) async throws -> SessionTransferLock?
    func activeTransfer(sessionID: SessionID) async throws -> SessionTransferLock?
    func allActiveTransfers() async throws -> [SessionTransferLock]
}

public struct TransferSourceTombstoneRequest: Codable, Sendable, Equatable {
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

public struct TransferBundleRequest: Codable, Sendable, Equatable {
    public let transferID: String
    public let projectRoot: URL
    public let worktree: URL
    public let branch: String
    public let haveSHAs: [String]
    public let destinationURL: URL
    private enum CodingKeys: String, CodingKey {
        case transferID, projectRoot, worktree, branch, haveSHAs, destinationURL
    }
    public init(
        transferID: String, projectRoot: URL, worktree: URL, branch: String,
        haveSHAs: [String], destinationURL: URL
    ) {
        self.transferID = transferID; self.projectRoot = projectRoot; self.worktree = worktree
        self.branch = branch; self.haveSHAs = Array(Set(haveSHAs)).sorted()
        self.destinationURL = destinationURL
    }
}

public struct TransferDestinationRepositoryRequest: Codable, Sendable, Equatable {
    public let projectRoot: URL
    public let branch: String
    public let availableBaseSHAs: [String]
    private enum CodingKeys: String, CodingKey { case projectRoot, branch, availableBaseSHAs }
    public init(projectRoot: URL, branch: String, availableBaseSHAs: [String]) {
        self.projectRoot = projectRoot; self.branch = branch
        self.availableBaseSHAs = Array(Set(availableBaseSHAs)).sorted()
    }
}

public struct TransferDestinationRepositoryFacts: Codable, Sendable, Equatable {
    public let branchExists: Bool
    public let presentSHAs: [String]
    private enum CodingKeys: String, CodingKey { case branchExists, presentSHAs }
    public init(branchExists: Bool, presentSHAs: [String]) {
        self.branchExists = branchExists; self.presentSHAs = Array(Set(presentSHAs)).sorted()
    }
}

public struct TransferStageWorktreeRequest: Codable, Sendable, Equatable {
    public let transferID: String
    public let sessionID: SessionID
    public let projectRoot: URL
    public let bundleURL: URL
    public let branch: String
    public let baseSHA: String
    public let destinationURL: URL
    private enum CodingKeys: String, CodingKey {
        case transferID, sessionID, projectRoot, bundleURL, branch, baseSHA, destinationURL
    }
    public init(
        transferID: String, sessionID: SessionID, projectRoot: URL, bundleURL: URL,
        branch: String, baseSHA: String, destinationURL: URL
    ) {
        self.transferID = transferID; self.sessionID = sessionID; self.projectRoot = projectRoot
        self.bundleURL = bundleURL; self.branch = branch; self.baseSHA = baseSHA
        self.destinationURL = destinationURL
    }
}

public struct TransferDiscardWorktreeRequest: Codable, Sendable, Equatable {
    public let transferID: String
    public let sessionID: SessionID
    public let projectRoot: URL
    public let worktree: TransferStagedWorktree
    private enum CodingKeys: String, CodingKey { case transferID, sessionID, projectRoot, worktree }
    public init(
        transferID: String, sessionID: SessionID, projectRoot: URL,
        worktree: TransferStagedWorktree
    ) {
        self.transferID = transferID; self.sessionID = sessionID
        self.projectRoot = projectRoot; self.worktree = worktree
    }
}

public protocol HydrangeaTransferRepository: Sendable {
    func createBundle(_ request: TransferBundleRequest) async throws -> URL
    func destinationFacts(
        _ request: TransferDestinationRepositoryRequest
    ) async -> TransferDestinationRepositoryFacts
    func stageWorktree(_ request: TransferStageWorktreeRequest) async throws -> TransferStagedWorktree
    func discardWorktree(_ request: TransferDiscardWorktreeRequest) async throws
}

/// Stage-R adapters keep the app's existing transactional/serialized implementations behind the
/// DTO ports. They disappear when the ports move to the standalone package in Stage P.
public struct SessionMetadataTransferPersistence: HydrangeaTransferPersistence {
    private let store: any SessionMetadataStore
    public init(_ store: any SessionMetadataStore) { self.store = store }
    public func beginTransfer(_ lock: SessionTransferLock) async throws { try await store.beginTransfer(lock) }
    public func updateTransferState(
        transferID: String, to state: SessionTransferState, at: Date
    ) async throws { try await store.updateTransferState(transferID: transferID, to: state, at: at) }
    public func tombstoneSource(_ request: TransferSourceTombstoneRequest) async throws {
        try await store.tombstoneSession(
            id: request.sessionID, movedToDeviceID: request.destinationDeviceID, at: request.tombstonedAt)
        try await store.updateTransferState(
            transferID: request.transferID, to: .tombstoned, at: request.tombstonedAt)
    }
    public func activateDestination(_ activation: TransferDestinationActivation) async throws {
        try await store.activateTransferredSession(Self.session(from: activation), transferID: activation.manifest.transferID)
    }
    public func clearTransfer(transferID: String) async throws {
        try await store.clearTransfer(transferID: transferID)
    }
    public func transfer(transferID: String) async throws -> SessionTransferLock? {
        try await store.transfer(transferID: transferID)
    }
    public func activeTransfer(sessionID: SessionID) async throws -> SessionTransferLock? {
        try await store.activeTransfer(sessionID: sessionID)
    }
    public func allActiveTransfers() async throws -> [SessionTransferLock] {
        try await store.allActiveTransfers()
    }

    static func session(from activation: TransferDestinationActivation) -> Session {
        let m = activation.manifest
        return Session(
            id: m.record.sessionID, projectID: m.project.projectID, backend: m.record.backend,
            backendSessionID: m.effectiveBackendSessionID, title: m.record.title,
            status: activation.status == .awaitingInput ? .awaitingInput : .idle,
            worktreePath: m.worktree.path.path, branch: m.worktree.branch, baseSHA: m.worktree.baseSHA,
            model: m.record.model, effort: m.record.effort, lastSeq: m.record.lastSeq,
            revertEpoch: m.revertEpoch, transcriptPath: m.transcriptURL.path,
            nativeTranscriptPath: m.nativeTranscriptPath,
            arrivedFromDeviceID: m.sourceDeviceID, arrivedAt: activation.activatedAt,
            hydrangeaOriginDeviceID: m.record.hydrangeaOriginDeviceID,
            createdAt: m.record.createdAt, updatedAt: activation.activatedAt)
    }
}

public struct WorktreeTransferRepository: HydrangeaTransferRepository {
    private let worktrees: any WorktreeManaging
    public init(_ worktrees: any WorktreeManaging) { self.worktrees = worktrees }

    public func createBundle(_ request: TransferBundleRequest) async throws -> URL {
        let worktree = Worktree(
            sessionID: SessionID(rawValue: request.transferID), path: request.worktree.path,
            branch: request.branch, baseSHA: "", createdAt: .distantPast)
        try await worktrees.createTransferBundle(
            worktree, in: project(root: request.projectRoot, branch: request.branch),
            haveSHAs: request.haveSHAs, to: request.destinationURL)
        return request.destinationURL
    }

    public func destinationFacts(
        _ request: TransferDestinationRepositoryRequest
    ) async -> TransferDestinationRepositoryFacts {
        let p = project(root: request.projectRoot, branch: request.branch)
        async let collision = (try? worktrees.branchExists(request.branch, in: p)) ?? false
        async let present = (try? worktrees.presentSHAs(request.availableBaseSHAs, in: p)) ?? []
        return await TransferDestinationRepositoryFacts(branchExists: collision, presentSHAs: present)
    }

    public func stageWorktree(_ request: TransferStageWorktreeRequest) async throws -> TransferStagedWorktree {
        let worktree = try await worktrees.createFromTransfer(
            bundle: request.bundleURL, branch: request.branch, baseSHA: request.baseSHA,
            destPath: request.destinationURL.path,
            in: project(root: request.projectRoot, branch: request.branch))
        return TransferStagedWorktree(
            path: URL(fileURLWithPath: worktree.path), branch: worktree.branch, baseSHA: worktree.baseSHA)
    }

    public func discardWorktree(_ request: TransferDiscardWorktreeRequest) async throws {
        let worktree = Worktree(
            sessionID: request.sessionID, path: request.worktree.path.path,
            branch: request.worktree.branch, baseSHA: request.worktree.baseSHA,
            createdAt: .distantPast)
        try await worktrees.discardAfterTransfer(
            worktree, in: project(root: request.projectRoot, branch: request.worktree.branch))
    }

    private func project(root: URL, branch: String) -> Project {
        Project(name: root.lastPathComponent, rootPath: root.path, defaultBranch: GitRef(branch))
    }
}
