import Foundation
import HydrangeaProtocol
import HydrangeaTransfer
import HydrangeaMirror

/// The transfer importer's mesh-mirror fast path, node-side (HYDRANGEA_SDK_DESIGN §5.5). Backed
/// by the borrowed `TranscriptMirrorStore`; replaces the app's closure-backed source on the route
/// where the node owns mirroring.
///
/// `heldSeq >= throughSeq` is a *contiguous-prefix* test, not a high-water mark:
/// `TranscriptMirrorStore.heldSeq` is only advanced by `append`'s contiguous-run guard, so a
/// mirror that satisfies it holds every seq from 1 through `throughSeq` with source-assigned
/// canonical numbering — which is exactly what makes the importer's "adopt it and skip the
/// transcript item" decision sound. Kept identical to the app's rule so it cannot drift between
/// routes. `deviceID` is unused here, as it is in the app closure today.
package struct HydrangeaNodeTransferMirrorSource: HydrangeaTransferMirrorSource {
    package let store: TranscriptMirrorStore

    package init(store: TranscriptMirrorStore) { self.store = store }

    package func completeMirroredTranscript(
        sessionID: SessionID, from deviceID: String, throughSeq: UInt64
    ) async -> URL? {
        guard await store.heldSeq(sessionID) >= throughSeq else { return nil }
        return await store.url(sessionID)
    }
}
