import Foundation

// The live lane stream's wire shapes (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §4.1): a
// follower's `ClientMsg.laneFollow` and `ClientMsg.laneAck`, and the owner's `HostMsg.laneFrame`.
// All three are gated by `WireCapabilities.canFollowLanes`: a client sends `laneFollow` only to a
// host advertising it, and a host sends `laneFrame` only in answer to one.
//
// Codec rules, for every type here: an optional is encoded only when non-nil, a `Bool` only when
// true, and an empty list not at all. A raw-string value from a newer build decodes as itself.

/// Whose live file stream a lane is.
public enum LaneSubject: Codable, Sendable, Hashable {
    /// One writer's root checkout of a project (phase 3).
    case projectRoot(projectUUID: UUID, writerDeviceID: String)
    /// A session's worktree (phase 5); the writer is the session's owner.
    case session(sessionID: SessionID)
    /// A leased workspace's write-back (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §1.5); the
    /// writer is the grantor. An older decoder throws on this kind, so it is sent only to a host
    /// advertising both `canFollowLanes` and `canServeWorkspaceLeases`.
    case lease(leaseID: UUID)

    private enum CodingKeys: String, CodingKey {
        case kind, projectUUID, writerDeviceID, sessionID, leaseID
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "projectRoot":
            self = .projectRoot(
                projectUUID: try c.decode(UUID.self, forKey: .projectUUID),
                writerDeviceID: try c.decode(String.self, forKey: .writerDeviceID))
        case "session":
            self = .session(sessionID: try c.decode(SessionID.self, forKey: .sessionID))
        case "lease":
            self = .lease(leaseID: try c.decode(UUID.self, forKey: .leaseID))
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: c, debugDescription: "unknown lane subject \(other)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .projectRoot(let projectUUID, let writerDeviceID):
            try c.encode("projectRoot", forKey: .kind)
            try c.encode(projectUUID, forKey: .projectUUID)
            try c.encode(writerDeviceID, forKey: .writerDeviceID)
        case .session(let sessionID):
            try c.encode("session", forKey: .kind)
            try c.encode(sessionID, forKey: .sessionID)
        case .lease(let leaseID):
            try c.encode("lease", forKey: .kind)
            try c.encode(leaseID, forKey: .leaseID)
        }
    }
}

/// Why a follower attaches. Raw string: an unknown role decodes as itself and is served as
/// ``follower`` (`effective`).
public struct LaneFollowRole: RawRepresentable, Codable, Sendable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// Ops only: a holder following a root lane.
    public static let follower = LaneFollowRole(rawValue: "follower")
    /// Ops, the native resume file, the transcript and checkpoints.
    public static let standby = LaneFollowRole(rawValue: "standby")
    /// Ops only, for a borrowed environment (C5).
    public static let lease = LaneFollowRole(rawValue: "lease")
    /// Tree ops only, for a holder's read-only copy of a session's worktree, never promoted
    /// (hydrangea/docs/HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md §3.3): native ops reach it hollow,
    /// and it takes no transcript, trace tail or checkpoint. Sent only to a host advertising
    /// `canServeLaneMirrors`. An older host serves it as ``follower``, which no session lane
    /// authorizes, so it answers `notDesignated` and the connection stays up.
    public static let mirror = LaneFollowRole(rawValue: "mirror")

    public static let known: Set<LaneFollowRole> = [.follower, .standby, .lease, .mirror]
    public var effective: LaneFollowRole { Self.known.contains(self) ? self : .follower }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

/// A position in a lane: `opSeq` is dense within one `epoch`.
public struct LaneCursor: Codable, Sendable, Hashable {
    public let epoch: UInt64
    public let opSeq: UInt64

    public init(epoch: UInt64, opSeq: UInt64) {
        self.epoch = epoch
        self.opSeq = opSeq
    }
}

/// Where a standby's transcript mirror stands.
public struct LaneTranscriptCursor: Codable, Sendable, Hashable {
    public let afterSeq: UInt64
    public let revertEpoch: UInt64?

    public init(afterSeq: UInt64, revertEpoch: UInt64? = nil) {
        self.afterSeq = afterSeq
        self.revertEpoch = revertEpoch
    }

