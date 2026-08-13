import Foundation
import HydrangeaProtocol
import HydrangeaMesh

/// Welcome-time host values returned as one daemon-ready batch rather than a series of property
/// round trips.
public struct HydrangeaHostSnapshot: Codable, Sendable, Equatable {
    public let hostInfo: HostInfo
    public let hostKind: PeerKind
    public let capabilities: WireCapabilities
    public let modelCatalog: WireModelCatalog
    public let intelligenceCatalog: WireIntelligenceCatalog
    public let releaseChannel: ReleaseChannel?

    public init(
        hostInfo: HostInfo,
        hostKind: PeerKind,
        capabilities: WireCapabilities,
        modelCatalog: WireModelCatalog,
        intelligenceCatalog: WireIntelligenceCatalog,
        releaseChannel: ReleaseChannel? = nil
    ) {
        self.hostInfo = hostInfo
        self.hostKind = hostKind
        self.capabilities = capabilities
        self.modelCatalog = modelCatalog
        self.intelligenceCatalog = intelligenceCatalog
        self.releaseChannel = releaseChannel
    }
}

/// Named replacement for `SyncHostBridge`'s transcript tuple.
public struct HydrangeaTranscriptBatch: Codable, Sendable, Equatable {
    public let header: SessionHeader?
    public let revertEpoch: UInt64?
    public let events: [AgentEvent]

    public init(header: SessionHeader?, revertEpoch: UInt64?, events: [AgentEvent]) {
        self.header = header
        self.revertEpoch = revertEpoch
        self.events = events
    }
}

/// Typed traffic emitted by one remote agent-login attempt. This replaces the bridge's
/// callback-bearing `send` parameter with an AsyncStream of Codable payloads.
public enum HydrangeaAgentLoginEvent: Codable, Sendable, Equatable {
    case challenge(WireAgentLoginChallenge)
    case result(WireAgentLoginResult)
}

/// App-owned host changes consumed by `HydrangeaNode` and translated to connected clients.
public enum HydrangeaHostEvent: Codable, Sendable, Equatable {
    case events(sessionID: SessionID, events: [AgentEvent])
    case approvalRequested(ApprovalRequest)
    case approvalResolved(ApprovalResolved)
    case sessionUpdated(WireSessionSummary)
    case sessionListChanged([WireSessionSummary])
    case dashboardChanged(DashboardSnapshot)
    case toolSummariesChanged(sessionID: SessionID, summaries: [ToolSummaryLine])
    case transcriptReverted(sessionID: SessionID, throughSeq: UInt64, revertEpoch: UInt64?)
    case intelligenceCatalogChanged(WireIntelligenceCatalog)
}

/// The app-owned checkpoint-2a remote-control surface. Node-owned mesh, roster, pairing-store,
/// transfer, replication, credential, cast, and lock traffic remains on the temporary internal
/// compatibility bridge until its owning checkpoint moves.
public protocol HydrangeaHostDelegate: Sendable {
    func inboundPairingConfirmationRequested(
        _ request: HydrangeaInboundPairingRequest
    ) async

    func inboundPairingConfirmationClosed(
        requestID: UUID,
        reason: HydrangeaInboundPairingCloseReason
    ) async

    func hostSnapshot() async -> HydrangeaHostSnapshot
    func sessionSummaries() async -> [WireSessionSummary]
    func sessionSnapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot?

    func respondToApproval(
        _ id: ApprovalID,
        _ decision: Decision,
        by responder: String
    ) async throws
    func sendInput(_ id: SessionID, _ input: AgentInput) async throws
    func interrupt(_ id: SessionID) async throws
    func cancelQueuedMessage(_ id: SessionID, _ messageID: UUID) async throws
    func resolveProcessStall(_ id: SessionID, stallID: String, kill: Bool) async throws

