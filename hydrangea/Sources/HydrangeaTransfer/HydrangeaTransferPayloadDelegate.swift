import Foundation
import HydrangeaProtocol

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
    /// Idempotent app-side bookkeeping after a tombstoned source is confirmed on recovery. This
    /// is intentionally separate from live-lease release: a relaunched process has no lease ID or
    /// detached-controller context to release.
    func finalizeRecoveredTransfer(_ recovery: TransferSourceRecoveryFinalize) async
    func activateTransferredSession(_ activation: TransferDestinationActivation) async
    func discardTransferredSession(_ discard: TransferDestinationDiscard) async throws
    /// A staged arrival whose source stopped answering after it was told "ready" but before it
    /// sent the commit. Only the user can safely decide (the source may already have tombstoned
    /// its copy, or restored it), so the app offers "Activate anyway / Discard" now rather than
    /// after a relaunch. The arrival keeps its session claim until then; nothing else waits.
    func inboundTransferStranded(_ transfer: TransferRecoverableInboundTransfer) async
}

public extension HydrangeaTransferPayloadDelegate {
    func inboundTransferStranded(_ transfer: TransferRecoverableInboundTransfer) async {}
}

package protocol HydrangeaTransferMirrorSource: Sendable {
    func completeMirroredTranscript(
        sessionID: SessionID, from deviceID: String, throughSeq: UInt64
    ) async -> URL?
}

package struct ClosureHydrangeaTransferMirrorSource: HydrangeaTransferMirrorSource {
    package let resolve: @Sendable (SessionID, String, UInt64) async -> URL?
    package init(
        resolve: @escaping @Sendable (SessionID, String, UInt64) async -> URL?
    ) { self.resolve = resolve }
    package func completeMirroredTranscript(
        sessionID: SessionID, from deviceID: String, throughSeq: UInt64
    ) async -> URL? { await resolve(sessionID, deviceID, throughSeq) }
}

package struct EmptyHydrangeaTransferMirrorSource: HydrangeaTransferMirrorSource {
    package init() {}
    package func completeMirroredTranscript(
        sessionID: SessionID, from deviceID: String, throughSeq: UInt64
    ) async -> URL? { nil }
}