    private enum CodingKeys: String, CodingKey { case afterSeq, revertEpoch }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(afterSeq, forKey: .afterSeq)
        try c.encodeIfPresent(revertEpoch, forKey: .revertEpoch)
    }
}

/// `ClientMsg.laneFollow`: attach, re-attach from a cursor, or stop.
public struct LaneFollowRequest: Codable, Sendable, Equatable {
    public let subject: LaneSubject
    public let role: LaneFollowRole
    /// Session subjects: the owner generation the follower expects.
    public let ownerGeneration: UInt64?
    /// Nil asks for a reset first.
    public let cursor: LaneCursor?
    /// Standby only.
    public let transcript: LaneTranscriptCursor?
    public let wantsCheckpoints: Bool
    /// Detaches.
    public let stop: Bool
    /// B9 W2, the seeded first reset (hydrangea/docs/HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md §3.6):
    /// the tree the follower already holds for the lane (its replica's `LaneEntry.treeID`), never
    /// an empty one. An owner whose listing has this ID resets it without the listing
    /// (`LaneResetSeed.tree`); an older owner ignores it.
    public let localTreeID: String?
    /// B9 W2: the commit the follower's tree sits on, or that its own checkout of the project
    /// holds for the session's branch. An owner on the same base marks the reset
    /// `LaneResetSeed.base`, and the follower fills what it can from its own git before it asks.
    public let localBase: String?
    /// B9 W2: the follower takes a chunk another of its lanes carries from its shared chunk cache
    /// (`LaneBatch.chunkRefs`), so the owner may send a reference in place of the bytes.
    public let chunkRefs: Bool

    public init(
        subject: LaneSubject, role: LaneFollowRole = .follower, ownerGeneration: UInt64? = nil,
        cursor: LaneCursor? = nil, transcript: LaneTranscriptCursor? = nil,
        wantsCheckpoints: Bool = false, stop: Bool = false, localTreeID: String? = nil,
        localBase: String? = nil, chunkRefs: Bool = false
    ) {
        self.subject = subject
        self.role = role
        self.ownerGeneration = ownerGeneration
        self.cursor = cursor
        self.transcript = transcript
        self.wantsCheckpoints = wantsCheckpoints
        self.stop = stop
        self.localTreeID = localTreeID
        self.localBase = localBase
        self.chunkRefs = chunkRefs
    }

    private enum CodingKeys: String, CodingKey {
        case subject, role, ownerGeneration, cursor, transcript, wantsCheckpoints, stop
        case localTreeID, localBase, chunkRefs
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        subject = try c.decode(LaneSubject.self, forKey: .subject)
        role = try c.decodeIfPresent(LaneFollowRole.self, forKey: .role) ?? .follower
        ownerGeneration = try c.decodeIfPresent(UInt64.self, forKey: .ownerGeneration)
        cursor = try c.decodeIfPresent(LaneCursor.self, forKey: .cursor)
        transcript = try c.decodeIfPresent(LaneTranscriptCursor.self, forKey: .transcript)
        wantsCheckpoints = try c.decodeIfPresent(Bool.self, forKey: .wantsCheckpoints) ?? false
        stop = try c.decodeIfPresent(Bool.self, forKey: .stop) ?? false
        localTreeID = try c.decodeIfPresent(String.self, forKey: .localTreeID)
        localBase = try c.decodeIfPresent(String.self, forKey: .localBase)
        chunkRefs = try c.decodeIfPresent(Bool.self, forKey: .chunkRefs) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(subject, forKey: .subject)
        try c.encode(role, forKey: .role)
        try c.encodeIfPresent(ownerGeneration, forKey: .ownerGeneration)
        try c.encodeIfPresent(cursor, forKey: .cursor)
        try c.encodeIfPresent(transcript, forKey: .transcript)
        if wantsCheckpoints { try c.encode(true, forKey: .wantsCheckpoints) }
        if stop { try c.encode(true, forKey: .stop) }
        try c.encodeIfPresent(localTreeID, forKey: .localTreeID)
        try c.encodeIfPresent(localBase, forKey: .localBase)
        if chunkRefs { try c.encode(true, forKey: .chunkRefs) }
    }
}

/// A transcript revert carried on the stream: truncate the mirror through `throughSeq`.
public struct LaneTranscriptRevert: Codable, Sendable, Hashable {
    public let throughSeq: UInt64
    public let revertEpoch: UInt64

