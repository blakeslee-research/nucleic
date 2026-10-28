import Foundation

// What a lane follower may do to the tree it writes into. Local to the follower: nothing here is
// on the wire, so it needs no capability and no version.
//
// Owner decision 2026-10-25 (docs/INCIDENT_2026-10-23_CANARY_JETSAM.md, findings D4-D6, D13, D15):
// until capture stops turning a failed read into a streamed delete (D4/D5) and the follower's
// pre-overwrite backup stops failing open (D6), a root-lane follower keeps receiving and
// staging lane updates but refuses any apply that would delete or overwrite a file already on
// its disk. Those operations are *parked as pending reconcile* with a visible status; a path
// that does not exist locally (a pure add) still applies.

/// Whether a replica may delete or overwrite what is already on its disk.
public enum LaneFollowerPolicy: String, Codable, Sendable, Equatable {
    /// Today's behaviour: deletes and overwrites apply (the replica backs up a protected tree's
    /// local version first).
    case destructive
    /// Deletes and overwrites of an existing local file, symlink or directory are parked as
    /// ``PendingReconcile`` and the pre-image is left untouched; adds apply. Whether something is
    /// "existing" is judged from the disk, never from the replica's own bookkeeping, which a
    /// failed seed (D4) can leave short.
    case nonDestructive

    /// The policy a follower of `subject` runs under unless its caller says otherwise: root lanes
    /// write into a checkout someone edits, and were the incident's blast radius, so they are
    /// non-destructive. Session lanes (their own worktree under a lane directory, with an undo
    /// journal) and lease write-back lanes (adopt-as-baseline, which already parks conflicts) keep
    /// their behaviour; so does a staged standby lane.
    public static func `default`(for subject: LaneSubject) -> LaneFollowerPolicy {
        switch subject {
        case .projectRoot: return .nonDestructive
        case .session, .lease: return .destructive
        }
    }
}

/// One operation a non-destructive follower refused to execute.
public struct PendingReconcile: Codable, Sendable, Equatable {
    public enum Operation: String, Codable, Sendable, Equatable {
        /// The lane deleted a path that exists locally.
        case delete
        /// The lane wrote a path that exists locally with different content.
        case overwrite
        /// A reset listing omits a path that exists locally (the reset would delete it).
        case resetOmission
        /// The lane holds the path by digest only (over the owner's size limit) and the local
        /// copy would be removed (D13).
        case digestOnly
        /// The lane renamed `path` away; the source exists locally and would be moved.
        case renameSource
        /// The lane renamed something onto `path`, which exists locally.
        case renameTarget
    }

    /// Why an overwrite of a local file was refused by the unmodified-copy rule (owner decision
    /// 2026-10-25): a root-lane follower applies an overwrite only when its copy is untouched and
    /// the pre-image backup is in hand.
    public enum Cause: String, Codable, Sendable, Equatable {
        /// The local file differs from the last version the lane put there (or the replica never
        /// knew one, or it is over the size limit, or it is not a file): someone's edit.
        case localEdit
        /// The local file is untouched, but the pre-overwrite backup was skipped or failed, so the
        /// overwrite does not proceed.
        case backupFailed
    }

    public var path: String
    public var operation: Operation
    /// Why it was parked, short and structural (no file contents).
    public var reason: String
    /// The structural cause for an overwrite parked by the unmodified-copy rule; nil otherwise.
    public var cause: Cause?
    /// The lane epoch and the owner generation the follower was in when it parked this.
    public var epoch: UInt64?
    public var ownerGeneration: UInt64?
    /// The op (or, for a reset, the reset's position) that carried it.
    public var opSeq: UInt64
    /// The digest of what the lane wants at `path`; nil when it wants nothing there.
    public var intendedDigest: String?

    public init(
        path: String, operation: Operation, reason: String, epoch: UInt64?,
        ownerGeneration: UInt64?, opSeq: UInt64, intendedDigest: String? = nil,
        cause: Cause? = nil
    ) {
        self.path = path
        self.operation = operation
        self.reason = reason
        self.epoch = epoch
        self.ownerGeneration = ownerGeneration
        self.opSeq = opSeq
        self.intendedDigest = intendedDigest
        self.cause = cause
    }

    /// The last two components of `path`, for a log line: enough to recognise a file, not a
    /// directory layout or a user name. A one-component path is shown whole.
    public static func redacted(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count > 2 else { return parts.joined(separator: "/") }
        return ".../" + parts.suffix(2).joined(separator: "/")
    }

    /// The one log line for this operation (path redacted).
    public var logLine: String {
        "pending reconcile: \(operation.rawValue) \(Self.redacted(path)) held (\(reason))"
    }
}

/// The set of operations a replica holds back, newest intent per path. Persisted with the
/// replica's state so it survives a relaunch; empty is stored as absent, so a destructive
/// replica's `lane.json` is unchanged.
///
/// Memory bound: a mass delete must not make every frame rewrite megabytes, so at most
/// `detailLimit` records are kept in full and further paths only count (`overflow`). The count
/// is therefore exact until a record is superseded while overflow is non-zero (then it errs high)
/// and resets to exact at the next completed reset, which recomputes the whole set.
public struct PendingReconcileLog: Codable, Sendable, Equatable {
    public static let detailLimit = 2_000

    public var records: [String: PendingReconcile] = [:]
    public var overflow = 0

    public init() {}

    public var count: Int { records.count + overflow }
    public var isEmpty: Bool { records.isEmpty && overflow == 0 }

    /// Records `item`, replacing an earlier intent for the same path.
    public mutating func park(_ item: PendingReconcile) {
        if records[item.path] != nil || records.count < Self.detailLimit {
            records[item.path] = item
        } else {
            overflow += 1
        }
    }

    /// The lane's newest intent for `path` was applied (or is a no-op): it is no longer pending.
    public mutating func resolve(_ path: String) {
        records[path] = nil
    }

    public var status: PendingReconcileStatus {
        var byOperation: [PendingReconcile.Operation: Int] = [:]
        for record in records.values { byOperation[record.operation, default: 0] += 1 }
        return PendingReconcileStatus(count: count, byOperation: byOperation, overflow: overflow)
    }
}

/// What a viewer shows of a follower's parked operations: "N files pending reconcile".
public struct PendingReconcileStatus: Sendable, Equatable {
    public var count: Int
    /// Counts of the detailed records only; `overflow` more are counted in `count` alone.
    public var byOperation: [PendingReconcile.Operation: Int]
    public var overflow: Int

    public init(
        count: Int = 0, byOperation: [PendingReconcile.Operation: Int] = [:], overflow: Int = 0
    ) {
        self.count = count
        self.byOperation = byOperation
        self.overflow = overflow
    }

    public var isEmpty: Bool { count == 0 }
}