    func dashboardSnapshot() async -> DashboardSnapshot
    func startChat(_ request: StartChatRequest) async throws
    func captureTodo(_ request: CaptureTodoRequest) async throws
    func dispatchTodo(_ id: TodoID, in projectID: ProjectID) async throws
    func remoteSetTodoStatus(_ id: TodoID, _ status: TodoStatus) async throws
    func remoteDeleteTodo(_ id: TodoID) async throws
    func createProject(_ request: WireCreateProjectRequest) async throws -> WireProjectCreated

    func renameSession(_ id: SessionID, to title: String) async throws
    func setFavorite(_ id: SessionID, _ favorite: Bool) async throws
    func setArchived(_ id: SessionID, _ archived: Bool) async throws
    func markSessionDoneRemote(_ id: SessionID) async throws
    func deleteSessionRemote(_ id: SessionID) async throws
    func integrate(_ id: SessionID, _ mode: IntegrationMode) async throws
    func discard(_ id: SessionID) async throws
    func setSessionModel(_ id: SessionID, _ model: String?) async throws
    func setSessionEffort(_ id: SessionID, _ effort: String?) async throws
    func setSessionIntelligence(_ id: SessionID, level: Int) async throws
    func setSessionAuto(_ id: SessionID, _ auto: Bool) async throws
    func setSessionAutoShip(_ id: SessionID, _ autoShip: Bool) async throws
    func setSessionShipBranch(_ id: SessionID, _ branch: String?) async throws

    func sessionDiff(_ id: SessionID) async -> WireSessionDiff?
    func transcriptBatch(_ id: SessionID, afterSeq: UInt64) async -> HydrangeaTranscriptBatch?

    /// Deprecated 2a compatibility requirement. New integrations provide this through
    /// `HydrangeaCredentialDelegate`.
    @available(*, deprecated, message: "Implement HydrangeaCredentialDelegate instead")
    func beginAgentLogin(
        _ request: WireAgentLoginBegin,
        from deviceID: String
    ) async -> AsyncStream<HydrangeaAgentLoginEvent>
    @available(*, deprecated, message: "Implement HydrangeaCredentialDelegate instead")
    func deliverAgentLoginCallback(_ callback: WireAgentLoginCallback) async
    @available(*, deprecated, message: "Implement HydrangeaCredentialDelegate instead")
    func cancelAgentLogin(requestID: String) async
    @available(*, deprecated, message: "Implement HydrangeaCredentialDelegate instead")
    func providerAuthStatuses() async -> [WireProviderAuthStatus]

    func hostEvents() async -> AsyncStream<HydrangeaHostEvent>
}

public extension HydrangeaHostDelegate {
    @available(*, deprecated, message: "Implement HydrangeaCredentialDelegate instead")
    func beginAgentLogin(
        _ request: WireAgentLoginBegin,
        from deviceID: String
    ) async -> AsyncStream<HydrangeaAgentLoginEvent> {
        guard let credentials = self as? any HydrangeaCredentialDelegate else {
            return AsyncStream { continuation in continuation.finish() }
        }
        return await credentials.beginAgentLogin(request, from: deviceID)
    }

    @available(*, deprecated, message: "Implement HydrangeaCredentialDelegate instead")
    func deliverAgentLoginCallback(_ callback: WireAgentLoginCallback) async {
        guard let credentials = self as? any HydrangeaCredentialDelegate else { return }
        await credentials.deliverAgentLoginCallback(callback)
    }

    @available(*, deprecated, message: "Implement HydrangeaCredentialDelegate instead")
    func cancelAgentLogin(requestID: String) async {
        guard let credentials = self as? any HydrangeaCredentialDelegate else { return }
        await credentials.cancelAgentLogin(requestID: requestID)
    }

    @available(*, deprecated, message: "Implement HydrangeaCredentialDelegate instead")
    func providerAuthStatuses() async -> [WireProviderAuthStatus] {
        guard let credentials = self as? any HydrangeaCredentialDelegate else { return [] }
        return await credentials.providerAuthStatuses()
    }
}