    public init(throughSeq: UInt64, revertEpoch: UInt64) {
        self.throughSeq = throughSeq
        self.revertEpoch = revertEpoch
    }
}

/// A cut in a backend's native resume file at a step boundary, for a backend whose v1
/// `AgentStepCheckpoint` cannot express one (B5 §3.5): bytes `0..<byteLength` hash to `sha256`.
public struct NativeCut: Codable, Sendable, Hashable {
    public let backend: BackendID
    public let backendSessionID: String
    /// Relative to the backend's own home, never an absolute host path.
    public let relativePath: String
    public let byteLength: UInt64
    /// Lowercase hex.
    public let sha256: String
    public let stepIndex: Int
    public let lastToolCallID: String?

    public init(
        backend: BackendID, backendSessionID: String, relativePath: String, byteLength: UInt64,
        sha256: String, stepIndex: Int, lastToolCallID: String? = nil
    ) {
        self.backend = backend
        self.backendSessionID = backendSessionID
        self.relativePath = relativePath
        self.byteLength = byteLength
        self.sha256 = sha256
        self.stepIndex = stepIndex
        self.lastToolCallID = lastToolCallID
    }

    private enum CodingKeys: String, CodingKey {
        case backend, backendSessionID, relativePath, byteLength, sha256, stepIndex, lastToolCallID
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(backend, forKey: .backend)
        try c.encode(backendSessionID, forKey: .backendSessionID)
        try c.encode(relativePath, forKey: .relativePath)
        try c.encode(byteLength, forKey: .byteLength)
        try c.encode(sha256, forKey: .sha256)
        try c.encode(stepIndex, forKey: .stepIndex)
        try c.encodeIfPresent(lastToolCallID, forKey: .lastToolCallID)
    }
}

/// Start over from a durable worktree snapshot: materialize it (unless the lane already equals
/// it), then apply ops from `opSeq`.
public struct LaneReset: Codable, Sendable, Hashable {
    public let manifestID: String
    public let writerDeviceID: String
    public let opSeq: UInt64
    /// The commit the snapshot's worktree sits on.
    public let base: String?
    /// B9 W2: what of the listing the follower declared it holds already (`LaneResetSeed`); nil
    /// for a full reset. Sent only to a follower that declared a tree or base.
    public let seed: LaneResetSeed?

    public init(
        manifestID: String, writerDeviceID: String, opSeq: UInt64, base: String? = nil,
        seed: LaneResetSeed? = nil
    ) {
        self.manifestID = manifestID
        self.writerDeviceID = writerDeviceID
        self.opSeq = opSeq
        self.base = base
        self.seed = seed
    }

    private enum CodingKeys: String, CodingKey { case manifestID, writerDeviceID, opSeq, base, seed }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(manifestID, forKey: .manifestID)
        try c.encode(writerDeviceID, forKey: .writerDeviceID)
        try c.encode(opSeq, forKey: .opSeq)
        try c.encodeIfPresent(base, forKey: .base)
        try c.encodeIfPresent(seed, forKey: .seed)
    }
}

/// How a reset is seeded from what the follower declared it holds (B9 W2,
/// `LaneFollowRequest.localTreeID` and `localBase`). Raw string: an unknown value decodes as
/// itself and means a full reset (`effective` is nil); a listing that does not verify is refused
/// whatever the value says.
public struct LaneResetSeed: RawRepresentable, Codable, Sendable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// The listing's tree is the one the follower declared: no entries travel (one empty last
    /// part), and the follower takes its own tree as the listing once its ID is `manifestID`.
    public static let tree = LaneResetSeed(rawValue: "tree")
    /// The listing sits on the base the follower declared: it travels whole, and the follower
    /// fills the chunks of files its own git holds at that commit before it asks for the rest.
    public static let base = LaneResetSeed(rawValue: "base")

    public static let known: Set<LaneResetSeed> = [.tree, .base]
    public var effective: LaneResetSeed? { Self.known.contains(self) ? self : nil }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

