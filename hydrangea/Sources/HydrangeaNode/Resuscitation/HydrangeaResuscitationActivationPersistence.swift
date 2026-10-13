import Foundation
import HydrangeaProtocol
import HydrangeaTransfer

/// The automatic failover commit boundary. Required in addition to the ordinary transfer port;
/// a read followed by `activateDestination` is NOT a compare-and-set and must not implement this.
public protocol HydrangeaResuscitationActivationPersistence: Sendable {
    /// In ONE database transaction, compare the resolved `(owner_device_id, owner_generation)`
    /// with `expectedOwner`, then install the activation and `claimingOwner`. The claim must name
    /// this destination and be exactly expectedOwner.generation + 1 (reject overflow). A stored
    /// owner different from expectedOwner loses, even if claimingOwner would outrank it: a stale
    /// election must not leapfrog a previous rescue. For a mirror-only rescue with no local row,
    /// create it at claimingOwner, using the stamped candidate as the expected baseline. Any
    /// separately persisted ownership observation must also be checked in that transaction.
    /// Concurrent insertions arbitrate through the same transaction/unique session key.
    ///
    /// Return true ONLY if this call committed the destination at claimingOwner. Return false on
    /// an owner mismatch or an already committed replay, with NO writes or activation side
    /// effects. Throw on storage failure. Tombstones and ownership columns must be updated
    /// together, so a crash cannot relaunch a superseded row. Cross-host equal-generation races
    /// still settle through SessionOwnership's lowest-device-ID order and the observation fence;
    /// this local CAS is not a distributed consensus service.
    func activateResuscitation(
        _ activation: TransferDestinationActivation,
        expectedOwner: SessionOwnership, claimingOwner: SessionOwnership
    ) async throws -> Bool
}
