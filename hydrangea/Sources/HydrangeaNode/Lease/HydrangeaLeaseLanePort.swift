import Foundation
import HydrangeaProtocol

// The seam between the lease services and the lane service (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md
// §1.5, §8.9). Lanes carry a leased workspace's files in both directions:
//
// - forward, the grantor follows the owner's session lane as role `.lease`, into the checkout its
//   guest mounts; the lane service tells the grantor how far that checkout has applied
//   (`laneApplied`), which releases a command held at the exec barrier;
// - back, the grantor serves `LaneSubject.lease(leaseID)` over that same checkout and the owner
//   follows it into the session's real worktree; the lane service tells the borrower how far the
//   owner has applied (`writeBackApplied`), which releases a command's held exit.
//
// The lane service knows nothing of leases beyond these closures, so a node with no leases (the
// default) pays one nil check.

/// A lease this node grants, whose workspace is a checkout of the owner's session lane.
struct HydrangeaLeaseLaneGrant: Sendable, Equatable {
    let leaseID: UUID
    let sessionID: SessionID
    let projectUUID: UUID
    /// The session's owner: the device that follows the lease's write-back lane.
    let borrowerDeviceID: String
    /// The owner generation the lease was granted under; both lanes carry it.
    let ownerGeneration: UInt64?
}

/// A lease this node holds as the session's owner; its write-back lane is followed from the grantor.
struct HydrangeaLeaseLaneBorrow: Sendable, Equatable {
    let leaseID: UUID
    let sessionID: SessionID
    let grantorDeviceID: String
    let ownerGeneration: UInt64?
}

struct HydrangeaLeaseLanePort: Sendable {
    /// Grantor: the live leases that need the session lane followed and a write-back lane served.
    var grants: @Sendable () async -> [HydrangeaLeaseLaneGrant] = { [] }
    /// Grantor: the lane checkout of `session` has applied through `opSeq` (the exec barrier).
    var laneApplied: @Sendable (_ session: SessionID, _ opSeq: UInt64) async -> Void = { _, _ in }
    /// Borrower: the leases held, whose write-back lanes this node follows.
    var borrowed: @Sendable () async -> [HydrangeaLeaseLaneBorrow] = { [] }
    /// Borrower: the owner's worktree has applied the lease's write-back lane through `opSeq`.
    var writeBackApplied: @Sendable (_ leaseID: UUID, _ opSeq: UInt64) async -> Void = { _, _ in }

    init(
        grants: @escaping @Sendable () async -> [HydrangeaLeaseLaneGrant] = { [] },
        laneApplied: @escaping @Sendable (SessionID, UInt64) async -> Void = { _, _ in },
        borrowed: @escaping @Sendable () async -> [HydrangeaLeaseLaneBorrow] = { [] },
        writeBackApplied: @escaping @Sendable (UUID, UInt64) async -> Void = { _, _ in }
    ) {
        self.grants = grants
        self.laneApplied = laneApplied
        self.borrowed = borrowed
        self.writeBackApplied = writeBackApplied
    }
}
