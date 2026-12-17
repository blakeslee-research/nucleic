import Foundation
import HydrangeaProtocol
import HydrangeaCore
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

/// Observation scope of the app-owned host surface: the requirements the node calls when it needs
/// to *describe* the host to a peer. Every member here answers a question and changes nothing —
/// the app is being read, never asked to act or decide. An adopter that conforms to this protocol
/// alone can render the mesh without being able to drive it, which is the §5.11 phone profile:
/// `HydrangeaNode.Delegates` accepts an observation witness with no control witness at all.
public protocol HydrangeaHostObservationDelegate: Sendable {
    /// Observation: reports the host's own identity, kind, capability bits, and catalogs.
    /// Advertising a capability is not exercising it — the control scope is what acts on one.
    func hostSnapshot() async -> HydrangeaHostSnapshot

    /// Observation: reads the session list the peer renders.
    func sessionSummaries() async -> [WireSessionSummary]

    /// Observation: reads one session's state at or after a sequence number.
    func sessionSnapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot?

    /// Observation: reads the aggregate dashboard the peer renders.
    func dashboardSnapshot() async -> DashboardSnapshot

    /// Observation: reads a session's working-tree diff. Reading a diff neither stages nor applies
    /// it; `integrate`/`discard` are the control members that act on one.
    func sessionDiff(_ id: SessionID) async -> WireSessionDiff?

    /// Observation: reads transcript history after a sequence number.
    func transcriptBatch(_ id: SessionID, afterSeq: UInt64) async -> HydrangeaTranscriptBatch?

    /// Observation: the app's change feed. This stays observation even though the stream carries
    /// `.approvalRequested`: *seeing* that an approval is outstanding is information a read-only
    /// peer is entitled to render. Only `respondToApproval` — a control requirement — can grant or
    /// refuse the decision, so an observation-only adopter can display the request and can never
    /// resolve it.
    func hostEvents() async -> AsyncStream<HydrangeaHostEvent>
}

/// Control scope of the app-owned host surface: the requirements the node calls when it needs the
/// app to *act* or to *decide*. A member belongs here when invoking it mutates app state, starts
/// work, or resolves a trust or approval question — regardless of whether it returns a value or is
/// spelled as a notification. Supplying this scope is what promotes an adopter from read-only
/// rendering to remote control, so the §5.11 phone profile may omit it entirely.
public protocol HydrangeaHostControlDelegate: Sendable {
    /// Control, despite the notification-shaped signature. This does not tell the app that pairing
    /// happened; it hands the app the pending trust question whose answer admits a peer to the
    /// mesh, and the node parks the handshake until that answer arrives. An observation-only
    /// adopter must never be handed that decision, so it lives here rather than with the
    /// diagnostic notifications in the observation scope.
    func inboundPairingConfirmationRequested(
        _ request: HydrangeaInboundPairingRequest
    ) async

    /// Control, as the closing half of the same trust decision: it retires the app-owned
    /// confirmation affordance opened by `inboundPairingConfirmationRequested`. Splitting the pair
    /// across scopes would leave an adopter holding a prompt it could never see closed, so the two
    /// classify together.
    func inboundPairingConfirmationClosed(
        requestID: UUID,
        reason: HydrangeaInboundPairingCloseReason
    ) async

    /// Control: grants or refuses a pending approval. This is the canonical control requirement —
    /// the decision itself, as distinct from `hostEvents()`'s view of the request.
    func respondToApproval(
        _ id: ApprovalID,
        _ decision: Decision,
        by responder: String
    ) async throws

    /// Control: resolves only an approval owned by this host, independent of viewer state.
    func resolveOwnedApproval(
        _ id: ApprovalID,
        _ decision: Decision,
        by responder: String
    ) async throws

    /// Control: submits input to a running agent.
    func sendInput(_ id: SessionID, _ input: AgentInput) async throws

    /// Control: interrupts a running agent.
    func interrupt(_ id: SessionID, reason: String?) async throws

    /// Control: skips one outstanding tool call.
    func skipToolCall(_ id: SessionID, toolCallID: String) async throws

