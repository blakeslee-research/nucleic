import Foundation
import HydrangeaProtocol

// What a viewer shows of a root-lane follower that is holding operations back
// (docs/INCIDENT_2026-10-23_CANARY_JETSAM.md, D4-D6 pause): a non-destructive follower still
// receives the lane but parks any delete or overwrite of a file already in its checkout, and
// reports how many.

/// One followed root lane with parked operations.
public struct HydrangeaRootLanePendingReconcile: Sendable, Equatable, Identifiable {
    public var id: String { "\(projectUUID.uuidString)/\(writerDeviceID)" }
    public let projectUUID: UUID
    /// The device whose root checkout this lane follows: the one the files are pending from.
    public let writerDeviceID: String
    /// Operations held back (exact until a very large set; see `PendingReconcileLog`).
    public let count: Int
    /// Of the detailed records: removals (deletes, reset omissions, rename sources) ...
    public let deletes: Int
    /// ... and overwrites (writes onto an existing file, digest-only replacements, rename targets).
    public let overwrites: Int

    public init(
        projectUUID: UUID, writerDeviceID: String, count: Int, deletes: Int = 0, overwrites: Int = 0
    ) {
        self.projectUUID = projectUUID
        self.writerDeviceID = writerDeviceID
        self.count = count
        self.deletes = deletes
        self.overwrites = overwrites
    }
}

/// One followed lane stopped at an apply it would not make (D6, owner decision 2026-10-26): the
/// pre-image of `path` could not be backed up, or the change itself failed. Nothing at the path
/// changed; the lane holds its cursor and retries with every frame. A persistent, actionable
/// error: it stays until the apply goes through or an operator discards it.
public struct HydrangeaLaneApplyBlock: Sendable, Equatable, Identifiable {
    public var id: String { lane }
    /// The lane, as the node's logs name it ("root <uuid>@<device>", "session <id>").
    public let lane: String
    public let projectUUID: UUID
    /// A root lane's writer device; nil for a session or lease lane.
    public let writerDeviceID: String?
    public let path: String
    public let opSeq: UInt64
    public let reason: String
    public let errno: Int32?
    public let since: Date
    /// Blocked inside a reset rather than at one op.
    public let duringReset: Bool

    public init(
        lane: String, projectUUID: UUID, writerDeviceID: String?, path: String, opSeq: UInt64,
        reason: String, errno: Int32?, since: Date, duringReset: Bool
    ) {
        self.lane = lane
        self.projectUUID = projectUUID
        self.writerDeviceID = writerDeviceID
        self.path = path
        self.opSeq = opSeq
        self.reason = reason
        self.errno = errno
        self.since = since
        self.duringReset = duringReset
    }
}

extension HydrangeaNode {
    /// The root lanes this node follows that hold operations back, for the Mesh Viewer. Empty
    /// before the lane service exists, and when nothing is parked.
    public func rootLanePendingReconciles() async -> [HydrangeaRootLanePendingReconcile] {
        await laneService?.rootLanePendingReconciles() ?? []
    }

    /// The lanes this node follows that are stopped at a blocked apply, beside the pending
    /// reconciles. Empty before the lane service exists, and when nothing is blocked.
    public func laneApplyBlocks() async -> [HydrangeaLaneApplyBlock] {
        await laneService?.laneApplyBlocks() ?? []
    }
}