/// Why a stream ended. Raw string: an unknown reason decodes as itself and means "stopped".
public struct LaneEndReason: RawRepresentable, Codable, Sendable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let notDesignated = LaneEndReason(rawValue: "notDesignated")
    public static let ownerChanged = LaneEndReason(rawValue: "ownerChanged")
    public static let sessionGone = LaneEndReason(rawValue: "sessionGone")
    public static let stopped = LaneEndReason(rawValue: "stopped")
    public static let overloaded = LaneEndReason(rawValue: "overloaded")

    public static let known: Set<LaneEndReason> = [
        .notDesignated, .ownerChanged, .sessionGone, .stopped, .overloaded,
    ]
    public var effective: LaneEndReason { Self.known.contains(self) ? self : .stopped }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

public struct LaneEnd: Codable, Sendable, Hashable {
    public let reason: LaneEndReason

    public init(reason: LaneEndReason) { self.reason = reason }
}

/// `HostMsg.laneFrame`: one frame of a lane stream. Every field past the header is optional, and
/// one frame may carry several: ops, transcript events, a revert, a step fence (checkpoint or
/// native cut with the lane and transcript positions it covers), a reset, the session's open
/// trace tail, or the end.
public struct LaneFrame: Codable, Sendable, Equatable {
    /// A sealed batch is at most this large; a larger batch is split across frames.
    public static let maxSealedOpsBytes = 4 * 1024 * 1024

    public let subject: LaneSubject
    public let epoch: UInt64
    public let frameSeq: UInt64
    public let ownerGeneration: UInt64?
    /// Sealed-v2: the ops and their new chunk bytes.
    public let sealedOps: Data?
    /// The key generation `sealedOps` and `traceTail` are sealed under. Absent: generation 1.
    public let keyGeneration: UInt64?
    public let opSeqRange: ClosedRange<UInt64>?
    /// Transcript events, as `HostMsg.events` carries them.
    public let events: [AgentEvent]?
    public let revert: LaneTranscriptRevert?
    /// Lenient: a checkpoint this build cannot read costs only this field.
    public let checkpoint: AgentStepCheckpoint?
    public let nativeCut: NativeCut?
    public let checkpointLaneOpSeq: UInt64?
    public let checkpointTranscriptSeq: UInt64?
    public let reset: LaneReset?
    public let end: LaneEnd?
    /// Standby only (B5 lane tail): the session's open trace tail, C3's `HydrangeaTraceTail` as
    /// JSON, sealed under the lane key like `sealedOps`: the events after what this follower was
    /// last sent. A follower that cannot open it loses only the tail.
    public let traceTail: Data?

    /// A frame that is only its header (a keepalive, or the header answering a cursor resume):
    /// no ops, events, revert, fence, reset, trace tail or end. A few hundred bytes, so a
    /// connection's bulk gate lets it through (`ConnectionHandler`'s lane sink): held behind a
    /// reset burst on the same connection, it left every other lane's follower with no sign of
    /// life for its whole stall allowance.
    public var isHeaderOnly: Bool {
        sealedOps == nil && events == nil && revert == nil && checkpoint == nil
            && nativeCut == nil && checkpointLaneOpSeq == nil && checkpointTranscriptSeq == nil
            && reset == nil && end == nil && traceTail == nil
    }

    public init(
        subject: LaneSubject, epoch: UInt64, frameSeq: UInt64, ownerGeneration: UInt64? = nil,
        sealedOps: Data? = nil, keyGeneration: UInt64? = nil,
        opSeqRange: ClosedRange<UInt64>? = nil, events: [AgentEvent]? = nil,
        revert: LaneTranscriptRevert? = nil, checkpoint: AgentStepCheckpoint? = nil,
        nativeCut: NativeCut? = nil, checkpointLaneOpSeq: UInt64? = nil,
        checkpointTranscriptSeq: UInt64? = nil, reset: LaneReset? = nil, end: LaneEnd? = nil,
        traceTail: Data? = nil
    ) {
        self.subject = subject
        self.epoch = epoch
        self.frameSeq = frameSeq
        self.ownerGeneration = ownerGeneration
        self.sealedOps = sealedOps
        self.keyGeneration = keyGeneration
        self.opSeqRange = opSeqRange
        self.events = events
        self.revert = revert
        self.checkpoint = checkpoint
        self.nativeCut = nativeCut
        self.checkpointLaneOpSeq = checkpointLaneOpSeq
        self.checkpointTranscriptSeq = checkpointTranscriptSeq
        self.reset = reset
        self.end = end
        self.traceTail = traceTail
    }

