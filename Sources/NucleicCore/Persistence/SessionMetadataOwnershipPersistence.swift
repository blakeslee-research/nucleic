import Foundation
import HydrangeaNode

/// The app's implementation of the node's session-fence port, over the session table. It binds the
/// local device ID, which the store needs to resolve its NULL "this host" owner.
public struct SessionMetadataOwnershipPersistence: HydrangeaSessionOwnershipPersistence {
    private let store: any SessionMetadataStore
    private let localDeviceID: String

    public init(_ store: any SessionMetadataStore, localDeviceID: String) {
        self.store = store
        self.localDeviceID = localDeviceID
    }

    public func sessionOwnership(id: SessionID) async throws -> SessionOwnership? {
        try await store.sessionOwnership(id: id, localDeviceID: localDeviceID)
    }

    public func claimSession(
        id: SessionID, _ claim: SessionOwnership, at: Date
    ) async throws -> SessionOwnership? {
        try await store.claimSession(id: id, claim, localDeviceID: localDeviceID, at: at)
    }
}
