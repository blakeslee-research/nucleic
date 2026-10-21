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

/// What the owner may conclude from a grantor's causal stamps (C5 P9) about one of its own edits,
/// published as session-lane op `forward`, for the lease's write-back baseline.
enum HydrangeaLeaseCausalCover: Sendable, Equatable {
    /// The lease's grantor does not stamp: the baseline moves on the grantor's ack alone.
    case unstamped
    /// The grantor stamps, but no stamp covers `forward` yet: the guest may not have seen the edit.
    case awaiting
    /// The guest saw the edit once the owner has applied the write-back lane through this cursor.
    case requires(LaneCursor)
}

struct HydrangeaLeaseLanePort: Sendable {
    /// Grantor: the live leases that need the session lane followed and a write-back lane served.
    var grants: @Sendable () async -> [HydrangeaLeaseLaneGrant] = { [] }
    /// Grantor: fenced leases whose guest is kept warm for adoption (C5 P9). Their forward follow
    /// and checkout stay, so the guest's mount survives the takeover, but no write-back lane is
    /// served for them and nothing runs on them.
    var warm: @Sendable () async -> [HydrangeaLeaseLaneGrant] = { [] }
    /// Grantor: a lease was adopted (C5 P9): `session`'s checkout now follows `owner` at
    /// `generation`, and resets to its lane in place (the guest's mount stays valid).
    var adopted: @Sendable (_ session: SessionID, _ owner: String, _ generation: UInt64?) async
        -> Void = { _, _, _ in }
    /// Grantor: the lane checkout of `session` has applied through `opSeq` (the exec barrier).
    var laneApplied: @Sendable (_ session: SessionID, _ opSeq: UInt64) async -> Void = { _, _ in }
    /// Grantor: the checkout of `session` applied the owner's lane through `forward`, and each of
    /// the session's write-back lanes stood at the given cursor before it did (the causal stamps).
    var forwardApplied: @Sendable (
        _ session: SessionID, _ forward: LaneCursor, _ writeBack: [UUID: LaneCursor]
    ) async -> Void = { _, _, _ in }
    /// Borrower: the leases held, whose write-back lanes this node follows.
    var borrowed: @Sendable () async -> [HydrangeaLeaseLaneBorrow] = { [] }
    /// Borrower: the owner's worktree has applied the lease's write-back lane through `opSeq`.
    var writeBackApplied: @Sendable (_ leaseID: UUID, _ opSeq: UInt64) async -> Void = { _, _ in }
    /// Borrower: what the grantor's stamps say about the owner's edit at `forward`.
    var writeBackCover: @Sendable (_ leaseID: UUID, _ forward: LaneCursor) async
        -> HydrangeaLeaseCausalCover = { _, _ in .unstamped }

    init(
        grants: @escaping @Sendable () async -> [HydrangeaLeaseLaneGrant] = { [] },
        warm: @escaping @Sendable () async -> [HydrangeaLeaseLaneGrant] = { [] },
        adopted: @escaping @Sendable (SessionID, String, UInt64?) async -> Void = { _, _, _ in },
        laneApplied: @escaping @Sendable (SessionID, UInt64) async -> Void = { _, _ in },
        forwardApplied: @escaping @Sendable (SessionID, LaneCursor, [UUID: LaneCursor]) async
            -> Void = { _, _, _ in },
        borrowed: @escaping @Sendable () async -> [HydrangeaLeaseLaneBorrow] = { [] },
        writeBackApplied: @escaping @Sendable (UUID, UInt64) async -> Void = { _, _ in },
        writeBackCover: @escaping @Sendable (UUID, LaneCursor) async -> HydrangeaLeaseCausalCover
            = { _, _ in .unstamped }
    ) {
        self.grants = grants
        self.warm = warm
        self.adopted = adopted
        self.laneApplied = laneApplied
        self.forwardApplied = forwardApplied
        self.borrowed = borrowed
        self.writeBackApplied = writeBackApplied
        self.writeBackCover = writeBackCover
    }
}