    /// Control: truncates a session to a prior sequence.
    func revert(_ id: SessionID, toSeq: UInt64) async throws

    /// Control: stops every background watch owned by a session.
    func stopBackgroundWatches(_ id: SessionID) async throws

    /// Control: releases every lock owned by a session; viewer-provided paths are never accepted.
    func releaseLocks(_ id: SessionID) async throws

    /// Control: withdraws a message the app has queued but not yet sent.
    func cancelQueuedMessage(_ id: SessionID, _ messageID: UUID) async throws

    /// Control: resolves a stalled process, optionally by killing it.
    func resolveProcessStall(_ id: SessionID, stallID: String, kill: Bool) async throws

    /// Control: starts a new session.
    func startChat(_ request: StartChatRequest) async throws

    /// Control: creates a todo.
    func captureTodo(_ request: CaptureTodoRequest) async throws

    /// Control: turns a todo into running work.
    func dispatchTodo(_ id: TodoID, in projectID: ProjectID) async throws

    /// Control: mutates a todo's status.
    func remoteSetTodoStatus(_ id: TodoID, _ status: TodoStatus) async throws

    /// Control: deletes a todo.
    func remoteDeleteTodo(_ id: TodoID) async throws

    /// Control: creates a project. It returns a value, but the value describes what was just
    /// created — a result, not a reading of pre-existing state.
    func createProject(_ request: WireCreateProjectRequest) async throws -> WireProjectCreated

    /// Control: the session mutators. Each writes app-owned session state — title, flags, routing
    /// selections, lifecycle, or working-tree disposition — so every one of them is an act rather
    /// than a reading, and the block classifies together.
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
    /// Resolve every rail stop for one draft or chat (`ClientMsg.previewIntelligence`). Defaulted
    /// to a refusal, so an adopter that doesn't route keeps compiling.
    func previewIntelligence(_ request: WireIntelligencePreviewRequest) async -> WireIntelligencePreview
    func setSessionAuto(_ id: SessionID, _ auto: Bool) async throws
    func setSessionAutoShip(_ id: SessionID, _ autoShip: Bool) async throws
    func setSessionShipBranch(_ id: SessionID, _ branch: String?) async throws

    /// Deprecated 2a compatibility requirement. New integrations provide this through
    /// `HydrangeaCredentialDelegate`.
    ///
    /// Control, and classified as one block with the three members below it. Brokering a login and
    /// delivering or cancelling its callback are plainly acts; `providerAuthStatuses()` read on its
    /// own would be observation, but all four are satisfied by the single deprecated forwarding
    /// extension on this protocol, which re-dispatches to `HydrangeaCredentialDelegate`. Moving one
    /// member to the observation scope would split that extension and break the forwarding for a
    /// conformer that supplies only one half, so the block stays intact on control — where a
    /// credential-brokering adopter already is.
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
}

/// The app-owned checkpoint-2a remote-control surface. Node-owned mesh, roster, pairing-store,
/// transfer, replication, credential, cast, and lock traffic is answered on the node's internal
/// host bridge instead.
///
/// Per the 2026-08-14 §3.6 owner decision this is the *composition* of the two host scopes rather
/// than a flat protocol. It adds no requirements of its own, so a pre-split conformer — one
/// `extension X: HydrangeaHostDelegate` implementing the whole surface — still satisfies it
/// unchanged, while a new adopter may conform to `HydrangeaHostObservationDelegate` alone.
public protocol HydrangeaHostDelegate:
    HydrangeaHostObservationDelegate, HydrangeaHostControlDelegate {}

public extension HydrangeaHostControlDelegate {
    func interrupt(_ id: SessionID) async throws {
        try await interrupt(id, reason: nil)
    }

    func previewIntelligence(
        _ request: WireIntelligencePreviewRequest
    ) async -> WireIntelligencePreview {
        WireIntelligencePreview(
            requestID: request.requestID, purpose: nil, routes: [],
            error: "This host doesn't route Intelligence.")
    }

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