    private enum CodingKeys: String, CodingKey {
        case subject, epoch, frameSeq, ownerGeneration, sealedOps, keyGeneration
        case opSeqFirst, opSeqLast, events, revert, checkpoint, nativeCut
        case checkpointLaneOpSeq, checkpointTranscriptSeq, reset, end, traceTail
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        subject = try c.decode(LaneSubject.self, forKey: .subject)
        epoch = try c.decode(UInt64.self, forKey: .epoch)
        frameSeq = try c.decode(UInt64.self, forKey: .frameSeq)
        ownerGeneration = try c.decodeIfPresent(UInt64.self, forKey: .ownerGeneration)
        sealedOps = try c.decodeIfPresent(Data.self, forKey: .sealedOps)
        keyGeneration = try c.decodeIfPresent(UInt64.self, forKey: .keyGeneration)
        if let first = try c.decodeIfPresent(UInt64.self, forKey: .opSeqFirst),
            let last = try c.decodeIfPresent(UInt64.self, forKey: .opSeqLast), first <= last
        {
            opSeqRange = first...last
        } else {
            opSeqRange = nil
        }
        events = try c.decodeIfPresent([AgentEvent].self, forKey: .events)
        revert = try c.decodeIfPresent(LaneTranscriptRevert.self, forKey: .revert)
        // A newer checkpoint version or boundary, or a cut naming a backend this build does not
        // know, costs only that field: the frame's ops and transcript still apply.
        checkpoint = (try? c.decodeIfPresent(AgentStepCheckpoint.self, forKey: .checkpoint)) ?? nil
        nativeCut = (try? c.decodeIfPresent(NativeCut.self, forKey: .nativeCut)) ?? nil
        checkpointLaneOpSeq = try c.decodeIfPresent(UInt64.self, forKey: .checkpointLaneOpSeq)
        checkpointTranscriptSeq =
            try c.decodeIfPresent(UInt64.self, forKey: .checkpointTranscriptSeq)
        reset = try c.decodeIfPresent(LaneReset.self, forKey: .reset)
        end = try c.decodeIfPresent(LaneEnd.self, forKey: .end)
        traceTail = try c.decodeIfPresent(Data.self, forKey: .traceTail)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(subject, forKey: .subject)
        try c.encode(epoch, forKey: .epoch)
        try c.encode(frameSeq, forKey: .frameSeq)
        try c.encodeIfPresent(ownerGeneration, forKey: .ownerGeneration)
        try c.encodeIfPresent(sealedOps, forKey: .sealedOps)
        try c.encodeIfPresent(keyGeneration, forKey: .keyGeneration)
        if let opSeqRange {
            try c.encode(opSeqRange.lowerBound, forKey: .opSeqFirst)
            try c.encode(opSeqRange.upperBound, forKey: .opSeqLast)
        }
        if let events, !events.isEmpty { try c.encode(events, forKey: .events) }
        try c.encodeIfPresent(revert, forKey: .revert)
        try c.encodeIfPresent(checkpoint, forKey: .checkpoint)
        try c.encodeIfPresent(nativeCut, forKey: .nativeCut)
        try c.encodeIfPresent(checkpointLaneOpSeq, forKey: .checkpointLaneOpSeq)
        try c.encodeIfPresent(checkpointTranscriptSeq, forKey: .checkpointTranscriptSeq)
        try c.encodeIfPresent(reset, forKey: .reset)
        try c.encodeIfPresent(end, forKey: .end)
        try c.encodeIfPresent(traceTail, forKey: .traceTail)
    }
}

/// `ClientMsg.laneAck`: what the follower has applied, and the chunks its cache lacks.
public struct LaneAck: Codable, Sendable, Equatable {
    public let subject: LaneSubject
    public let epoch: UInt64
    public let frameSeq: UInt64
    public let appliedOpSeq: UInt64
    public let transcriptSeq: UInt64?
    public let checkpointStepIndex: Int?
    public let missingChunks: [String]

    public init(
        subject: LaneSubject, epoch: UInt64, frameSeq: UInt64, appliedOpSeq: UInt64,
        transcriptSeq: UInt64? = nil, checkpointStepIndex: Int? = nil,
        missingChunks: [String] = []
    ) {
        self.subject = subject
        self.epoch = epoch
        self.frameSeq = frameSeq
        self.appliedOpSeq = appliedOpSeq
        self.transcriptSeq = transcriptSeq
        self.checkpointStepIndex = checkpointStepIndex
        self.missingChunks = missingChunks
    }

