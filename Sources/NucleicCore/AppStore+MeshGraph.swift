import Foundation
import HydrangeaContinuity

public extension AppStore {
    /// The live mesh topology, for the Hydrangea Mesh Viewer's graph and host list. Computed from
    /// observable state, so a SwiftUI view reading it re-renders when a peer connects, a presence
    /// card folds, or a phone dials in.
    var meshGraph: MeshGraph {
        let graphPeers = meshPeers.map {
            MeshGraphPeer(
                deviceID: $0.deviceID,
                label: $0.label,
                kind: $0.kind,
                connected: $0.connected,
                transport: $0.transport,
                remotePeers: $0.remotePeers,
                canReceiveSessionTransfer: $0.canReceiveSessionTransfer,
                lastError: $0.lastError)
        }
        let graphDevices = pairedDevices.map {
            MeshGraphDevice(
                deviceID: $0.deviceID,
                label: $0.label,
                kind: $0.kind,
                lastSeenAt: $0.lastSeenAt)
        }
        return MeshGraph.build(
            selfID: syncHostID,
            selfName: syncHostName,
            peers: graphPeers,
            presenceByHost: runnerPresenceByHost,
            devices: graphDevices,
            inbound: inboundConnectedDeviceIDs,
            hostLabel: { self.meshHostLabel($0) })
    }
}
