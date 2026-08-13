import Foundation
import HydrangeaProtocol
import HydrangeaContinuity

/// Daemon-ready projection of one outbound mesh peer. The node replaces complete snapshots;
/// callers never observe the mesh runtime's mutable presence model directly.
public struct MeshPeer: Codable, Sendable, Equatable, Identifiable {
    public var id: String { deviceID }

    public let deviceID: String
    public let label: String
    public let kind: PeerKind
    public let connected: Bool
    public let transport: SyncTransportHint?
    public let grantedScope: DeviceScope?
    public let remotePeers: [PeerSummary]
    public let sessions: [WireSessionSummary]
    public let dashboard: DashboardSnapshot?
    public let canReceiveSessionTransfer: Bool
    public let canAcknowledgeDispatch: Bool
    public let canTransferOnRequest: Bool
    public let lastError: String?

    public init(
        deviceID: String,
        label: String,
        kind: PeerKind,
        connected: Bool,
        transport: SyncTransportHint? = nil,
        grantedScope: DeviceScope? = nil,
        remotePeers: [PeerSummary] = [],
        sessions: [WireSessionSummary] = [],
        dashboard: DashboardSnapshot? = nil,
        canReceiveSessionTransfer: Bool = false,
        canAcknowledgeDispatch: Bool = false,
        canTransferOnRequest: Bool = false,
        lastError: String? = nil
    ) {
        self.deviceID = deviceID
        self.label = label
        self.kind = kind
        self.connected = connected
        self.transport = transport
        self.grantedScope = grantedScope
        self.remotePeers = remotePeers
        self.sessions = sessions
        self.dashboard = dashboard
        self.canReceiveSessionTransfer = canReceiveSessionTransfer
        self.canAcknowledgeDispatch = canAcknowledgeDispatch
        self.canTransferOnRequest = canTransferOnRequest
        self.lastError = lastError
    }
}

/// One complete, generation-scoped peer view. `sequence` is monotonic within its generation;
/// the node emits peers sorted by `deviceID` and replaces rather than appends snapshots.
public struct HydrangeaPeerSnapshot: Codable, Sendable, Equatable {
    public let generationID: UInt64
    public let sequence: UInt64
    public let peers: [MeshPeer]

    public init(generationID: UInt64, sequence: UInt64, peers: [MeshPeer]) {
        self.generationID = generationID
        self.sequence = sequence
        self.peers = Self.canonicalPeers(peers)
    }

    private enum CodingKeys: String, CodingKey { case generationID, sequence, peers }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.generationID = try container.decode(UInt64.self, forKey: .generationID)
        self.sequence = try container.decode(UInt64.self, forKey: .sequence)
        self.peers = Self.canonicalPeers(
            try container.decode([MeshPeer].self, forKey: .peers))
    }

    private static func canonicalPeers(_ peers: [MeshPeer]) -> [MeshPeer] {
        peers.sorted { $0.deviceID < $1.deviceID }
    }
}

/// A successfully correlated remote request result. The node emits this only when the reply
/// matched a live generation/peer/request waiter; unmatched and late replies are diagnostics.
public enum HydrangeaDispatchOutcome: Codable, Sendable, Equatable {
    case chatStarted(
        generationID: UInt64,
        peerDeviceID: String,
        outcome: WireChatStarted
    )
    case projectCreated(
        generationID: UInt64,
        peerDeviceID: String,
        outcome: WireProjectCreated
    )
}

/// Serializable timeout policy for one correlated remote request.
public struct HydrangeaRequestOptions: Codable, Sendable, Equatable {
    public let timeoutSeconds: Double

    public init(timeoutSeconds: Double) {
        self.timeoutSeconds = timeoutSeconds
    }
}

public enum HydrangeaRemoteRequestError: String, Codable, Sendable, Error, Equatable {
    case meshOffline
    case timedOut
    case cancelled
    case duplicateRequestID
}

public extension HydrangeaNode {
    func joinMesh(with code: String) async throws -> MeshPeer {
        try await joinNodeMesh(with: code)
    }

    /// Tombstones session-owning peers only; phones remain paired.
    @discardableResult
    func leaveMesh() async -> [String] {
        await leaveNodeMesh()
    }

    func startDispatchedChat(
        _ request: StartChatRequest,
        on peerDeviceID: String,
        options: HydrangeaRequestOptions
    ) async throws -> WireChatStarted {
        try await runCorrelatedRequest(
            kind: .chatStarted,
            requestID: request.requestID,
            peerDeviceID: peerDeviceID,
            options: options,
            send: { runtime in
                await runtime.sendCommand(.startChat(request), to: peerDeviceID)
            })
    }

    func createRemoteProject(
        _ request: WireCreateProjectRequest,
        on peerDeviceID: String,
        options: HydrangeaRequestOptions
    ) async throws -> WireProjectCreated {
        try await runCorrelatedRequest(
            kind: .projectCreated,
            requestID: request.requestID,
            peerDeviceID: peerDeviceID,
            options: options,
            send: { runtime in
                await runtime.sendCommand(.createProject(request), to: peerDeviceID)
            })
    }
}