    private enum CodingKeys: String, CodingKey {
        case subject, epoch, frameSeq, appliedOpSeq, transcriptSeq, checkpointStepIndex
        case missingChunks
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        subject = try c.decode(LaneSubject.self, forKey: .subject)
        epoch = try c.decode(UInt64.self, forKey: .epoch)
        frameSeq = try c.decode(UInt64.self, forKey: .frameSeq)
        appliedOpSeq = try c.decode(UInt64.self, forKey: .appliedOpSeq)
        transcriptSeq = try c.decodeIfPresent(UInt64.self, forKey: .transcriptSeq)
        checkpointStepIndex = try c.decodeIfPresent(Int.self, forKey: .checkpointStepIndex)
        missingChunks = try c.decodeIfPresent([String].self, forKey: .missingChunks) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(subject, forKey: .subject)
        try c.encode(epoch, forKey: .epoch)
        try c.encode(frameSeq, forKey: .frameSeq)
        try c.encode(appliedOpSeq, forKey: .appliedOpSeq)
        try c.encodeIfPresent(transcriptSeq, forKey: .transcriptSeq)
        try c.encodeIfPresent(checkpointStepIndex, forKey: .checkpointStepIndex)
        if !missingChunks.isEmpty { try c.encode(missingChunks, forKey: .missingChunks) }
    }
}

/// `ClientMsg.laneRoleSwitch` (B9 W4, owner decision 2026-11-08): a follower of a session's lane
/// switched between `.mirror` and `.standby` in place, over the same tree and state, keeping its
/// cursor. Sent to the lane's owner after the `stop` of the old role and before the attach in the
/// new one, so the owner keeps the follower's position across the switch (the re-attach resumes
/// from `cursor`, no reset) and, for a mirror that becomes a standby, restarts the native tail it
/// never held. Sent only to a host advertising `WireCapabilities.canSwitchLaneRoles`; an older host
/// throws on the unknown tag, and the follower drops and reopens its lane instead.
public struct LaneRoleSwitch: Codable, Sendable, Equatable {
    /// The session whose lane switched.
    public let sessionID: SessionID
    /// The role it followed in until now.
    public let previousRole: LaneFollowRole
    /// The role its next attach asks for.
    public let role: LaneFollowRole
    /// The cursor it kept: its next attach resumes from here. Nil: it held none (it will reset).
    public let cursor: LaneCursor?
    /// The switching follower, as the owner knows its device.
    public let deviceID: String
    /// The owner generation the follower expects.
    public let ownerGeneration: UInt64?

    public init(
        sessionID: SessionID, previousRole: LaneFollowRole, role: LaneFollowRole,
        cursor: LaneCursor?, deviceID: String, ownerGeneration: UInt64? = nil
    ) {
        self.sessionID = sessionID
        self.previousRole = previousRole
        self.role = role
        self.cursor = cursor
        self.deviceID = deviceID
        self.ownerGeneration = ownerGeneration
    }

    /// The lane the switch is on.
    public var subject: LaneSubject { .session(sessionID: sessionID) }

    private enum CodingKeys: String, CodingKey {
        case sessionID, previousRole, role, cursor, deviceID, ownerGeneration
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try c.decode(SessionID.self, forKey: .sessionID)
        previousRole = try c.decode(LaneFollowRole.self, forKey: .previousRole)
        role = try c.decode(LaneFollowRole.self, forKey: .role)
        cursor = try c.decodeIfPresent(LaneCursor.self, forKey: .cursor)
        deviceID = try c.decode(String.self, forKey: .deviceID)
        ownerGeneration = try c.decodeIfPresent(UInt64.self, forKey: .ownerGeneration)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(sessionID, forKey: .sessionID)
        try c.encode(previousRole, forKey: .previousRole)
        try c.encode(role, forKey: .role)
        try c.encodeIfPresent(cursor, forKey: .cursor)
        try c.encode(deviceID, forKey: .deviceID)
        try c.encodeIfPresent(ownerGeneration, forKey: .ownerGeneration)
    }
}
