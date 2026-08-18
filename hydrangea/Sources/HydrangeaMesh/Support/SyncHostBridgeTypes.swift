// Extraction shim: supplies the two app-fused types named by SyncHostBridge. Each declaration
// below is copied verbatim from its stated monorepo origin so the bridge remains convergent.
import Foundation
import HydrangeaProtocol

// Provenance: Sources/NucleicCore/Cast/CastPersistence.swift:12-34.
/// The tip of one (origin, channel) this device holds — what a catch-up serve iterates and what
/// a subscriber sends as its cursors (`CastCursor(afterSeq: tipSeq)`).
public struct CastTip: Sendable, Equatable {
    public let originHostID: String
    public let channel: String
    public let mode: CastMode
    /// Highest retained `castSeq`.
    public let tipSeq: UInt64
    /// Lowest retained `castSeq` — the retention floor. A stream subscriber whose cursor is
    /// below `floorSeq - 1` has an unrecoverable gap here (⇒ `reset`).
    public let floorSeq: UInt64

    public init(
        originHostID: String, channel: String, mode: CastMode,
        tipSeq: UInt64, floorSeq: UInt64
    ) {
        self.originHostID = originHostID
        self.channel = channel
        self.mode = mode
        self.tipSeq = tipSeq
        self.floorSeq = floorSeq
    }
}

// Provenance: Sources/NucleicCore/Transfer/SessionTransferCoordinator.swift:4-18.
/// A session-transfer failure, source side (mesh P5).
public enum SessionTransferError: Error, Sendable, Equatable {
    /// The destination rejected the offer (or later staging) with a typed reason.
    case rejected(TransferRejectReason, message: String)
    /// The channel dropped mid-transfer.
    case disconnected(String)
    /// The destination sent an out-of-sequence reply.
    case unexpectedReply
    /// This session already has an active transfer.
    case alreadyTransferring(SessionID)
    /// The transfer completed and the source session was tombstoned, but the destination never
    /// acked the commit before the channel dropped. The session is safely moved (archived +
    /// moved-to marker) and NOT running here; a reconnect re-sends the idempotent commit.
    case committedButUnconfirmed
}
