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

extension HydrangeaNode {
    /// The root lanes this node follows that hold operations back, for the Mesh Viewer. Empty
    /// before the lane service exists, and when nothing is parked.
    public func rootLanePendingReconciles() async -> [HydrangeaRootLanePendingReconcile] {
        await laneService?.rootLanePendingReconciles() ?? []
    }
}
