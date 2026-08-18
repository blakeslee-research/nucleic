import Foundation
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaMirror

/// Tier 3 of a transcript fetch (HYDRANGEA_SDK_DESIGN §5.5): this device's mirrored copy of
/// another device's session, re-served with the epoch its own header carries (nil if it predates
/// epoch stamping — the requester then cannot verify and treats the copy as best-effort).
/// Composed from the borrowed store alone; no app round trip.
///
/// Tiers 1 and 2 — the live controller and the owned on-disk transcript — stay app-side on every
/// route, because they need live controllers, the sessions database, storage pinning and archive
/// unpacking. Tier 3 needs only the store, which is why the split falls exactly here.
package struct HydrangeaMirrorServing: Sendable {
    package let store: TranscriptMirrorStore

    package init(store: TranscriptMirrorStore) {
        self.store = store
    }

    /// nil when nothing is mirrored for `id` — the caller then answers `notHeld`, exactly as a nil
    /// return from tier 2 does today. The header rides the batch only for a fetch that starts at
    /// the beginning, preserving the wire rule that a resumed fetch carries no header.
    package func transcriptBatch(
        _ id: SessionID, afterSeq: UInt64
    ) async -> HydrangeaTranscriptBatch? {
        func slice(_ all: [AgentEvent]) -> [AgentEvent] {
            afterSeq == 0 ? all : all.filter { $0.seq > afterSeq }
        }

        guard let url = await store.url(id),
              let (header, all) = try? TranscriptReader(url: url).read()
        else { return nil }
        return HydrangeaTranscriptBatch(
            header: afterSeq == 0 ? header : nil,
            revertEpoch: header.revertEpoch,
            events: slice(all))
    }
}
