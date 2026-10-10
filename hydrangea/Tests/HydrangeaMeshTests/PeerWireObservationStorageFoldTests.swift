import Foundation
import Testing
import HydrangeaProtocol

/// The fleet gate reads a device as *regressed* when it holds a sticky attestation and its latest
/// observation advertised `false`. These pin which observations may produce that reading.
@Suite struct PeerWireObservationStorageFoldTests {
    private static let storage = WireHydrangeaStoragePresence(
        hydrangeaStorageMode: .optimize,
        hydrangeaRemainingBudgetBytes: 805_306_368,
        hydrangeaAcceptsNewPlacements: true,
        hydrangeaAlwaysOn: false)

    private static func regressed(_ o: PeerWireObservation) -> (crypto: Bool, restore: Bool) {
        (
            o.canOpenSealedV2At != nil && !o.lastAdvertisedCanOpenSealedV2,
            o.canRestoreHydrangeaRetainedRootsV1At != nil
                && !o.lastAdvertisedCanRestoreHydrangeaRetainedRootsV1
        )
    }

    private static func attested(at date: Date) -> PeerWireObservation {
        PeerWireObservation(
            canOpenSealedV2At: date, lastAdvertisedCanOpenSealedV2: true,
            canRestoreHydrangeaRetainedRootsV1At: date,
            lastAdvertisedCanRestoreHydrangeaRetainedRootsV1: true,
            maxDecodableWireDialect: 2, observedAt: date)
    }

    /// The shape of the bug: a handshake observation that genuinely advertises `false` (an
    /// honest-false client under the same device ID) over a sticky `true` is a regression. This
    /// is the designed behavior and what the storage-push path used to trip by accident.
    @Test func handshakeAdvertisingFalseOverStickyTrueIsRegressed() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var o = Self.attested(at: t0)
        o.merge(PeerWireObservation(
            lastAdvertisedCanOpenSealedV2: false,
            lastAdvertisedCanRestoreHydrangeaRetainedRootsV1: false,
            maxDecodableWireDialect: 2, observedAt: t0.addingTimeInterval(5)))
        #expect(Self.regressed(o) == (true, true))
        // Sticky history survives, so the readout can still say "last confirmed".
        #expect(o.canOpenSealedV2At == t0)
        #expect(o.canRestoreHydrangeaRetainedRootsV1At == t0)
    }

    /// The old storage path passed `PeerWireObservation(hydrangeaStorage:observedAt:)` to `merge`,
    /// whose defaulted-`false` flags read as a handshake advertising `false`.
    @Test func storageOnlyObservationThroughMergeWouldRegress() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var o = Self.attested(at: t0)
        o.merge(PeerWireObservation(
            hydrangeaStorage: Self.storage, observedAt: t0.addingTimeInterval(5)))
        #expect(Self.regressed(o) == (true, true))
    }

    @Test func storageFoldKeepsStickyAttestationAndLiveFlags() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var o = Self.attested(at: t0)
        o.mergeStorage(Self.storage, observedAt: t0.addingTimeInterval(5))
        #expect(Self.regressed(o) == (false, false))
        #expect(o.lastAdvertisedCanOpenSealedV2)
        #expect(o.lastAdvertisedCanRestoreHydrangeaRetainedRootsV1)
        #expect(o.maxDecodableWireDialect == 2)
        #expect(o.canOpenSealedV2At == t0)
        #expect(o.hydrangeaStorage == Self.storage)
        #expect(o.observedAt == t0.addingTimeInterval(5))
    }

    /// A peer that stops advertising storage returns to nil (live posture), and a late-delivered
    /// older push is dropped, as `merge` does for the live fields.
    @Test func storageFoldReplacesPostureAndDropsOlderPushes() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var o = Self.attested(at: t0)
        o.mergeStorage(Self.storage, observedAt: t0.addingTimeInterval(5))
        o.mergeStorage(nil, observedAt: t0.addingTimeInterval(10))
        #expect(o.hydrangeaStorage == nil)
        o.mergeStorage(Self.storage, observedAt: t0.addingTimeInterval(1))
        #expect(o.hydrangeaStorage == nil)
        #expect(o.observedAt == t0.addingTimeInterval(10))
    }

    @Test func storageFoldOnEmptyObservationAttestsNothing() {
        var o = PeerWireObservation()
        o.mergeStorage(Self.storage, observedAt: Date())
        #expect(o.canOpenSealedV2At == nil)
        #expect(o.canRestoreHydrangeaRetainedRootsV1At == nil)
        #expect(o.hydrangeaStorage == Self.storage)
    }
}
