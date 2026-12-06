import Foundation
import HydrangeaProtocol
import HydrangeaContinuity
import struct HydrangeaMesh.PeerDialFailure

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
    public let appFacets: [String: JSONValue]?
    public let canReceiveSessionTransfer: Bool
    public let canAcknowledgeDispatch: Bool
    public let canTransferOnRequest: Bool
    /// Whether this peer answers `ClientMsg.startChatDirect` with the created session's id —
    /// what lets this Mac's composer start a chat in one of the peer's projects and reveal it.
    public let canStartChatDirect: Bool
    public let canStartChatOnRequestingDevice: Bool
    /// Whether this peer answers `ClientMsg.resolveProcessStall` — what lets a viewer press
    /// Kill / Keep waiting on a hung-command card in one of *this peer's* chats.
    public let canResolveProcessStall: Bool
    public let canSkipToolCall: Bool
    public let canRevertSession: Bool
    public let canStopBackgroundWatches: Bool
    public let canReleaseLocks: Bool
    public let canServeTreeApprovals: Bool
    public let canRouteAppMessages: Bool
    public let canServeUnifiedProjection: Bool
    /// Whether this peer's build can *receive* a Hydrangea project materialization, as learned
    /// from its welcome. A static build capability, deliberately separate from the live readiness
    /// in `RunnerPresence.canMaterializeProjects` on its presence card; the materializer tier
    /// requires both.
    public let canMaterializeProjects: Bool
    /// Whether this peer answers `ClientMsg.setSessionIntelligence` for its own chats.
    public let canRouteIntelligence: Bool
    public let hydrangeaStorage: WireHydrangeaStoragePresence?
    public let lastError: String?
    /// Why the last redial failed while this peer is unreachable (see `PeerDialFailure`); nil when
    /// connected, and absent from an older encoding.
    public let dialFailure: PeerDialFailure?
    /// The latest direct-upgrade attempt on the current relay session
    /// (`PeerClient.PeerPresence.directOutcome`). Encoded only when present, so every older
    /// encoding is unchanged.
    public let directOutcome: DirectAttemptOutcome?
    /// Whether the peer's `.sessionList` has arrived on the current connection
    /// (`PeerClient.PeerPresence.sessionListReceived`). Until it has, `sessions` is empty or held
    /// over, and the resuscitation ledger removes nothing for this peer. Encoded only when true,
    /// so every older encoding (and every encoding with it false) is unchanged.
    public let sessionListReceived: Bool
    /// Tenancy T4: whether the peer's `.dashboard` has arrived on the current connection
    /// (`PeerClient.PeerPresence.dashboardReceived`). Until it has, `dashboard` is the previous
    /// connection's. Local to this process: not encoded, not in the public init.
    package var dashboardReceived: Bool = false
    /// Tenancy T4: the peer's welcome advertised `canSyncTranscripts`, so transcript fetches are
    /// served (`PeerClient.PeerPresence.canSyncTranscripts`). Not encoded, not in the public init.
    package var canSyncTranscripts: Bool = false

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
        appFacets: [String: JSONValue]? = nil,
        canReceiveSessionTransfer: Bool = false,
        canAcknowledgeDispatch: Bool = false,
        canTransferOnRequest: Bool = false,
        canStartChatDirect: Bool = false,
        canStartChatOnRequestingDevice: Bool = false,
        canResolveProcessStall: Bool = false,
        canSkipToolCall: Bool = false,
        canRevertSession: Bool = false,
        canStopBackgroundWatches: Bool = false,
        canReleaseLocks: Bool = false,
        canServeTreeApprovals: Bool = false,
        canRouteAppMessages: Bool = false,
        canServeUnifiedProjection: Bool = false,
        canMaterializeProjects: Bool = false,
        canRouteIntelligence: Bool = false,
        hydrangeaStorage: WireHydrangeaStoragePresence? = nil,
        lastError: String? = nil,
        dialFailure: PeerDialFailure? = nil,
        directOutcome: DirectAttemptOutcome? = nil,
        sessionListReceived: Bool = false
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
        self.appFacets = appFacets
        self.canReceiveSessionTransfer = canReceiveSessionTransfer
        self.canAcknowledgeDispatch = canAcknowledgeDispatch
        self.canTransferOnRequest = canTransferOnRequest
        self.canStartChatDirect = canStartChatDirect
        self.canStartChatOnRequestingDevice = canStartChatOnRequestingDevice
        self.canResolveProcessStall = canResolveProcessStall
        self.canSkipToolCall = canSkipToolCall
        self.canRevertSession = canRevertSession
        self.canStopBackgroundWatches = canStopBackgroundWatches
        self.canReleaseLocks = canReleaseLocks
        self.canServeTreeApprovals = canServeTreeApprovals
        self.canRouteAppMessages = canRouteAppMessages
        self.canServeUnifiedProjection = canServeUnifiedProjection
        self.canMaterializeProjects = canMaterializeProjects
        self.canRouteIntelligence = canRouteIntelligence
        self.hydrangeaStorage = hydrangeaStorage
        self.lastError = lastError
        self.dialFailure = dialFailure
        self.directOutcome = directOutcome
        self.sessionListReceived = sessionListReceived
    }
    private enum CodingKeys: String, CodingKey {
        case deviceID, label, kind, connected, transport, grantedScope, remotePeers, sessions
        case dashboard, appFacets, canReceiveSessionTransfer, canAcknowledgeDispatch
        case canTransferOnRequest, canStartChatDirect, canStartChatOnRequestingDevice
        case canResolveProcessStall
        case canSkipToolCall, canRevertSession, canStopBackgroundWatches, canReleaseLocks
        case canServeTreeApprovals, canRouteAppMessages, canServeUnifiedProjection
        case canMaterializeProjects, canRouteIntelligence, hydrangeaStorage
        case lastError, dialFailure, directOutcome, sessionListReceived
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.deviceID = try c.decode(String.self, forKey: .deviceID)
        self.label = try c.decode(String.self, forKey: .label)
        self.kind = try c.decode(PeerKind.self, forKey: .kind)
        self.connected = try c.decode(Bool.self, forKey: .connected)
        self.transport = try c.decodeIfPresent(SyncTransportHint.self, forKey: .transport)
        self.grantedScope = try c.decodeIfPresent(DeviceScope.self, forKey: .grantedScope)
        self.remotePeers = try c.decode([PeerSummary].self, forKey: .remotePeers)
        self.sessions = try c.decode([WireSessionSummary].self, forKey: .sessions)
        self.dashboard = try c.decodeIfPresent(DashboardSnapshot.self, forKey: .dashboard)
        self.appFacets = try c.decodeIfPresent([String: JSONValue].self, forKey: .appFacets)
        self.canReceiveSessionTransfer =
            try c.decodeIfPresent(Bool.self, forKey: .canReceiveSessionTransfer) ?? false
        self.canAcknowledgeDispatch =
            try c.decodeIfPresent(Bool.self, forKey: .canAcknowledgeDispatch) ?? false
        self.canTransferOnRequest =
            try c.decodeIfPresent(Bool.self, forKey: .canTransferOnRequest) ?? false
        self.canStartChatDirect =
            try c.decodeIfPresent(Bool.self, forKey: .canStartChatDirect) ?? false
        self.canStartChatOnRequestingDevice =
            try c.decodeIfPresent(Bool.self, forKey: .canStartChatOnRequestingDevice) ?? false
        self.canResolveProcessStall =
            try c.decodeIfPresent(Bool.self, forKey: .canResolveProcessStall) ?? false
        self.canSkipToolCall =
            try c.decodeIfPresent(Bool.self, forKey: .canSkipToolCall) ?? false
        self.canRevertSession =
            try c.decodeIfPresent(Bool.self, forKey: .canRevertSession) ?? false
        self.canStopBackgroundWatches =
            try c.decodeIfPresent(Bool.self, forKey: .canStopBackgroundWatches) ?? false
        self.canReleaseLocks =
            try c.decodeIfPresent(Bool.self, forKey: .canReleaseLocks) ?? false
        self.canServeTreeApprovals =
            try c.decodeIfPresent(Bool.self, forKey: .canServeTreeApprovals) ?? false
        self.canRouteAppMessages =
            try c.decodeIfPresent(Bool.self, forKey: .canRouteAppMessages) ?? false
        self.canServeUnifiedProjection =
            try c.decodeIfPresent(Bool.self, forKey: .canServeUnifiedProjection) ?? false
        self.canMaterializeProjects =
            try c.decodeIfPresent(Bool.self, forKey: .canMaterializeProjects) ?? false
        self.canRouteIntelligence =
            try c.decodeIfPresent(Bool.self, forKey: .canRouteIntelligence) ?? false
        self.hydrangeaStorage =
            try c.decodeIfPresent(WireHydrangeaStoragePresence.self, forKey: .hydrangeaStorage)
        self.lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        self.dialFailure = try c.decodeIfPresent(PeerDialFailure.self, forKey: .dialFailure)
        // A malformed or newer-shaped outcome is diagnostics only: drop it, keep the peer.
        self.directOutcome = (try? c.decodeIfPresent(DirectAttemptOutcome.self, forKey: .directOutcome)) ?? nil
        self.sessionListReceived =
            try c.decodeIfPresent(Bool.self, forKey: .sessionListReceived) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(deviceID, forKey: .deviceID)
        try c.encode(label, forKey: .label)
        try c.encode(kind, forKey: .kind)
        try c.encode(connected, forKey: .connected)
        try c.encodeIfPresent(transport, forKey: .transport)
        try c.encodeIfPresent(grantedScope, forKey: .grantedScope)
        try c.encode(remotePeers, forKey: .remotePeers)
        try c.encode(sessions, forKey: .sessions)
        try c.encodeIfPresent(dashboard, forKey: .dashboard)
        try c.encodeIfPresent(appFacets, forKey: .appFacets)
        try c.encode(canReceiveSessionTransfer, forKey: .canReceiveSessionTransfer)
        try c.encode(canAcknowledgeDispatch, forKey: .canAcknowledgeDispatch)
        try c.encode(canTransferOnRequest, forKey: .canTransferOnRequest)
        try c.encode(canStartChatDirect, forKey: .canStartChatDirect)
        if canStartChatOnRequestingDevice {
            try c.encode(true, forKey: .canStartChatOnRequestingDevice)
        }
        try c.encode(canResolveProcessStall, forKey: .canResolveProcessStall)
        try c.encode(canSkipToolCall, forKey: .canSkipToolCall)
        try c.encode(canRevertSession, forKey: .canRevertSession)
        try c.encode(canStopBackgroundWatches, forKey: .canStopBackgroundWatches)
        try c.encode(canReleaseLocks, forKey: .canReleaseLocks)
        try c.encode(canServeTreeApprovals, forKey: .canServeTreeApprovals)
        try c.encode(canRouteAppMessages, forKey: .canRouteAppMessages)
        try c.encode(canServeUnifiedProjection, forKey: .canServeUnifiedProjection)
        if canMaterializeProjects {
            try c.encode(true, forKey: .canMaterializeProjects)
        }
        if canRouteIntelligence {
            try c.encode(true, forKey: .canRouteIntelligence)
        }
        try c.encodeIfPresent(hydrangeaStorage, forKey: .hydrangeaStorage)
        try c.encodeIfPresent(lastError, forKey: .lastError)
        try c.encodeIfPresent(dialFailure, forKey: .dialFailure)
        try c.encodeIfPresent(directOutcome, forKey: .directOutcome)
        if sessionListReceived {
            try c.encode(true, forKey: .sessionListReceived)
        }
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

    /// Tombstones session-owning peers and guests; phones and member `headless` devices remain
    /// paired. Each guest's live connections close, which revokes it mesh-wide once the
    /// tombstones gossip. Returns the device IDs tombstoned, guests included.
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
                await runtime.sendCommand(.startChat(request), to: peerDeviceID) == .sent
            })
    }

    /// Remote control, not dispatch: start a chat in a project this Mac's composer has selected
    /// but that lives on `peerDeviceID`. Correlates on the same `chatStarted` reply as dispatch,
    /// so the composer learns the created session's id and can reveal it — the difference is the
    /// verb, which skips the peer's "accept dispatched chats" gate (§7.2).
    func startDirectChat(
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
                await runtime.sendCommand(.startChatDirect(request), to: peerDeviceID) == .sent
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
                await runtime.sendCommand(.createProject(request), to: peerDeviceID) == .sent
            })
    }
}
